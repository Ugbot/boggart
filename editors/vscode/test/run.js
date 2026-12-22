#!/usr/bin/env node
// editors/vscode/test/run.js -- the VS Code extension (BTEAM-82), without VS
// Code: a stand-in `vscode` module records what the extension asks the
// editor to do, and the real `boggart acp` (BOGGART_TEST_BIN) answers it,
// driven by the stand-in Messages API (tests/fixtures/http/messages_server.py).
//
//   1. session.js folds session/update into the chat (chunks join, tool calls
//      update in place, diffs kept) and maps a permission ask to pick-list
//      items and back; dismissing the list is `cancelled`, never an allow;
//   2. activation registers the commands and the diff document provider;
//   3. against `boggart acp`: a prompt starts the agent in the workspace
//      folder and streams the answer into the chat view; a write opens its
//      diff and asks; picking Allow writes the file, dismissing the pick
//      list leaves no file; the change stays openable from the chat;
//   4. the chat is a sidebar view (resolved when focused), also openable as
//      an editor panel, both sent the same state; Open Session lists the
//      folder's sessions and loads one, its transcript replayed into the chat.
//
// Needs node; the third part needs BOGGART_TEST_BIN, python3 and git, and is
// skipped without them (exit 77 when nothing else ran is not possible: parts
// 1 and 2 always run).
'use strict';

const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, spawnSync } = require('child_process');
const Module = require('module');

const HERE = __dirname;
const REPO = path.resolve(HERE, '..', '..', '..');
let checks = 0, fails = 0;
function ck(cond, msg) {
  checks += 1;
  if (!cond) { fails += 1; console.log('  FAIL: ' + msg); }
  return cond;
}

// ---- a stand-in vscode ---------------------------------------------------------------------
function fakeVscode(state) {
  class Emitter { constructor() { this.fns = []; } event(fn) { this.fns.push(fn); return { dispose() {} }; } fire(x) { for (const f of this.fns) f(x); } }
  const vscode = {
    ViewColumn: { Beside: -2, One: 1 },
    Uri: {
      from: (o) => ({ scheme: o.scheme, path: o.path, fsPath: o.path, toString() { return o.scheme + ':' + o.path; } }),
      file: (p) => ({ scheme: 'file', path: p, fsPath: p, toString() { return 'file://' + p; } }),
    },
    workspace: {
      workspaceFolders: state.folder ? [{ uri: { fsPath: state.folder } }] : undefined,
      textDocuments: [],
      getConfiguration: () => ({ get: (k) => state.config[k] }),
      registerTextDocumentContentProvider: (scheme, provider) => { state.providers[scheme] = provider; return { dispose() {} }; },
      fs: { readFile: async (u) => fs.readFileSync(u.fsPath) },
    },
    window: {
      createOutputChannel: () => ({ append: (t) => state.out.push(t), appendLine: (t) => state.out.push(t + '\n'), dispose() {} }),
      showQuickPick: async (items, opts) => { state.picks.push({ items, opts }); const f = state.pickAnswers.shift(); return f ? f(items) : undefined; },
      showInputBox: async () => state.inputs.shift(),
      showErrorMessage: (m) => state.errors.push(m),
      showInformationMessage: (m) => state.infos.push(m),
      activeTextEditor: undefined,
      registerWebviewViewProvider: (id, provider) => { state.viewProviders[id] = provider; return { dispose() {} }; },
      createWebviewPanel: (id, title) => {
        const recv = new Emitter(), disposed = new Emitter();
        const panel = {
          id, title, reveal() {}, onDidDispose: (fn) => disposed.event(fn),
          webview: { cspSource: 'vscode-resource:', html: '', posted: [],
            postMessage(m) { this.posted.push(m); return Promise.resolve(true); },
            onDidReceiveMessage: (fn) => recv.event(fn) },
          send: (m) => recv.fire(m),
        };
        state.panels.push(panel);
        return panel;
      },
    },
    commands: {
      registerCommand: (name, fn) => { state.commands[name] = fn; return { dispose() {} }; },
      executeCommand: async (name, ...args) => {
        state.executed.push({ name, args });
        // what VS Code does on <view>.focus: resolve the view the first time
        const m = /^(.*)\.focus$/.exec(name);
        const prov = m && state.viewProviders[m[1]];
        if (prov && !state.views.length) {
          const recv = new Emitter(), disposed = new Emitter();
          const view = { id: m[1], shown: 0, show() { this.shown += 1; }, onDidDispose: (fn) => disposed.event(fn),
            webview: { cspSource: 'vscode-resource:', html: '', posted: [],
              postMessage(x) { this.posted.push(x); return Promise.resolve(true); },
              onDidReceiveMessage: (fn) => recv.event(fn) },
            send: (x) => recv.fire(x) };
          state.views.push(view);
          prov.resolveWebviewView(view);
        }
      },
    },
  };
  return vscode;
}

