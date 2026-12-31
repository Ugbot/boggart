#!/usr/bin/env node
// node_host.mjs -- a node host for the WASM step core (boggart-core.wasm,
// docs/wasm-core.md). It runs one agent turn: it loads the module, calls
// bog_init with the session and prompt, then loops bog_step, performing each
// effect the core returns until the core reports done.
//
//   node tools/wasm/node_host.mjs --core build/boggart-core.wasm \
//     --bucket <dir> --session <id> --prompt <text> --replies <file.json> \
//     [--parent <id>] [--tools <file.json> --answers <file.json>] [--base <dir>]
//
// --results <file.json> in place of --prompt carries on a suspended session:
// an array of { key, ok, value?, error? }, one per answered tool call.
//
// The bucket is a directory standing in for object storage: key "a/b" is file
// <dir>/a/b. It persists between runs, so a second run of the same session
// resumes from the state the first one wrote.
//
// Model calls are answered from --replies, a JSON array of recorded Anthropic
// Messages responses consumed in order. The core never sees a key or an
// endpoint either way; a live host would do the HTTP here instead.
//
// --tools declares tools of the host's own, an array in the Messages API's
// shape. This host cannot run any, so --answers maps a tool's name to the
// completion its calls get ({ "ok": true, "value": "..." } or
// { "suspended": true }); a tool with no entry is suspended.
//
// --base puts a directory under the session's files: what the session has not
// written is read from there. Nothing is ever written to it.
//
// Prints one JSON line: the core's final result plus what the host did.
// Exits 0 when the turn finished without errors, 1 otherwise.
import fs from 'node:fs';
import path from 'node:path';
import { WASI } from 'node:wasi';

function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (!a.startsWith('--')) throw new Error(`unexpected argument: ${a}`);
    const v = argv[i + 1];
    if (v === undefined) throw new Error(`${a} needs a value`);
    out[a.slice(2)] = v;
    i++;
  }
  for (const k of ['core', 'bucket', 'session', 'replies']) {
    if (!out[k]) throw new Error(`missing --${k}`);
  }
  if (!out.prompt === !out.results) throw new Error('give one of --prompt and --results');
  return out;
}

// Keys come from the core, which is not trusted with the host's filesystem:
// a key may only name a file inside the bucket directory.
function bucketPath(root, key) {
  if (typeof key !== 'string' || key === '' || key.includes('\0')) throw new Error(`bad key: ${key}`);
  const p = path.resolve(root, key);
  if (!p.startsWith(path.resolve(root) + path.sep)) throw new Error(`key escapes the bucket: ${key}`);
  return p;
}

const args = parseArgs(process.argv.slice(2));
const replies = JSON.parse(fs.readFileSync(args.replies, 'utf8'));
if (!Array.isArray(replies)) throw new Error('--replies must hold a JSON array');
const readJson = (p) => (p ? JSON.parse(fs.readFileSync(p, 'utf8')) : undefined);
const answers = readJson(args.answers) ?? {};
fs.mkdirSync(args.bucket, { recursive: true });

// No preopens: the module gets stdio and a clock from WASI and nothing else.
const wasi = new WASI({ version: 'preview1', args: [], env: {}, returnOnExit: true });
const mod = await WebAssembly.compile(fs.readFileSync(args.core));
// Node 18 (Ubuntu 24.04's package) has no getImportObject.
const imports = wasi.getImportObject?.() ?? { wasi_snapshot_preview1: wasi.wasiImport };
const inst = await WebAssembly.instantiate(mod, imports);
wasi.initialize(inst);
const ex = inst.exports;

function call(fn, obj) {
  const bytes = new TextEncoder().encode(JSON.stringify(obj));
  const p = ex.bog_alloc(bytes.length);
  new Uint8Array(ex.memory.buffer, p, bytes.length).set(bytes);
  const r = ex[fn](p, bytes.length);
  ex.bog_free(p);
  const n = ex.bog_result_len();
  // Copy out before the next call: the core reuses the result buffer.
  const text = new TextDecoder().decode(new Uint8Array(ex.memory.buffer, r, n).slice());
  return JSON.parse(text);
}

const host = { effects: [], model_calls: 0, puts: [], calls: [] };
let replyIx = 0;

function perform(eff) {
  host.effects.push(eff.kind);
  switch (eff.kind) {
    case 'store.get': {
      const p = bucketPath(args.bucket, eff.key);
      if (!fs.existsSync(p)) return { ok: true };
      // Session images and file blobs are bytes; they cross the JSON boundary
      // as base64 and are kept raw, so any SQLite can open the image.
      return { ok: true, value: fs.readFileSync(p).toString(eff.encoding === 'base64' ? 'base64' : 'utf8') };
    }
    case 'store.put': {
      const p = bucketPath(args.bucket, eff.key);
      fs.mkdirSync(path.dirname(p), { recursive: true });
      // Write then rename, so a host killed mid-write leaves the old state.
      fs.writeFileSync(p + '.tmp', eff.encoding === 'base64' ? Buffer.from(eff.body, 'base64') : eff.body);
      fs.renameSync(p + '.tmp', p);
      host.puts.push(eff.key);
      return { ok: true, value: true };
    }
    case 'model.call': {
      host.model_calls++;
      if (replyIx >= replies.length) return { ok: false, error: 'no recorded reply left' };
      return { ok: true, value: replies[replyIx++] };
    }
    case 'file.read': {
      const p = bucketPath(args.base, eff.path);
      if (!fs.existsSync(p)) return { ok: true };
      // Nor may a link in it lead out of it.
      bucketPath(fs.realpathSync(args.base), fs.realpathSync(p));
      return { ok: true, value: fs.readFileSync(p).toString('base64') };
    }
    case 'tool.call':
      host.calls.push({ key: eff.key, name: eff.name, input: eff.input });
      return { ok: true, ...(Object.hasOwn(answers, eff.name) ? answers[eff.name] : { suspended: true }) };
    default:
      return { ok: false, error: `host does not perform ${eff.kind}` };
  }
}

// JSON.stringify leaves out the options that were not given.
const init = call('bog_init', {
  session: args.session, parent: args.parent, prompt: args.prompt,
  results: readJson(args.results), tools: readJson(args.tools), base: args.base ? true : undefined,
});
let res;
if (!init.ok) {
  res = { done: true, errors: [init.error] };
} else {
  let completions = [];
  // A turn is a handful of steps; the bound turns a core that never finishes
  // into a reported failure instead of a hung test.
  for (let i = 0; i < 1000; i++) {
    res = call('bog_step', completions);
    if (res.done) break;
    const pending = Array.isArray(res.pending) ? res.pending : [];
    if (pending.length === 0) { res.errors = [...(res.errors || []), 'core blocked with nothing pending']; break; }
    completions = pending.map((eff) => {
      try { return { id: eff.id, ...perform(eff) }; }
      catch (e) { return { id: eff.id, ok: false, error: String(e.message || e) }; }
    });
  }
}
const errors = Array.isArray(res.errors) ? res.errors : [];
process.stdout.write(JSON.stringify({ ...res, errors, host }) + '\n');
process.exit(res.done && errors.length === 0 ? 0 : 1);
