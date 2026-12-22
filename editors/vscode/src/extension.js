// extension.js -- Boggart in VS Code. The editor is an ACP client of
// `boggart acp` (docs/acp.md, docs/vscode.md): it starts the agent as a child
// process in the workspace folder, shows the session's chat in a webview
// (a sidebar view, or an editor panel), opens every proposed change in a diff
// editor, routes approvals to a pick list, and lists the workspace's earlier
// sessions (boggart threads, made here or by any other client) to load one. Everything protocol-shaped is in acp.js and session.js; this
// file is only the VS Code side of it.
'use strict';

const vscode = require('vscode');
const { AcpClient } = require('./acp');
const { SessionModel, permissionItems, permissionOutcome, permissionTitle } = require('./session');

const DIFF_SCHEME = 'boggart-diff';
const VIEW_ID = 'boggart.chatView';

// Text behind boggart-diff: URIs, keyed by the URI's path. A proposed change
// is shown before it is on disk, so both sides come from here.
class DiffDocuments {
  constructor() { this.docs = new Map(); this.n = 0; }
  provideTextDocumentContent(uri) { return this.docs.get(uri.path) || ''; }
  put(path, text) {
    this.n += 1;
    const key = `/${this.n}/${path.replace(/^\/+/, '')}`;
    this.docs.set(key, text == null ? '' : text);
    return vscode.Uri.from({ scheme: DIFF_SCHEME, path: key });
  }
}

class Agent {
  constructor(context, output) {
    this.context = context;
    this.output = output;
    this.client = null;
    this.ready = null;
    this.model = null;
    this.listeners = new Set();
    this.diffDocs = new DiffDocuments();
    this.busy = false;
  }

  config() { return vscode.workspace.getConfiguration('boggart'); }

  cwd() {
    const f = vscode.workspace.workspaceFolders;
    return f && f.length ? f[0].uri.fsPath : undefined;
  }

  onChange(fn) { this.listeners.add(fn); return { dispose: () => this.listeners.delete(fn) }; }
  changed() { for (const fn of this.listeners) fn(this.model); }

  // Start the agent (once) and a session in the workspace, unless one is open.
  ensure() {
    if (this.ready) return this.ready;
    const started = this.start();
    this.ready = (async () => {
      await started;
      if (this.model) return this.model;
      const s = await this.client.newSession(this.cwd());
      this.model = new SessionModel(s.sessionId);
      this.model.mode = s.modes && s.modes.currentModeId;
      this.changed();
      return this.model;
    })();
    this.ready.catch((e) => { this.output.appendLine(String(e && e.message || e)); this.ready = null; });
    return this.ready;
  }

  // The agent process, initialized; no session yet.
  start() {
    if (this.started) return this.started;
    const cwd = this.cwd();
    if (!cwd) return Promise.reject(new Error('Boggart needs a folder open: a session works in a directory.'));
    const client = new AcpClient({ command: this.config().get('path') || 'boggart',
                                   args: this.config().get('args') || [], cwd });
    this.client = client;
    client.onPermission = (params) => this.askPermission(params);
    client.onReadTextFile = (params) => this.readTextFile(params);
    client.on('stderr', (t) => this.output.append(t));
    client.on('update', (params) => { if (this.model && this.model.apply(params)) this.changed(); });
    client.on('exit', () => {
      this.ready = null; this.started = null; this.client = null; this.model = null; this.busy = false; this.changed();
    });
    client.start();
    this.started = client.initialize();
    this.started.catch((e) => { this.output.appendLine(String(e && e.message || e)); this.started = null; });
    return this.started;
  }

  // listSessions() -> [{sessionId, title, cwd, updatedAt}], newest first:
  // the workspace's threads, every page of session/list
  async listSessions() {
    await this.start();
    const out = [];
    let cursor;
    for (let page = 0; page < 20; page++) {
      const r = await this.client.listSessions(this.cwd(), cursor);
      for (const s of (r && r.sessions) || []) out.push(s);
      cursor = r && r.nextCursor;
      if (!cursor) break;
    }
    out.sort((a, b) => String(b.updatedAt || '').localeCompare(String(a.updatedAt || '')));
    return out;
  }

  // loadSession(id): make it the chat's session. The agent replays the
  // transcript as session/update notifications before it answers, so the
  // model is in place first to fold them in.
  async loadSession(sessionId) {
    await this.start();
    if (this.busy) throw new Error('a turn is running: cancel it before switching sessions');
    const prev = this.model;
    this.model = new SessionModel(sessionId);
    this.changed();
    try {
      const s = await this.client.loadSession(sessionId, this.cwd());
      this.model.mode = s && s.modes && s.modes.currentModeId;
    } catch (e) {
      this.model = prev;
      this.changed();
      throw e;
    }
    this.ready = Promise.resolve(this.model);
    this.changed();
    return this.model;
  }

  async newSession() {
    const model = await this.ensure();
    const s = await this.client.newSession(this.cwd());
    this.model = new SessionModel(s.sessionId);
    this.model.mode = (s.modes && s.modes.currentModeId) || model.mode;
    this.changed();
    return this.model;
  }