function withVscode(state, fn) {
  const fake = fakeVscode(state);
  const orig = Module._load;
  Module._load = function (request, ...rest) { return request === 'vscode' ? fake : orig.call(this, request, ...rest); };
  try { return fn(); } finally { Module._load = orig; }
}

function newState(folder, config) {
  return { folder, config: config || {}, providers: {}, commands: {}, executed: [], picks: [], pickAnswers: [],
           inputs: [], errors: [], infos: [], out: [], panels: [],
           viewProviders: {}, views: [] };
}

async function main() {
  // ---- 1. session.js -----------------------------------------------------------------------
  const { SessionModel, permissionItems, permissionOutcome, permissionTitle } = require('../src/session');
  const m = new SessionModel('t_1');
  m.addUser('hi');
  ck(!m.apply({ sessionId: 't_2', update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'x' } } }),
     'an update for another session is not this one');
  m.apply({ sessionId: 't_1', update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'hel' } } });
  m.apply({ sessionId: 't_1', update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'lo' } } });
  ck(m.entries.length === 2 && m.entries[1].text === 'hello', 'agent chunks join into one entry');
  m.apply({ sessionId: 't_1', update: { sessionUpdate: 'tool_call', toolCallId: 'c1', title: 'write a.txt', kind: 'edit',
    status: 'pending', content: [{ type: 'diff', path: '/w/a.txt', oldText: null, newText: 'A\n' }] } });
  m.apply({ sessionId: 't_1', update: { sessionUpdate: 'tool_call_update', toolCallId: 'c1', status: 'completed' } });
  ck(m.entries.length === 3 && m.entries[2].status === 'completed', 'a tool call updates in place');
  ck(m.diffs().length === 1 && m.diffs()[0].newText === 'A\n' && m.diffs()[0].oldText === null, 'its diff is kept');
  m.apply({ sessionId: 't_1', update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'done' } } });
  ck(m.entries.length === 4, 'text after a tool call is a new entry');
  const ask = { sessionId: 't_1', toolCall: { toolCallId: 'c2', title: 'write b.txt', kind: 'edit',
    content: [{ type: 'diff', path: '/w/b.txt', newText: 'B' }] },
    options: [{ optionId: 'allow_once', name: 'Allow', kind: 'allow_once' },
              { optionId: 'reject_once', name: 'Reject', kind: 'reject_once' }] };
  const items = permissionItems(ask);
  ck(items.length === 2 && items[0].optionId === 'allow_once' && items[0].description === 'allow', 'options become pick items');
  assert.deepStrictEqual(permissionOutcome(items[1]), { outcome: { outcome: 'selected', optionId: 'reject_once' } });
  assert.deepStrictEqual(permissionOutcome(undefined), { outcome: { outcome: 'cancelled' } });
  checks += 2;
  ck(permissionTitle(ask).includes('/w/b.txt'), 'the ask names the file it changes');

  // ---- 2. activation ------------------------------------------------------------------------
  {
    const st = newState(undefined, {});
    const ext = withVscode(st, () => { delete require.cache[require.resolve('../src/extension')]; return require('../src/extension'); });
    const ctx = { subscriptions: [] };
    const api = ext.activate(ctx);
    const pkg = JSON.parse(fs.readFileSync(path.join(HERE, '..', 'package.json'), 'utf8'));
    for (const c of pkg.contributes.commands) ck(typeof st.commands[c.command] === 'function', 'registers ' + c.command);
    ck(st.providers['boggart-diff'] !== undefined, 'registers the diff document provider');
    const views = (pkg.contributes.views || {}).boggart || [];
    ck(views.some((v) => v.id === 'boggart.chatView' && v.type === 'webview'), 'contributes the sidebar chat view');
    ck((pkg.contributes.viewsContainers.activitybar || []).some((c) => c.id === 'boggart'
       && fs.existsSync(path.join(HERE, '..', c.icon))), 'in an activity bar container with its icon');
    ck(st.viewProviders['boggart.chatView'] !== undefined, 'registers the sidebar view provider');
    await st.commands['boggart.open']();
    ck(st.errors.some((e) => /folder open/.test(e)), 'with no folder open it says so rather than starting');
    ck(api && api.agent, 'activate returns the agent');
  }

  // ---- 3. against boggart acp -------------------------------------------------------------------
  const BIN = process.env.BOGGART_TEST_BIN;
  const havePy = spawnSync('python3', ['--version']).status === 0;
  const haveGit = spawnSync('git', ['--version']).status === 0;
  if (!BIN || !havePy || !haveGit || process.platform === 'win32') {
    console.log('vscode: the boggart acp part skipped (needs BOGGART_TEST_BIN, python3, git)');
  } else {
    await endToEnd(BIN);
  }

  console.log(`vscode: ${checks} checks, ${fails} failed`);
  process.exit(fails === 0 ? 0 : 1);
}

