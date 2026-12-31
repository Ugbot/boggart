// Open a page in a headless Chrome and drive it over the DevTools protocol:
// real mouse and key events, Lua through studio_eval, PNG captures.
//
//   node drive.mjs --chrome BIN --dir build-studio-web/frame/page --out DIR
//        [--url URL] [--isolate] [--dpr N] [--size WxH] [--steps FILE]
//
// Needs node 22 or later (the emsdk's own will do) and nothing from npm.
// --dir is served on a loopback port; --url opens an address instead, such as a
// static mount of `boggart serve`. --isolate sends COOP and COEP, which the
// threads build needs. --steps is a JSON list, run in order; without it the
// page is given time to start and captured once. One key per step:
//   {"wait": "js"}  {"sleep": ms}  {"js": "js"}  {"lua": "source"}  {"shot": "name"}
//   {"click": [x, y]}  {"text": "typed"}  {"key": "Enter", "vk": 13}
//   {"chord": "p"}  control and a letter  {"ime": "composed", "commit": "text"}
import http from 'node:http'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { spawn } from 'node:child_process'
import { parseArgs } from 'node:util'

const str = { type: 'string' }
const { values: opt } = parseArgs({ options: { chrome: str, dir: str, out: { ...str, default: '.' }, url: str,
  steps: str, dpr: { ...str, default: '1' }, size: { ...str, default: '1280x800' }, isolate: { type: 'boolean' } } })
if (!opt.chrome || !(opt.dir || opt.url)) { console.error('drive.mjs: --chrome and one of --dir, --url are required'); process.exit(2) }
const [width, height] = opt.size.split('x').map(Number)
const sleep = ms => new Promise(ok => setTimeout(ok, ms))
const began = Date.now()
const say = s => console.log(`${((Date.now() - began) / 1000).toFixed(2)}s ${s}`)

const types = { '.html': 'text/html', '.js': 'text/javascript', '.wasm': 'application/wasm' }
const server = http.createServer((q, r) => {
  const file = path.join(opt.dir || '.', path.normalize(decodeURIComponent(new URL(q.url, 'http://x').pathname)))
  if (!fs.existsSync(file) || !fs.statSync(file).isFile()) { r.writeHead(404).end(); return }
  const isolate = opt.isolate ? { 'cross-origin-opener-policy': 'same-origin', 'cross-origin-embedder-policy': 'require-corp' } : {}
  r.writeHead(200, { 'content-type': types[path.extname(file)] || 'application/octet-stream', 'cache-control': 'no-store', ...isolate })
  fs.createReadStream(file).pipe(r)
})
await new Promise(ok => server.listen(0, '127.0.0.1', ok))
const url = opt.url || `http://127.0.0.1:${server.address().port}/index.html`

fs.mkdirSync(opt.out, { recursive: true })
const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'studio-web-'))
const chrome = spawn(opt.chrome, [`--user-data-dir=${profile}`, '--remote-debugging-port=0', '--headless',
  `--window-size=${width},${height}`, '--no-first-run', '--disable-background-networking', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] })
process.on('exit', () => chrome.kill('SIGKILL'))
const address = await new Promise((ok, no) => {
  let err = ''
  chrome.stderr.on('data', d => { err += d; const m = err.match(/ws:\/\/\S+/); if (m) ok(m[0]) })
  chrome.on('exit', () => no(new Error('the browser ended: ' + err.slice(-400))))
})
const ws = new WebSocket(address)
await new Promise(ok => { ws.onopen = ok })
let serial = 0, session
const waiting = new Map()
ws.onmessage = e => {
  const m = JSON.parse(e.data)
  if (m.id) { const w = waiting.get(m.id); waiting.delete(m.id); if (w) m.error ? w.no(new Error(m.error.message)) : w.ok(m.result); return }
  if (m.method === 'Runtime.consoleAPICalled') say(`[${m.params.type}] ` + m.params.args.map(a => a.value ?? a.description ?? a.type).join(' '))
  if (m.method === 'Runtime.exceptionThrown') say('[exception] ' + (m.params.exceptionDetails.exception?.description || m.params.exceptionDetails.text))
}
const send = (method, params = {}) => new Promise((ok, no) => {
  const id = ++serial
  waiting.set(id, { ok, no })
  ws.send(JSON.stringify({ id, method, params, ...(session ? { sessionId: session } : {}) }))
  setTimeout(() => no(new Error(`no answer to ${method} in 20 s: the page is not returning to the browser`)), 20000).unref()
})
const js = async expression => {
  const r = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true })
  if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text)
  return r.result.value
}
const key = (type, k, code, vk, modifiers = 0, text) => send('Input.dispatchKeyEvent', { type, key: k, code, windowsVirtualKeyCode: vk, modifiers, text })
const run = {
  sleep, js: async s => say(JSON.stringify(await js(s))),
  lua: async s => say(await js(`lua(${JSON.stringify(s)})`)),
  async wait(s) { for (const end = Date.now() + 30000; !await js(s).catch(() => false); await sleep(50)) if (Date.now() > end) throw new Error('timed out waiting for ' + s) },
  async shot(name) { const file = path.join(opt.out, name + '.png'); fs.writeFileSync(file, Buffer.from((await send('Page.captureScreenshot')).data, 'base64')); say(file) },
  async click([x, y]) {
    await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y })
    for (const type of ['mousePressed', 'mouseReleased']) await send('Input.dispatchMouseEvent', { type, x, y, button: 'left', clickCount: 1 })
  },
  async text(s) { for (const c of s) { await key('keyDown', c, '', c.toUpperCase().charCodeAt(0), 0, c); await key('keyUp', c, '', 0) } },
  async key(k, { vk = 0 }) { await key('keyDown', k, k, vk); await key('keyUp', k, k, vk) },
  async chord(c) {
    const vk = c.toUpperCase().charCodeAt(0), code = 'Key' + c.toUpperCase()
    await key('rawKeyDown', 'Control', 'ControlLeft', 17, 2); await key('rawKeyDown', c, code, vk, 2)
    await key('keyUp', c, code, vk, 2); await key('keyUp', 'Control', 'ControlLeft', 17)
  },
  async ime(s, { commit }) { await send('Input.imeSetComposition', { text: s, selectionStart: s.length, selectionEnd: s.length }); if (commit) await send('Input.insertText', { text: commit }) },
}

let status = 0
try {
  const { targetId } = await send('Target.createTarget', { url: 'about:blank' })
  session = (await send('Target.attachToTarget', { targetId, flatten: true })).sessionId
  await send('Runtime.enable'); await send('Page.enable')
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: Number(opt.dpr), mobile: false })
  await send('Page.navigate', { url })
  const steps = opt.steps ? JSON.parse(fs.readFileSync(opt.steps, 'utf8'))
    : [{ wait: 'window.aborted || marks.core_initialized || marks.run_enter' }, { sleep: 1500 }, { js: 'marks' }, { shot: 'studio' }]
  for (const step of steps) for (const name of Object.keys(step)) if (run[name]) await run[name](step[name], step)
  const aborted = await js('window.aborted')
  if (aborted) { say('the module aborted: ' + aborted); status = 1 }
} catch (e) { say('FAILED ' + e.message); status = 1 }
server.close()
process.exit(status)
