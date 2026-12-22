// session.js -- what the chat view shows, folded from ACP session/update
// notifications, and what the approval prompt offers. No VS Code here either.
//
// The transcript is a list of entries: {role: 'user'|'agent'|'thought', text}
// for messages (consecutive chunks of one role join into one entry) and
// {role: 'tool', id, title, kind, status, diffs} for tool calls, updated in
// place as tool_call_update notifications arrive. Every diff a tool call
// carries ({path, oldText, newText}) is kept, so the extension can open any
// change in a diff editor after the fact.
'use strict';

class SessionModel {
  constructor(sessionId) {
    this.sessionId = sessionId;
    this.entries = [];
    this.tools = new Map();
    this.mode = null;
    this.commands = [];
  }

  addUser(text) { this._append('user', text, true); }

  _append(role, text, fresh) {
    const last = this.entries[this.entries.length - 1];
    if (!fresh && last && last.role === role) last.text += text;
    else this.entries.push({ role, text });
  }

  // apply(params) -> true when the update belonged to this session
  apply(params) {
    if (!params || params.sessionId !== this.sessionId) return false;
    const u = params.update || {};
    const text = u.content && u.content.type === 'text' ? u.content.text : '';
    switch (u.sessionUpdate) {
      case 'user_message_chunk': this._append('user', text); break;
      case 'agent_message_chunk': this._append('agent', text); break;
      case 'agent_thought_chunk': this._append('thought', text); break;
      case 'tool_call': {
        const t = { role: 'tool', id: u.toolCallId, title: u.title || 'tool', kind: u.kind,
                    status: u.status || 'pending', diffs: diffsOf(u.content), locations: u.locations || [] };
        const had = this.tools.get(u.toolCallId);
        if (had) Object.assign(had, t, { diffs: t.diffs.length ? t.diffs : had.diffs });
        else { this.tools.set(u.toolCallId, t); this.entries.push(t); }
        break;
      }
      case 'tool_call_update': {
        let t = this.tools.get(u.toolCallId);
        if (!t) {
          t = { role: 'tool', id: u.toolCallId, title: u.title || 'tool', status: 'pending', diffs: [], locations: [] };
          this.tools.set(u.toolCallId, t);
          this.entries.push(t);
        }
        if (u.status) t.status = u.status;
        if (u.title) t.title = u.title;
        const d = diffsOf(u.content);
        if (d.length) t.diffs = d;
        break;
      }
      case 'current_mode_update': this.mode = u.currentModeId; break;
      case 'available_commands_update': this.commands = u.availableCommands || []; break;
      default: break;
    }
    return true;
  }

  // Every change the session's tool calls proposed or made, newest last.
  diffs() {
    const out = [];
    for (const e of this.entries) if (e.role === 'tool') for (const d of e.diffs) out.push({ ...d, toolCallId: e.id, status: e.status });
    return out;
  }

  agentText() {
    return this.entries.filter((e) => e.role === 'agent').map((e) => e.text).join('');
  }
}

function diffsOf(content) {
  const out = [];
  for (const c of content || []) {
    if (c && c.type === 'diff' && typeof c.path === 'string') {
      out.push({ path: c.path, oldText: typeof c.oldText === 'string' ? c.oldText : null, newText: c.newText || '' });
    }
  }
  return out;
}

// ---- approvals --------------------------------------------------------------------
// A session/request_permission carries the tool call (with its diff for a
// write or edit) and the options boggart offers. The extension shows the
// options as a pick list; whatever the user does not pick -- dismissing the
// list included -- is answered `cancelled`, which boggart reads as a deny.

function permissionItems(params) {
  const tc = (params && params.toolCall) || {};
  const options = (params && params.options) || [];
  return options.map((o) => ({
    label: o.name || o.optionId,
    description: o.kind && o.kind.startsWith('allow') ? 'allow' : (o.kind && o.kind.startsWith('reject') ? 'reject' : ''),
    optionId: o.optionId,
    detail: tc.title || '',
  }));
}

function permissionOutcome(picked) {
  if (picked && typeof picked.optionId === 'string') return { outcome: { outcome: 'selected', optionId: picked.optionId } };
  return { outcome: { outcome: 'cancelled' } };
}

function permissionTitle(params) {
  const tc = (params && params.toolCall) || {};
  const d = diffsOf(tc.content)[0];
  return d ? `Boggart wants to ${tc.kind === 'edit' ? 'change' : 'write'} ${d.path}` : `Boggart asks: ${tc.title || 'run a tool'}`;
}

module.exports = { SessionModel, diffsOf, permissionItems, permissionOutcome, permissionTitle };