function waitFor(pred, ms, what) {
  const until = Date.now() + ms;
  return new Promise((resolve, reject) => {
    const tick = () => {
      if (pred()) return resolve();
      if (Date.now() > until) return reject(new Error('timed out waiting for ' + what));
      setTimeout(tick, 50);
    };
    tick();
  });
}

async function endToEnd(BIN) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'bogvsc-'));
  const home = path.join(root, 'home'), bh = path.join(root, 'bh'), ws = path.join(root, 'ws');
  for (const d of [home, bh, ws]) fs.mkdirSync(d, { recursive: true, mode: 0o700 });
  const git = (...a) => spawnSync('git', ['-C', ws, '-c', 'user.name=t', '-c', 'user.email=t@example.invalid',
                                          '-c', 'commit.gpgsign=false', ...a]);
  spawnSync('git', ['init', '-q', '-b', 'main', ws]);
  fs.writeFileSync(path.join(ws, 'README'), 'scratch\n');
  git('add', '-A'); git('commit', '-q', '-m', 'init');

  const script = [
    { text: 'hello from boggart' },
    { tool_use: { id: 'toolu_y1', name: 'write', input: { path: 'yes.txt', content: 'yes\n' } } },
    { text: 'wrote yes' },
    { tool_use: { id: 'toolu_n1', name: 'write', input: { path: 'no.txt', content: 'no\n' } } },
    { text: 'left it' },
  ];
  fs.writeFileSync(path.join(root, 'script.json'), JSON.stringify(script));
  const srv = spawn('python3', [path.join(REPO, 'tests/fixtures/http/messages_server.py'),
                                path.join(root, 'requests.jsonl'), '170', path.join(root, 'script.json')],
                    { stdio: ['ignore', 'pipe', 'inherit'] });
  const port = await new Promise((resolve, reject) => {
    let buf = '';
    srv.stdout.on('data', (d) => { buf += d; const nl = buf.indexOf('\n'); if (nl >= 0) resolve(parseInt(buf.slice(0, nl), 10)); });
    srv.on('exit', () => reject(new Error('messages server exited')));
  });

  for (const k of Object.keys(process.env)) {
    if (k.startsWith('BOGGART_') && k !== 'BOGGART_TEST_BIN') delete process.env[k];
    if (k.startsWith('ANTHROPIC_') || k.startsWith('OPENAI_')) delete process.env[k];
  }
  Object.assign(process.env, { HOME: home, BOGGART_HOME: bh, GIT_CONFIG_NOSYSTEM: '1', ANTHROPIC_API_KEY: 'test-key',
    ANTHROPIC_BASE_URL: 'http://127.0.0.1:' + port, GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@example.invalid',
    GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@example.invalid' });

  const st = newState(ws, { path: BIN, args: ['--model', 'claude-test-local'], showDiffBeforeApproval: true });
  const ext = withVscode(st, () => { delete require.cache[require.resolve('../src/extension')]; return require('../src/extension'); });
  const ctx = { subscriptions: [] };
  const { agent, chat } = ext.activate(ctx);
  try {
    // a prompt from the command palette opens the chat and starts the agent
    const r1 = await st.commands['boggart.prompt']('say hi');
    ck(r1 && r1.stopReason === 'end_turn', 'the prompt ends end_turn: ' + JSON.stringify(r1));
    ck(agent.model && agent.model.sessionId.startsWith('t_'), 'a session (a boggart thread) in the workspace');
    ck(agent.model.agentText().includes('hello from boggart'), 'the answer streams into the chat: ' + agent.model.agentText());
    ck(st.panels.length === 0, 'no editor panel was opened for it');
    const panel = st.views[0];
    ck(panel && panel.id === 'boggart.chatView', 'the chat opened in the sidebar view');
    ck(panel && panel.webview.html.includes('Content-Security-Policy'), 'the chat view is a webview with a CSP');
    const lastState = () => panel.webview.posted.filter((x) => x.type === 'state').pop();
    ck(lastState() && lastState().entries.some((e) => e.role === 'agent' && e.text.includes('hello')),
       'the chat view is sent the transcript');

    // Allow: the diff is shown first, then the file is written
    st.pickAnswers.push((items) => items.find((i) => i.optionId === 'allow_once'));
    const r2 = await st.commands['boggart.prompt']('write yes');
    ck(r2 && r2.stopReason === 'end_turn', 'the write turn ends');
    ck(st.picks.length === 1, 'one approval was asked: ' + st.picks.length);
    ck(st.picks[0] && /yes\.txt/.test(st.picks[0].opts.placeHolder), 'the ask names the file');
    const diffCall = st.executed.find((e) => e.name === 'vscode.diff');
    ck(diffCall, 'the change opened in a diff editor before the answer');
    if (diffCall) {
      const prov = st.providers['boggart-diff'];
      ck(prov.provideTextDocumentContent(diffCall.args[1]) === 'yes\n', 'its right side is the proposed text');
      ck(prov.provideTextDocumentContent(diffCall.args[0]) === '', 'its left side is the (absent) old file');
    }
    ck(fs.existsSync(path.join(ws, 'yes.txt')) && fs.readFileSync(path.join(ws, 'yes.txt'), 'utf8') === 'yes\n',
       'Allow wrote the file');

    // dismissing the pick list is a deny
    const before = st.executed.length;
    const r3 = await st.commands['boggart.prompt']('write no');
    ck(r3 && r3.stopReason === 'end_turn', 'the second write turn ends');
    ck(st.picks.length === 2, 'the second write asked too');
    ck(!fs.existsSync(path.join(ws, 'no.txt')), 'dismissing the ask wrote nothing');
    ck(st.executed.length > before, 'and its diff was shown as well');

    // the change stays openable from the chat
    const yes = agent.model.diffs().find((d) => d.path.endsWith('yes.txt'));
    ck(yes, 'the chat keeps the change');
    const n = st.executed.length;
    panel.send({ type: 'diff', toolCallId: yes && yes.toolCallId });
    await waitFor(() => st.executed.length > n, 5000, 'the diff from the chat');
    ck(st.executed[st.executed.length - 1].name === 'vscode.diff', 'a click in the chat reopens the diff');
    await st.commands['boggart.showDiff']();
    ck(st.executed[st.executed.length - 1].name === 'vscode.diff', 'Show Last Change opens the newest diff');

    // ---- 4. the editor panel, and sessions --------------------------------------------------
    await st.commands['boggart.openInEditor']();
    const ed = st.panels[0];
    ck(ed && ed.webview.html.includes('Content-Security-Policy'), 'Open Chat in Editor opens a panel');
    ed.send({ type: 'ready' });
    await waitFor(() => ed.webview.posted.some((x) => x.type === 'state'), 5000, 'the panel state');
    ck(ed.webview.posted.filter((x) => x.type === 'state').pop().entries.length === lastState().entries.length,
       'the panel shows the same chat as the sidebar');

    const first = agent.model.sessionId;
    await st.commands['boggart.newSession']();
    ck(agent.model.sessionId !== first && agent.model.entries.length === 0, 'New Session starts an empty chat');
    ck(lastState().sessionId === agent.model.sessionId, 'and the views follow it');
    st.pickAnswers.push((items) => items.find((i) => i.sessionId === first));
    const loaded = await st.commands['boggart.openSession']();
    const listed = st.picks[st.picks.length - 1];
    ck(listed && listed.items.length >= 2 && listed.items.some((i) => i.sessionId === first),
       'Open Session lists the folder\'s sessions: ' + JSON.stringify(listed && listed.items.map((i) => i.sessionId)));
    ck(loaded && agent.model.sessionId === first, 'picking one loads it');
    ck(agent.model.agentText().includes('hello from boggart') && agent.model.entries.some((e) => e.role === 'user'),
       'its transcript is replayed into the chat: ' + agent.model.agentText().slice(0, 200));
    ck(lastState().sessionId === first && lastState().entries.length > 0, 'and the sidebar shows it');
    const r4 = st.picks.length;
    st.pickAnswers.push(() => undefined);
    await st.commands['boggart.openSession']();
    ck(st.picks.length === r4 + 1 && agent.model.sessionId === first, 'dismissing the list keeps the session');
    ck(st.errors.length === 0, 'no errors shown: ' + st.errors.join('; '));
  } finally {
    agent.stop();
    for (const s of ctx.subscriptions) if (s && s.dispose) s.dispose();
    srv.kill();
    await waitFor(() => agent.client === null, 8000, 'the agent to exit').catch(() => {});
  }
  void chat;
}

main().catch((e) => { console.log('  FAIL: ' + (e && e.stack || e)); process.exit(1); });
