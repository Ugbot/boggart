// acp.js -- the client side of the Agent Client Protocol, for `boggart acp`
// (docs/acp.md). No VS Code here: the extension and the tests both drive this
// module, so what the extension relies on is tested without an editor.
//
// JSON-RPC 2.0, one message per line on the child's stdin and stdout. The
// agent also calls the client: session/request_permission (a gated tool call
// or a choose question) and, when advertised, fs/read_text_file. Those go to
// handlers the embedder sets; with no handler a permission is answered
// `cancelled`, which boggart treats as a deny -- never an approval by default.
'use strict';

const { spawn } = require('child_process');
const { EventEmitter } = require('events');

const PROTOCOL_VERSION = 1;

class AcpError extends Error {
  constructor(error) {
    super((error && error.message) || 'ACP error');
    this.code = error && error.code;
    this.data = error && error.data;
  }
}

class AcpClient extends EventEmitter {
  // opts: { command, args, cwd, env, clientInfo }
  constructor(opts) {
    super();
    this.opts = opts || {};
    this.nextId = 1;
    this.pending = new Map();
    this.buffer = '';
    this.child = null;
    this.closed = false;
    // embedder hooks (async allowed)
    this.onPermission = null;      // (params) -> result {outcome:{...}}
    this.onReadTextFile = null;    // (params) -> {content}
    this.agentCapabilities = null;
  }

  start() {
    const o = this.opts;
    const child = spawn(o.command || 'boggart', ['acp', ...(o.args || [])], {
      cwd: o.cwd, env: o.env || process.env, stdio: ['pipe', 'pipe', 'pipe'],
    });
    this.child = child;
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk) => this._data(chunk));
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => this.emit('stderr', chunk));
    child.on('error', (err) => this._fail(err));
    child.on('exit', (code, signal) => {
      this.closed = true;
      this._fail(new Error(`boggart acp exited (${signal || code})`));
      this.emit('exit', code, signal);
    });
    return this;
  }

  _fail(err) {
    for (const [, p] of this.pending) p.reject(err);
    this.pending.clear();
  }

  _data(chunk) {
    this.buffer += chunk;
    let nl;
    while ((nl = this.buffer.indexOf('\n')) >= 0) {
      const line = this.buffer.slice(0, nl).trim();
      this.buffer = this.buffer.slice(nl + 1);
      if (!line) continue;
      let msg;
      try { msg = JSON.parse(line); } catch (e) {
        this.emit('protocolError', line);
        continue;
      }
      this._message(msg);
    }
  }

  _message(msg) {
    if (msg.method && msg.id !== undefined) {
      this._serve(msg);
    } else if (msg.method) {
      if (msg.method === 'session/update') this.emit('update', msg.params);
      this.emit('notification', msg);
    } else if (msg.id !== undefined && this.pending.has(msg.id)) {
      const p = this.pending.get(msg.id);
      this.pending.delete(msg.id);
      if (msg.error) p.reject(new AcpError(msg.error));
      else p.resolve(msg.result);
    }
  }

  async _serve(msg) {
    let result, error;
    try {
      if (msg.method === 'session/request_permission') {
        result = this.onPermission ? await this.onPermission(msg.params) : { outcome: { outcome: 'cancelled' } };
        if (!result || typeof result !== 'object') result = { outcome: { outcome: 'cancelled' } };
      } else if (msg.method === 'fs/read_text_file' && this.onReadTextFile) {
        result = await this.onReadTextFile(msg.params);
      } else {
        error = { code: -32601, message: `method not found: ${msg.method}` };
      }
    } catch (e) {
      error = { code: -32603, message: String((e && e.message) || e) };
    }
    this._send(error ? { jsonrpc: '2.0', id: msg.id, error } : { jsonrpc: '2.0', id: msg.id, result });
  }

  _send(msg) {
    if (this.closed || !this.child) throw new Error('boggart acp is not running');
    this.child.stdin.write(JSON.stringify(msg) + '\n');
  }

  request(method, params) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      try { this._send({ jsonrpc: '2.0', id, method, params }); } catch (e) {
        this.pending.delete(id);
        reject(e);
      }
    });
  }

  notify(method, params) { this._send({ jsonrpc: '2.0', method, params }); }

  async initialize() {
    const res = await this.request('initialize', {
      protocolVersion: PROTOCOL_VERSION,
      clientCapabilities: { fs: { readTextFile: !!this.onReadTextFile, writeTextFile: false } },
      clientInfo: this.opts.clientInfo || { name: 'boggart-vscode', version: '0.1.0' },
    });
    this.agentCapabilities = res && res.agentCapabilities;
    return res;
  }

  newSession(cwd) { return this.request('session/new', { cwd, mcpServers: [] }); }
  loadSession(sessionId, cwd) { return this.request('session/load', { sessionId, cwd, mcpServers: [] }); }
  listSessions(cwd, cursor) {
    const p = {};
    if (cwd) p.cwd = cwd;
    if (cursor) p.cursor = cursor;
    return this.request('session/list', p);
  }
  setMode(sessionId, modeId) { return this.request('session/set_mode', { sessionId, modeId }); }

  // prompt(sessionId, text, extra?) -> {stopReason}. `extra` is more
  // content blocks (a resource for the selection, say).
  prompt(sessionId, text, extra) {
    const blocks = [{ type: 'text', text }];
    for (const b of extra || []) blocks.push(b);
    return this.request('session/prompt', { sessionId, prompt: blocks });
  }

  cancel(sessionId) { this.notify('session/cancel', { sessionId }); }

  stop() {
    if (this.child && !this.closed) {
      this.child.stdin.end();
      const child = this.child;
      setTimeout(() => { if (!this.closed) child.kill(); }, 3000).unref();
    }
  }
}

module.exports = { AcpClient, AcpError, PROTOCOL_VERSION };
