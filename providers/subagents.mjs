// Sub-agents and background tasks a chat started, and what the chat is really doing.
//
// Claude Code: an `Agent` (or older `Task`) call starts a sub-agent. Its tool result says "Async agent launched"
// (with the agent's id) when it runs in the background, or is the agent's answer when it ran in the foreground.
// A background agent's end arrives as a <task-notification> (completed, failed, killed); its report usually
// comes first as an <agent-message from="<agent id>"> hand-back. Both are queued for the main agent: the
// transcript has them as `queue-operation` enqueue entries (always), and as `queued_command` attachments or
// plain user entries when they start a turn. A SendMessage that resumes a finished agent says so in its result
// (resumedAgentId). Background commands (Bash with run_in_background) start a task the same way and end with a
// <task-notification> for their task id.
//
// While background agents run, Claude Code holds the turn's result back and its session status stays "busy",
// so a chat looks like it's thinking long after the main agent finished its turn. The main agent's own state
// comes from its last message: a reply that ended (stop_reason end_turn) means it's waiting, not working.
//
// Codex and Forge: a thread's turns carry `subAgentActivity` items (started, interacted, interrupted,
// completed) for each agent thread it spawned, and older builds `collabAgentToolCall` items (spawnAgent, with
// the agents' states). A sub-agent there is a thread of its own.

export const AGENT_TOOLS = new Set(['Agent', 'Task']);
const REDIRECT = /report was delivered to you as a message from/i;
const CONTINUES = new Set(['tool_use', 'pause_turn']);   // stop reasons after which the main agent keeps going
const MAX_REPORT = 20000;

const tsOf = (d) => { const t = Date.parse(d?.timestamp || ''); return Number.isFinite(t) ? t : null; };
const isTrue = (v) => v === true || v === 'true';
function clip(s, n) { s = String(s ?? ''); return s.length > n ? s.slice(0, n - 1) + '…' : s; }
export function oneLine(s, n = 160) { return clip(String(s ?? '').replace(/\s+/g, ' ').trim(), n); }
function textOf(content) {
  if (typeof content === 'string') return content;
  if (Array.isArray(content)) return content.map((c) => (typeof c === 'string' ? c : c?.type === 'text' ? c.text || '' : '')).join('\n');
  return '';
}

/**
 * Every <task-notification> in a text: { raw, taskIds, taskId, toolUseId, status, summary, result, toolUses, durationMs }.
 * One can name several tasks (Claude Code reopening a chat lists the agents the last process left behind).
 */
export function parseNotifications(text) {
  const s = String(text || '');
  if (!s.includes('<task-notification>')) return [];
  const out = [];
  for (const m of s.matchAll(/<task-notification>([\s\S]*?)<\/task-notification>/g)) {
    const body = m[1];
    const tag = (t) => { const x = body.match(new RegExp(`<${t}>([\\s\\S]*?)</${t}>`)); return x ? x[1].trim() : null; };
    const usage = tag('usage');
    const num = (t) => { const x = usage && usage.match(new RegExp(`<${t}>(\\d+)</${t}>`)); return x ? Number(x[1]) : null; };
    const taskIds = [...body.matchAll(/<task-id>([\s\S]*?)<\/task-id>/g)].map((x) => x[1].trim());
    out.push({ raw: m[0], taskIds, taskId: taskIds[0] || null, toolUseId: tag('tool-use-id'), status: tag('status'), summary: tag('summary'),
      result: tag('result'), taskType: tag('task-type'), toolUses: num('tool_uses'), durationMs: num('duration_ms') });
  }
  return out;
}

/** Every <agent-message from="…"> in a text: { from, text } (text as sent, preamble and all). */
export function parseAgentMessages(text) {
  const s = String(text || '');
  if (!s.includes('<agent-message')) return [];
  return [...s.matchAll(/<agent-message from="([^"]+)"[^>]*>([\s\S]*?)<\/agent-message>/g)].map((m) => ({ from: m[1], text: m[2] }));
}

