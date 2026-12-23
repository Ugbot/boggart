# A stand-in OAuth-protected MCP server for tests/mcp_oauth.lua (BBONE-151).
# Binds an ephemeral port on 127.0.0.1 and prints it. One process plays both
# parts:
#
#   resource   POST /mcp is a legacy (2024-11-05) streamable-http MCP server
#              with one tool, answering 401 + WWW-Authenticate unless the
#              request carries a live bearer token minted for /mcp
#   metadata   /.well-known/oauth-protected-resource/mcp (RFC 9728) names the
#              authorization server at /as; /.well-known/oauth-authorization-
#              server/as (RFC 8414) lists its endpoints
#   /as/register   dynamic client registration (RFC 7591), public clients
#   /as/authorize  checks the client, redirect_uri, S256 and resource, then
#                  302s straight to the redirect with a code (no login page:
#                  the test's "browser" is curl -L)
#   /as/token      authorization_code (PKCE checked), refresh_token (rotated:
#                  the old one dies) and the device grant
#   /as/device     the device grant: the first poll is authorization_pending
#   /as/revoke     token revocation (RFC 7009): the token dies, 200 either way
#   /client.json   a client ID metadata document (CIMD); with /control?cimd=1
#                  the authorization server advertises CIMD support and takes
#                  this URL as a client_id without any registration. The test
#                  publishes it: POST /client.json stores the body GET serves
#                  (404 until then)
#
# Test controls: GET /stats (counters and every token, code and secret ever
# issued, so the test can look for them where they must not be), GET
# /control?expires=N (lifetime of tokens issued from now on), GET
# /control?revoke=access|refresh (kill every live token of that kind),
# /control?hint_only=1 (protected-resource metadata only at the URL the 401's
# WWW-Authenticate names, not at the well-known path), /control?dcr=0 (no
# registration endpoint), /control?token_delay=S (the token endpoint answers
# after S seconds, so a refresh holds its claim that long),
# /control?token_len=N (access and refresh tokens issued from now on are N
# characters long; some identity providers issue JWTs of several KiB).
import base64
import hashlib
import json
import os
import secrets
import sys
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlencode, urlparse

STATE = {
    "expires": 3600,
    "clients": {},      # client_id -> registration
    "codes": {},        # code -> grant
    "access": {},       # token -> expiry
    "refresh": {},      # token -> client_id
    "devices": {},      # device_code -> polls
    "issued": [],       # every secret value handed out
    "refreshes": 0,
    "registrations": 0,
    "unauthorized": 0,
    "token_requests": [],
    "revocations": [],      # token kinds revoked ("at", "rt")
    "prm_paths": [],        # where protected-resource metadata was fetched
    "hint_only": False,
    "dcr": True,
    "cimd": False,
    "token_len": 0,
    "token_delay": 0,
    "authorize_clients": [],
    "client_doc": None,
}
BASE = ""


def b64url(b):
    return base64.urlsafe_b64encode(b).decode().rstrip("=")


def mint(kind):
    v = kind + "-" + secrets.token_urlsafe(24)
    if kind in ("at", "rt") and STATE["token_len"] > len(v):
        v += "." + secrets.token_urlsafe(STATE["token_len"])[:STATE["token_len"] - len(v) - 1]
    STATE["issued"].append(v)
    return v