  async prompt(text, extra) {
    if (!text || !text.trim()) return null;
    const model = await this.ensure();
    model.addUser(text);
    this.busy = true;
    this.changed();
    try {
      return await this.client.prompt(model.sessionId, text, extra);
    } finally {
      this.busy = false;
      this.changed();
    }
  }

  cancel() { if (this.client && this.model) this.client.cancel(this.model.sessionId); }

  stop() {
    if (this.client) this.client.stop();
    this.ready = null;
    this.started = null;
  }

  // An unsaved buffer is what the user is looking at: the agent reads that.
  async readTextFile(params) {
    const open = vscode.workspace.textDocuments.find((d) => d.uri.fsPath === params.path);
    if (open) return { content: open.getText() };
    const bytes = await vscode.workspace.fs.readFile(vscode.Uri.file(params.path));
    return { content: Buffer.from(bytes).toString('utf8') };
  }

  async showDiff(d) {
    const left = this.diffDocs.put(d.path + '.before', d.oldText);
    const right = this.diffDocs.put(d.path, d.newText);
    const name = d.path.split('/').pop();
    await vscode.commands.executeCommand('vscode.diff', left, right, `${name} (Boggart)`, { preview: true });
  }

  async askPermission(params) {
    const tc = (params && params.toolCall) || {};
    if (this.model && tc.toolCallId) {
      this.model.apply({ sessionId: params.sessionId, update: { sessionUpdate: 'tool_call', ...tc } });
      this.changed();
    }
    if (this.config().get('showDiffBeforeApproval') !== false) {
      for (const c of tc.content || []) {
        if (c && c.type === 'diff') await this.showDiff(c);
      }
    }
    const picked = await vscode.window.showQuickPick(permissionItems(params),
      { placeHolder: permissionTitle(params), ignoreFocusOut: true });
    return permissionOutcome(picked);
  }
}

// ---- the chat view ---------------------------------------------------------------------

function nonce() {
  let s = '';
  const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
  for (let i = 0; i < 32; i++) s += chars.charAt(Math.floor(Math.random() * chars.length));
  return s;
}

function chatHtml(webview) {
  const n = nonce();
  return `<!DOCTYPE html><html><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src ${webview.cspSource} 'unsafe-inline'; script-src 'nonce-${n}';">
<style>
body{font-family:var(--vscode-font-family);color:var(--vscode-foreground);padding:0 8px;}
.e{margin:8px 0;white-space:pre-wrap;} .user{color:var(--vscode-textLink-foreground);}
.thought{opacity:.6;font-style:italic;} .tool{font-family:var(--vscode-editor-font-family);opacity:.85;}
.tool a{cursor:pointer;color:var(--vscode-textLink-foreground);margin-left:6px;}
#bar{position:sticky;bottom:0;background:var(--vscode-editor-background);padding:6px 0;display:flex;gap:6px;}
textarea{flex:1;min-height:3em;color:inherit;background:var(--vscode-input-background);border:1px solid var(--vscode-input-border);}
</style></head><body><div id="log"></div>
<div id="bar"><textarea id="t" placeholder="Ask Boggart (Ctrl+Enter sends)"></textarea>
<button id="send">Send</button><button id="cancel">Cancel</button></div>
<script nonce="${n}">
const vscode = acquireVsCodeApi();
const log = document.getElementById('log'), t = document.getElementById('t');
function send(){ if(t.value.trim()){ vscode.postMessage({type:'prompt', text:t.value}); t.value=''; } }
document.getElementById('send').onclick = send;
document.getElementById('cancel').onclick = () => vscode.postMessage({type:'cancel'});
t.addEventListener('keydown', e => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) send(); });
window.addEventListener('message', ev => {
  const m = ev.data; if (m.type !== 'state') return;
  log.textContent = '';
  for (const e of m.entries) {
    const d = document.createElement('div'); d.className = 'e ' + e.role;
    if (e.role === 'tool') {
      d.textContent = '[' + e.status + '] ' + e.title;
      if (e.diffs && e.diffs.length) { const a = document.createElement('a'); a.textContent = 'diff';
        a.onclick = () => vscode.postMessage({type:'diff', toolCallId: e.id}); d.appendChild(a); }
    } else d.textContent = (e.role === 'user' ? '> ' : '') + e.text;
    log.appendChild(d);
  }
  document.getElementById('cancel').disabled = !m.busy;
  window.scrollTo(0, document.body.scrollHeight);
});
vscode.postMessage({type:'ready'});
</script></body></html>`;
}

// The chat in every webview showing it: the sidebar view (boggart.chatView)
// and, on request, an editor panel. Each gets the same state.
class ChatPanel {
  constructor(agent) {
    this.agent = agent;
    this.panel = null;
    this.view = null;
    this.webviews = new Set();
    agent.onChange(() => this.post());
  }

  attach(webview, onDispose) {
    webview.options = { enableScripts: true };
    webview.html = chatHtml(webview);
    this.webviews.add(webview);
    webview.onDidReceiveMessage((m) => this.receive(m));
    onDispose(() => this.webviews.delete(webview));
  }