// Lines the harness adds around an agent's words (hand-back preamble, safety notes, relayed-content notices).
const FRAMING = /^(\[Subagent hand-back\]|\[harness[ :,]|\[Harness note|SECURITY WARNING:|(<|&lt;)artifact-content-authored-by-others\/(>|&gt;)|This agent read Artifact content|The (result|report) below may relay)/i;
const unescape = (s) => s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&amp;/g, '&');

/** An agent's report without the harness's framing lines, and without the indent it adds to every line. */
export function cleanReport(text) {
  const lines = String(text || '').split('\n').filter((l) => !FRAMING.test(l.trim()));
  const indents = lines.filter((l) => l.trim()).map((l) => l.match(/^ */)[0].length);
  const cut = indents.length ? Math.min(...indents) : 0;
  return lines.map((l) => l.slice(cut)).join('\n').trim();
}

/** The first line worth showing from an agent's answer (markdown marks and harness notes dropped). */
export function summaryFrom(text) {
  if (!text || REDIRECT.test(text)) return null;
  for (const raw of String(text).split('\n')) {
    const l = unescape(raw).replace(/^\s*(#{1,6}\s+|[-*+]\s+|>\s*|\d+[.)]\s+)/, '').replace(/\*\*|__|`/g, '').trim();
    if (l && !FRAMING.test(l)) return oneLine(l, 200);
  }
  return null;
}

/** completed / failed / killed (Claude Code), stopped (the SDK's word) -> done, failed, stopped. */
function endState(status) {
  return status === 'completed' ? 'done' : status === 'failed' ? 'failed' : status === 'killed' || status === 'stopped' ? 'stopped' : null;
}

/**
 * Reads a Claude Code transcript entry by entry (in file order) and keeps track of the sub-agents and
 * background tasks it started, and whether the main agent is mid-turn. `sidechain` is for a sub-agent's own
 * transcript, where every entry is marked as a sidechain.
 */
export class AgentTracker {
  constructor({ sidechain = false } = {}) {
    this.sidechain = sidechain;
    this.agents = new Map();    // Agent tool use id -> agent
    this.byAgentId = new Map(); // agent id -> tool use id
    this.tasks = new Map();     // background task id -> task
    this.calls = new Map();     // recent tool calls that can end up in the background: id -> { name, description, at, bg }
    this.sends = new Map();     // SendMessage tool use id -> recipient
    this.seen = new Set();      // notifications and reports already applied (each can be written up to three times)
    this.ended = new Map();     // every task id a notification ended, known here or not -> its end state
    this.mainIdle = false;      // the main agent ended its turn (only waiting, if anything still runs)
    this.version = 0;           // bumps whenever an agent or task changes
  }

  add(d) {
    if (!d || typeof d !== 'object') return;
    const type = d.type;
    if (type === 'queue-operation') {
      if (d.operation === 'enqueue' && typeof d.content === 'string') this.text(d.content, tsOf(d));
      return;
    }
    if (d.isSidechain && !this.sidechain) return;
    if (type === 'attachment') {
      const a = d.attachment;
      if (a?.type !== 'queued_command') return;
      // Something queued reached the main agent (your message mid-turn, a notification): it's working on it.
      this.text(textOf(a.prompt), tsOf(d));
      this.mainIdle = false;
      return;
    }
    if ((type !== 'user' && type !== 'assistant') || !d.uuid) return;   // copies inside request records have no uuid
    const ts = tsOf(d);
    const content = d.message?.content;
    if (type === 'assistant') {
      for (const c of Array.isArray(content) ? content : []) if (c?.type === 'tool_use') this.toolUse(c, ts);
      const sr = d.message?.stop_reason;
      this.mainIdle = !!sr && !CONTINUES.has(sr);
      return;
    }
    if (typeof content === 'string') {
      this.text(content, ts);
      const c = content.trim();
      if (c.startsWith('<command-name>') || c.startsWith('<local-command')) return;   // a slash command: no turn
      this.mainIdle = /^\[Request interrupted/.test(c);
      return;
    }
    let interrupted = false;
    for (const c of Array.isArray(content) ? content : []) {
      if (c?.type === 'tool_result') this.toolResult(c, d.toolUseResult, ts);
      else if (c?.type === 'text') { this.text(c.text, ts); if (/^\[Request interrupted/.test(c.text || '')) interrupted = true; }
    }
    this.mainIdle = interrupted;
  }

  toolUse(c, ts) {
    const i = c.input || {};
    if (AGENT_TOOLS.has(c.name)) {
      if (this.agents.has(c.id)) return;
      this.agents.set(c.id, {
        id: c.id, agentId: null, description: oneLine(i.description || i.prompt || 'Agent', 100), type: i.subagent_type || 'general-purpose',
        background: isTrue(i.run_in_background), state: 'running', startedAt: ts, runAt: ts, endedAt: null, summary: null, report: null,
        toolUses: null, model: i.model || null,
      });
      this.version++;
      return;
    }
    if (c.name === 'SendMessage') { const to = i.to || i.recipient; if (to) this.sends.set(c.id, String(to)); return; }
    if (c.name === 'Bash' || isTrue(i.run_in_background)) {
      this.calls.set(c.id, { name: c.name, description: oneLine(i.description || i.command || c.name, 100), at: ts, bg: isTrue(i.run_in_background) });
      if (this.calls.size > 300) this.calls.delete(this.calls.keys().next().value);
    }
  }

  toolResult(c, tur, ts) {
    const id = c.tool_use_id;
    const text = textOf(c.content);
    tur = tur && typeof tur === 'object' ? tur : null;
    const a = this.agents.get(id);
    if (a) {
      const agentId = tur?.agentId || (text.match(/agentId: ([\w-]+)/) || [])[1] || null;
      if (agentId) this.link(a, agentId);
      const launched = tur?.status === 'async_launched' || tur?.isAsync === true || /^\s*Async agent launched/.test(text);
      if (launched) a.background = true;
      else if (!a.endedAt) {
        // A foreground agent came back (or was stopped while it ran).
        a.state = c.is_error ? (/interrupt/i.test(text) ? 'stopped' : 'failed') : 'done';
        a.endedAt = ts;
        if (!REDIRECT.test(text)) { a.summary = summaryFrom(text) || a.summary; if (!a.report) a.report = clip(text.trim(), MAX_REPORT); }
        if (tur?.totalToolUseCount != null) a.toolUses = tur.totalToolUseCount;
      }
      this.version++;
      return;
    }
    const to = this.sends.get(id);
    if (to != null) {
      this.sends.delete(id);
      const resumed = tur?.resumedAgentId || (text.match(/"resumedAgentId":"([\w-]+)"/) || [])[1];
      const r = resumed && this.agent(resumed);
      if (r) { r.state = 'running'; r.runAt = ts; r.endedAt = null; this.version++; }
      return;
    }
    const call = this.calls.get(id);
    const taskId = tur?.backgroundTaskId || (/background/i.test(text) && (text.match(/with ID: ([\w-]+)/) || [])[1]);
    if (call) this.calls.delete(id);
    if (taskId && !c.is_error && !this.tasks.has(taskId)) {
      this.tasks.set(taskId, { id: taskId, toolUseId: id, name: call?.name || 'Bash', description: call?.description || 'Background command',
        state: 'running', startedAt: call?.at ?? ts, endedAt: null, summary: null });
      this.version++;
    }
  }

  /** Notifications and agents' reports inside any text the main agent was given. */
  text(s, ts) {
    if (!s || (!s.includes('<task-notification>') && !s.includes('<agent-message'))) return;
    for (const n of parseNotifications(s)) this.notify(n, ts);
    for (const m of parseAgentMessages(s)) this.report(m, ts);
  }

  notify(n, ts) {
    if (this.seen.has(n.raw)) return;
    this.seen.add(n.raw);
    const state = endState(n.status);
    if (!state) return;
    // A reopened chat's notice about agents its last process left running: whether they still run is up to
    // that process (an older one can still be at it, say Omni's while the Mac app reopened the chat).
    if (!n.toolUseId && (n.taskIds.length > 1 || /didn't finish before the previous session ended/i.test(n.summary || ''))) return;
    for (const tid of n.taskIds) this.ended.set(tid, state);
    const a = (n.toolUseId && this.agents.get(n.toolUseId)) || this.agent(n.taskId);
    if (a) {
      if (n.taskId && !a.agentId) this.link(a, n.taskId);
      a.state = state; a.endedAt = ts; a.background = true;
      if (n.toolUses != null) a.toolUses = n.toolUses;
      const r = n.result && !REDIRECT.test(n.result) ? n.result.trim() : null;
      if (r) { a.summary = summaryFrom(r) || a.summary; a.report = clip(r, MAX_REPORT); }
      else if (state === 'failed' && n.summary) a.summary = oneLine(n.summary, 200);
      this.version++;
      return;
    }
    const t = (n.taskId && this.tasks.get(n.taskId)) || [...this.tasks.values()].find((x) => n.toolUseId && x.toolUseId === n.toolUseId);
    if (t) { t.state = state; t.endedAt = ts; t.summary = n.summary ? oneLine(n.summary, 200) : null; this.version++; }
  }

  report(m, ts) {
    const a = this.agent(m.from);
    if (!a) return;
    const key = `${m.from}\n${m.text}`;
    if (this.seen.has(key)) return;
    this.seen.add(key);
    const text = cleanReport(m.text);
    if (!text) return;
    a.report = clip(text, MAX_REPORT);
    a.summary = summaryFrom(text) || a.summary;
    a.reportAt = ts;
    this.version++;
  }

  link(a, agentId) { a.agentId = agentId; this.byAgentId.set(agentId, a.id); }
  agent(agentId) { const id = agentId && this.byAgentId.get(agentId); return id ? this.agents.get(id) : null; }

  /**
   * What a phone shows. `alive`: the chat's Claude Code process is running; `since`: when it started (ms).
   * Agents and tasks only run inside that process, so one it didn't run (or none at all) is stopped.
   */
  list({ alive = true, since = 0 } = {}) {
    return [...this.agents.values()].map((a) => ({
      id: a.id, agentId: a.agentId, description: a.description, type: a.type, background: a.background,
      state: a.state === 'running' && !runningNow(a, alive, since) ? 'stopped' : a.state,
      startedAt: a.startedAt, endedAt: a.endedAt, summary: a.summary, toolUses: a.toolUses, model: a.model,
    }));
  }

  /** { mainIdle, agents, tasks }: whether the main agent is between turns, and what still runs in the background. */
  activity({ alive = true, since = 0 } = {}) {
    let agents = 0, tasks = 0;
    for (const a of this.agents.values()) if (a.background && runningNow(a, alive, since)) agents++;
    for (const t of this.tasks.values()) if (t.state === 'running' && alive && !(since && t.startedAt && t.startedAt < since - 5000)) tasks++;
    return { mainIdle: this.mainIdle, agents, tasks };
  }
}

function runningNow(a, alive, since) {
  return a.state === 'running' && alive && !(since && a.runAt && a.runAt < since - 5000);
}

/**
 * The chat's honest state from its process's state ('running', 'needs_you', 'idle'…) and its activity:
 * 'background' when the main agent has finished its turn and only background agents or tasks are at work.
 * Claude Code says "busy" then, or (in the Claude app) "idle".
 */
export function honestStatus(status, act) {
  if ((status !== 'running' && status !== 'idle') || !act?.mainIdle) return status;
  return (act.agents || 0) + (act.tasks || 0) > 0 ? 'background' : status;
}

/** "Waiting on 3 agents", "Waiting on 1 agent and 2 tasks", for logs and the web page. */
export function backgroundLabel(bg) {
  const n = (k, one) => `${k} ${one}${k === 1 ? '' : 's'}`;
  const a = bg?.agents || 0, t = bg?.tasks || 0;
  if (!a && !t) return 'Waiting on background work';
  return 'Waiting on ' + [a && n(a, 'agent'), t && n(t, 'task')].filter(Boolean).join(' and ');
}

// ---------- Codex and Forge ----------
const CODEX_STATE = { pendingInit: 'running', running: 'running', completed: 'done', errored: 'failed', interrupted: 'stopped', shutdown: 'stopped', notFound: 'stopped' };
/** "/root/aster_scan" -> "Aster scan". */
function agentName(p) {
  const last = String(p || '').split('/').filter(Boolean).pop() || 'Agent';
  const s = last.replace(/[_-]+/g, ' ').trim();
  return s.charAt(0).toUpperCase() + s.slice(1);
}

/** A Codex or Forge thread's sub-agents, from its turns, in the order they started. */
export function codexAgents(turns) {
  const map = new Map();
  const get = (tid, init) => {
    let a = map.get(tid);
    if (!a) {
      a = { id: tid, agentId: tid, description: 'Agent', type: 'agent', background: true, state: 'running', startedAt: null, endedAt: null, summary: null, toolUses: null, model: null, ...init };
      map.set(tid, a);
    }
    return a;
  };
  for (const turn of turns || []) {
    for (const it of turn?.items || []) {
      if (it.type === 'subAgentActivity' && it.agentThreadId) {
        const a = get(it.agentThreadId, { description: agentName(it.agentPath), startedAt: it.startedAtMs ?? null, model: it.model || null });
        if (it.kind === 'started' || it.kind === 'interacted') { a.state = 'running'; a.endedAt = null; }
        else if (it.kind === 'completed') { a.state = 'done'; a.endedAt = it.completedAtMs ?? it.startedAtMs ?? null; }
        else if (it.kind === 'interrupted') { a.state = 'stopped'; a.endedAt = it.completedAtMs ?? it.startedAtMs ?? null; }
      } else if (it.type === 'collabAgentToolCall') {
        if (it.tool === 'spawnAgent') for (const tid of it.receiverThreadIds || []) get(tid, { description: oneLine(it.prompt || 'Agent', 100), model: it.model || null });
        for (const [tid, st] of Object.entries(it.agentsStates || {})) {
          if (!map.has(tid) || !st) continue;
          const a = map.get(tid);
          const s = CODEX_STATE[st.status];
          if (s) a.state = s;
          if (st.message) a.summary = summaryFrom(st.message) || a.summary;
        }
      }
    }
  }
  return [...map.values()];
}