def tokens(client_id):
    at, rt = mint("at"), mint("rt")
    STATE["access"][at] = time.time() + STATE["expires"]
    STATE["refresh"][rt] = client_id
    return {"access_token": at, "refresh_token": rt, "token_type": "Bearer",
            "expires_in": STATE["expires"], "scope": "mcp"}


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _send(self, code, obj, headers=None):
        body = json.dumps(obj).encode() if obj is not None else b""
        self.send_response(code)
        if obj is not None:
            self.send_header("Content-Type", "application/json")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        n = int(self.headers.get("Content-Length", 0))
        return self.rfile.read(n).decode() if n else ""

    def do_GET(self):
        u = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        if u.path in ("/.well-known/oauth-protected-resource/mcp", "/meta/prm"):
            if STATE["hint_only"] and u.path != "/meta/prm":
                return self._send(404, {"error": "not found"})
            STATE["prm_paths"].append(u.path)
            return self._send(200, {"resource": BASE + "/mcp", "authorization_servers": [BASE + "/as"],
                                    "scopes_supported": ["mcp"]})
        if u.path == "/client.json":
            if STATE["client_doc"] is None:
                return self._send(404, {"error": "not found"})
            return self._send(200, STATE["client_doc"])
        if u.path == "/moved.json":
            return self._send(302, None, {"Location": BASE + "/client.json"})
        if u.path == "/.well-known/oauth-authorization-server/as":
            meta = {
                "issuer": BASE + "/as",
                "authorization_endpoint": BASE + "/as/authorize",
                "token_endpoint": BASE + "/as/token",
                "registration_endpoint": BASE + "/as/register",
                "device_authorization_endpoint": BASE + "/as/device",
                "code_challenge_methods_supported": ["S256"],
                "revocation_endpoint": BASE + "/as/revoke",
                "grant_types_supported": ["authorization_code", "refresh_token",
                                          "urn:ietf:params:oauth:grant-type:device_code"]}
            if not STATE["dcr"]:
                del meta["registration_endpoint"]
            if STATE["cimd"]:
                meta["client_id_metadata_document_supported"] = True
            return self._send(200, meta)
        if u.path == "/as/authorize":
            STATE["authorize_clients"].append(q.get("client_id"))
            c = STATE["clients"].get(q.get("client_id"))
            if not c and STATE["cimd"] and (q.get("client_id") or "").startswith(BASE + "/"):
                # CIMD: the client_id is the document's URL; fetch it, check it
                # names itself, and match the redirect ignoring a loopback port
                # (RFC 8252 7.3)
                with urllib.request.urlopen(q["client_id"], timeout=5) as r:
                    doc = json.loads(r.read())
                if doc.get("client_id") != q["client_id"]:
                    return self._send(400, {"error": "invalid_client"})
                ru = urlparse(q.get("redirect_uri") or "")
                portless = "%s://%s%s" % (ru.scheme, ru.hostname, ru.path)
                if portless not in doc.get("redirect_uris", []):
                    return self._send(400, {"error": "invalid_request", "error_description": "redirect_uri"})
                c = {"redirect_uris": [q["redirect_uri"]]}
                STATE["clients"][q["client_id"]] = c
            if not c or q.get("redirect_uri") not in c.get("redirect_uris", []):
                return self._send(400, {"error": "invalid_client"})
            if q.get("code_challenge_method") != "S256" or not q.get("code_challenge"):
                return self._send(400, {"error": "invalid_request", "error_description": "S256 required"})
            if q.get("resource") != BASE + "/mcp":
                return self._send(400, {"error": "invalid_target"})
            code = mint("code")
            STATE["codes"][code] = {"client_id": q["client_id"], "challenge": q["code_challenge"],
                                    "redirect_uri": q["redirect_uri"]}
            loc = q["redirect_uri"] + "?" + urlencode({"code": code, "state": q.get("state", "")})
            return self._send(302, None, {"Location": loc})
        if u.path == "/stats":
            return self._send(200, {k: STATE[k] for k in ("issued", "refreshes", "registrations",
                                                           "unauthorized", "token_requests", "revocations",
                                                           "prm_paths", "authorize_clients")})
        if u.path == "/control":
            if "expires" in q:
                STATE["expires"] = int(q["expires"])
            if q.get("revoke") == "access":
                STATE["access"].clear()
            if q.get("revoke") == "refresh":
                STATE["refresh"].clear()
            for k in ("hint_only", "dcr", "cimd"):
                if k in q:
                    STATE[k] = q[k] == "1"
            if "token_delay" in q:
                STATE["token_delay"] = float(q["token_delay"])
            if "token_len" in q:
                STATE["token_len"] = int(q["token_len"])
            return self._send(200, {})
        if u.path == "/quit":
            self._send(200, {})
            self.wfile.flush()
            os._exit(0)
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        u = urlparse(self.path)
        raw = self._body()
        if u.path == "/client.json":
            STATE["client_doc"] = json.loads(raw)
            return self._send(200, {})
        if u.path == "/as/revoke":
            f = {k: v[0] for k, v in parse_qs(raw).items()}
            tok = f.get("token", "")
            if STATE["access"].pop(tok, None) is not None:
                STATE["revocations"].append("at")
            elif STATE["refresh"].pop(tok, None) is not None:
                STATE["revocations"].append("rt")
            return self._send(200, None)
        if u.path == "/as/register" and STATE["dcr"]:
            reg = json.loads(raw or "{}")
            cid = "client-" + secrets.token_hex(4)
            reg["client_id"] = cid
            STATE["clients"][cid] = reg
            STATE["registrations"] += 1
            return self._send(201, {"client_id": cid, "token_endpoint_auth_method": "none",
                                    "redirect_uris": reg.get("redirect_uris", [])})
        if u.path == "/as/device":
            f = {k: v[0] for k, v in parse_qs(raw).items()}
            if f.get("client_id") not in STATE["clients"]:
                return self._send(400, {"error": "invalid_client"})
            dc = mint("device")
            STATE["devices"][dc] = {"polls": 0, "client_id": f["client_id"]}
            return self._send(200, {"device_code": dc, "user_code": "WDJB-MJHT",
                                    "verification_uri": BASE + "/device", "interval": 1, "expires_in": 60})
        if u.path == "/as/token":
            f = {k: v[0] for k, v in parse_qs(raw).items()}
            g = f.get("grant_type")
            STATE["token_requests"].append(g)
            if STATE["token_delay"]:
                time.sleep(STATE["token_delay"])
            if f.get("resource") != BASE + "/mcp":
                return self._send(400, {"error": "invalid_target"})
            if g == "authorization_code":
                grant = STATE["codes"].pop(f.get("code"), None)
                if not grant or grant["redirect_uri"] != f.get("redirect_uri") \
                        or grant["client_id"] != f.get("client_id"):
                    return self._send(400, {"error": "invalid_grant"})
                want = b64url(hashlib.sha256(f.get("code_verifier", "").encode()).digest())
                if want != grant["challenge"]:
                    return self._send(400, {"error": "invalid_grant", "error_description": "PKCE mismatch"})
                return self._send(200, tokens(grant["client_id"]))
            if g == "refresh_token":
                cid = STATE["refresh"].pop(f.get("refresh_token"), None)   # rotation: one use
                if not cid or cid != f.get("client_id"):
                    return self._send(400, {"error": "invalid_grant"})
                STATE["refreshes"] += 1
                return self._send(200, tokens(cid))
            if g == "urn:ietf:params:oauth:grant-type:device_code":
                d = STATE["devices"].get(f.get("device_code"))
                if not d:
                    return self._send(400, {"error": "invalid_grant"})
                d["polls"] += 1
                if d["polls"] < 2:
                    return self._send(400, {"error": "authorization_pending"})
                del STATE["devices"][f["device_code"]]
                return self._send(200, tokens(d["client_id"]))
            return self._send(400, {"error": "unsupported_grant_type"})
        if u.path == "/mcp":
            auth = self.headers.get("Authorization", "")
            tok = auth[7:] if auth.startswith("Bearer ") else None
            if not tok or STATE["access"].get(tok, 0) < time.time():
                STATE["unauthorized"] += 1
                prm = "/meta/prm" if STATE["hint_only"] else "/.well-known/oauth-protected-resource/mcp"
                return self._send(401, {"error": "invalid_token"}, {
                    "WWW-Authenticate": 'Bearer resource_metadata="%s%s", scope="mcp"' % (BASE, prm)})
            msg = json.loads(raw or "{}")
            m, mid = msg.get("method"), msg.get("id")
            if mid is None:
                return self._send(202, None)
            if m == "initialize":
                res = {"protocolVersion": "2024-11-05", "capabilities": {"tools": {}},
                       "serverInfo": {"name": "oauth-mock", "version": "1"}}
            elif m == "tools/list":
                res = {"tools": [{"name": "whoami", "description": "who the token is",
                                  "inputSchema": {"type": "object", "properties": {}}}]}
            elif m == "tools/call":
                res = {"content": [{"type": "text", "text": "signed-in"}]}
            else:
                return self._send(200, {"jsonrpc": "2.0", "id": mid,
                                        "error": {"code": -32601, "message": "method not found"}})
            return self._send(200, {"jsonrpc": "2.0", "id": mid, "result": res},
                              {"mcp-session-id": "s1"} if m == "initialize" else None)
        return self._send(404, {"error": "not found"})


srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
BASE = "http://127.0.0.1:%d" % srv.server_address[1]
print(srv.server_address[1], flush=True)
srv.serve_forever()