  // WebviewViewProvider: VS Code calls this when the sidebar view first shows
  resolveWebviewView(view) {
    this.view = view;
    this.attach(view.webview, (fn) => view.onDidDispose(() => { this.view = null; fn(); }));
  }

  // show(): the sidebar view (focusing it makes VS Code resolve it), or the
  // editor panel when one is open
  async show() {
    if (this.panel) { this.panel.reveal(); return; }
    if (this.view) { if (this.view.show) this.view.show(true); return; }
    await vscode.commands.executeCommand(VIEW_ID + '.focus');
  }

  openInEditor() {
    if (this.panel) { this.panel.reveal(); return this.panel; }
    const p = vscode.window.createWebviewPanel('boggart.chat', 'Boggart', vscode.ViewColumn.Beside,
      { enableScripts: true, retainContextWhenHidden: true });
    this.panel = p;
    this.attach(p.webview, (fn) => p.onDidDispose(() => { this.panel = null; fn(); }));
    return p;
  }

  post() {
    const model = this.agent.model;
    const msg = { type: 'state', busy: this.agent.busy, entries: model ? model.entries : [],
                  sessionId: model ? model.sessionId : null };
    for (const w of this.webviews) w.postMessage(msg);
  }

  async receive(m) {
    try {
      if (m.type === 'ready') { this.post(); await this.agent.ensure(); }
      else if (m.type === 'prompt') await this.agent.prompt(m.text);
      else if (m.type === 'cancel') this.agent.cancel();
      else if (m.type === 'diff' && this.agent.model) {
        for (const d of this.agent.model.diffs()) if (d.toolCallId === m.toolCallId) await this.agent.showDiff(d);
      }
    } catch (e) {
      vscode.window.showErrorMessage(`Boggart: ${e && e.message || e}`);
    }
  }
}

// ---- activation ----------------------------------------------------------------------------

function activate(context) {
  const output = vscode.window.createOutputChannel('Boggart');
  const agent = new Agent(context, output);
  const chat = new ChatPanel(agent);
  const run = (fn) => async (...args) => {
    try { return await fn(...args); } catch (e) {
      vscode.window.showErrorMessage(`Boggart: ${e && e.message || e}`);
      return undefined;
    }
  };
  context.subscriptions.push(
    output,
    vscode.workspace.registerTextDocumentContentProvider(DIFF_SCHEME, agent.diffDocs),
    vscode.window.registerWebviewViewProvider(VIEW_ID, chat, { webviewOptions: { retainContextWhenHidden: true } }),
    vscode.commands.registerCommand('boggart.open', run(async () => { await chat.show(); await agent.ensure(); })),
    vscode.commands.registerCommand('boggart.openInEditor', run(async () => { chat.openInEditor(); await agent.ensure(); })),
    vscode.commands.registerCommand('boggart.newSession', run(async () => { await chat.show(); await agent.newSession(); })),
    vscode.commands.registerCommand('boggart.openSession', run(async () => {
      const list = await agent.listSessions();
      if (!list.length) { vscode.window.showInformationMessage('Boggart has no earlier session in this folder.'); return undefined; }
      const picked = await vscode.window.showQuickPick(list.map((s) => ({
        label: s.title || s.sessionId, description: s.updatedAt || '', detail: s.cwd || '', sessionId: s.sessionId,
      })), { placeHolder: 'Open a Boggart session' });
      if (!picked) return undefined;
      await chat.show();
      return agent.loadSession(picked.sessionId);
    })),
    vscode.commands.registerCommand('boggart.prompt', run(async (text) => {
      const t = typeof text === 'string' ? text : await vscode.window.showInputBox({ prompt: 'Ask Boggart' });
      if (!t) return undefined;
      await chat.show();
      return agent.prompt(t);
    })),
    vscode.commands.registerCommand('boggart.promptSelection', run(async () => {
      const ed = vscode.window.activeTextEditor;
      if (!ed) return undefined;
      const q = await vscode.window.showInputBox({ prompt: 'Ask Boggart about the selection' });
      if (!q) return undefined;
      const sel = ed.document.getText(ed.selection);
      await chat.show();
      return agent.prompt(q, [{ type: 'resource', resource: { uri: ed.document.uri.toString(),
        mimeType: 'text/plain', text: sel || ed.document.getText() } }]);
    })),
    vscode.commands.registerCommand('boggart.cancel', () => agent.cancel()),
    vscode.commands.registerCommand('boggart.showDiff', run(async () => {
      const all = agent.model ? agent.model.diffs() : [];
      if (!all.length) { vscode.window.showInformationMessage('Boggart has proposed no change yet.'); return; }
      await agent.showDiff(all[all.length - 1]);
    })),
    vscode.commands.registerCommand('boggart.stop', () => agent.stop()),
    { dispose: () => agent.stop() },
  );
  return { agent, chat };   // for tests and other extensions
}

function deactivate() {}

module.exports = { activate, deactivate, Agent, ChatPanel, DiffDocuments, chatHtml };
