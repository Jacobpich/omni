// When a chat last really happened: the newest message from you or the assistant, tool step or agent step in
// it. That's the time the chat list shows and sorts by.
//
// It isn't the transcript's modified time, nor Codex's `updatedAt`: Claude Code and Codex, and the apps around
// them, keep writing bookkeeping into a chat long after anyone said anything in it. Claude Code appends its
// cost, titles, the last prompt, bridge and ledger records when a chat is resumed, closed or synced (every chat
// the Claude app had open gets them at once when the app quits); the Codex app writes the thread's settings
// whenever it opens one. So the time comes from the transcript's own lines, read from the end.
import fs from 'node:fs';
import path from 'node:path';

const tsOf = (o) => { const t = Date.parse(o?.timestamp || ''); return Number.isFinite(t) ? t : null; };

/**
 * A Claude Code transcript line that's part of the conversation: what you typed, Claude's replies and tool
 * calls, and their results (a sub-agent's own transcript has the same lines). Not its bookkeeping (no
 * timestamp, or another type), context it adds by itself (isMeta), or a compacted summary.
 */
export function claudeEntryTime(o) {
  if (o?.type !== 'user' && o?.type !== 'assistant') return null;
  if (o.isMeta || o.isCompactSummary || o.isVisibleInTranscriptOnly) return null;
  return tsOf(o);
}

// Codex and Forge rollout lines that are the conversation: the messages, the model's reasoning and tool calls
// with their output, and a turn starting or ending. Settings, tool lists, token counts and context it sends
// along with a turn (or writes when an app opens the chat) aren't.
const CODEX_ITEMS = new Set(['message', 'reasoning', 'agent_message']);
const CODEX_EVENTS = new Set(['user_message', 'agent_message', 'task_started', 'task_complete', 'turn_aborted']);
export function codexEntryTime(o) {
  const p = o?.payload;
  if (!p) return null;
  if (o.type === 'response_item') {
    if (p.type === 'message' && p.role !== 'user' && p.role !== 'assistant') return null;   // developer instructions
    if (!CODEX_ITEMS.has(p.type) && !/_call(_output)?$/.test(p.type || '')) return null;
    return tsOf(o);
  }
  if (o.type === 'event_msg' && CODEX_EVENTS.has(p.type)) return tsOf(o);
  return null;
}
// Lines are only parsed if they could be one of those.
claudeEntryTime.hint = ['"type":"user"', '"type":"assistant"'];
codexEntryTime.hint = ['"type":"response_item"', '"type":"event_msg"'];

const MAX_SCAN = 32 << 20;   // reads no further back than this (a chat with no conversation in it goes by its other times)
const seen = new Map();      // file -> { size, mtimeMs, at }

/**
 * The time of the newest line in `file` that `entryTime` counts (ms), or null if it has none (or can't be
 * read). Reads from the end, and once a file is known only the lines added since.
 */
export function lastActivity(file, entryTime = claudeEntryTime) {
  let st;
  try { st = fs.statSync(file); } catch { return null; }
  const hit = seen.get(file);
  if (hit && hit.size === st.size && hit.mtimeMs === st.mtimeMs) return hit.at;
  // Only grown: the lines it had are the same, so just the new ones can hold anything newer.
  const floor = hit && st.size > hit.size ? hit.size : 0;
  let at = scanBack(file, st.size, floor, entryTime, entryTime.hint);
  if (floor && hit.at != null && (at == null || at < hit.at)) at = hit.at;
  seen.delete(file);
  seen.set(file, { size: st.size, mtimeMs: st.mtimeMs, at });
  if (seen.size > 5000) seen.delete(seen.keys().next().value);
  return at;
}

function scanBack(file, size, floor, entryTime, hint) {
  let fd;
  try { fd = fs.openSync(file, 'r'); } catch { return null; }
  try {
    const check = (line) => {
      if (!line.length || (hint && !hint.some((h) => line.includes(h)))) return null;
      try { return entryTime(JSON.parse(line.toString('utf8'))); } catch { return null; }   // a line still being written
    };
    let pos = size, chunk = 64 * 1024, rest = Buffer.alloc(0);
    while (pos > 0 && size - pos < MAX_SCAN) {
      const n = Math.min(chunk, pos);
      chunk *= 2;
      const buf = Buffer.allocUnsafe(n);
      fs.readSync(fd, buf, 0, n, pos - n);
      pos -= n;
      const data = rest.length ? Buffer.concat([buf, rest]) : buf;
      // Every line after the first newline in `data` is whole; the part before it waits for the next read.
      let end = data.length;
      for (let i = data.length - 1; i >= 0; i--) {
        if (data[i] !== 0x0a) continue;
        const at = check(data.subarray(i + 1, end));
        if (at != null) return at;
        if (pos + i + 1 <= floor) return null;   // reached the lines it had last time
        end = i;
      }
      rest = data.subarray(0, end);
    }
    return pos === 0 ? check(rest) : null;
  } catch { return null; } finally { try { fs.closeSync(fd); } catch {} }
}

/**
 * When a Claude Code chat last happened, from its transcript files (a chat moved to another folder can have
 * one in each) and its sub-agents' (`<chat id>/subagents/agent-*.jsonl` next to it), or null if none says.
 * A sub-agent writes only to its own file while it works, so that's the chat's activity too. Agents only
 * write while their chat runs somewhere (`live`), so for a chat that doesn't, whose agents have been quiet
 * a while, what they said last time still holds.
 */
export function claudeChatActivity(files, live = true) {
  let best = null;
  const newer = (at) => { if (at != null && (best == null || at > best)) best = at; };
  for (const f of files || []) newer(lastActivity(f, claudeEntryTime));
  for (const f of files || []) newer(agentsActivity(path.join(f.replace(/\.jsonl$/, ''), 'subagents'), best, live));
  return best;
}

const QUIET_MS = 10 * 60 * 1000;
const agentDirs = new Map(); // subagents folder -> { mtimeMs, written (newest agent file), at }
function agentsActivity(dir, after, live) {
  let st;
  try { st = fs.statSync(dir); } catch { agentDirs.delete(dir); return null; }
  const hit = agentDirs.get(dir);
  if (hit && !live && hit.mtimeMs === st.mtimeMs && Date.now() - hit.written > QUIET_MS) return hit.at;
  let at = null, written = 0;
  let names = [];
  try { names = fs.readdirSync(dir); } catch {}
  for (const n of names) {
    if (!n.startsWith('agent-') || !n.endsWith('.jsonl')) continue;
    const p = path.join(dir, n);
    let m;
    try { m = fs.statSync(p).mtimeMs; } catch { continue; }
    written = Math.max(written, m);
    // A line is written at or after its own time, so a file last written before that has nothing newer.
    if (m <= Math.max(after ?? 0, at ?? 0)) continue;
    const x = lastActivity(p, claudeEntryTime);
    if (x != null && (at == null || x > at)) at = x;
  }
  agentDirs.set(dir, { mtimeMs: st.mtimeMs, written, at });
  if (agentDirs.size > 2000) agentDirs.delete(agentDirs.keys().next().value);
  return at;
}

/** Every Claude Code transcript under a projects folder: chat id -> [file, …]. */
export function claudeTranscripts(projectsDir) {
  const out = new Map();
  let dirs = [];
  try { dirs = fs.readdirSync(projectsDir, { withFileTypes: true }); } catch { return out; }
  for (const d of dirs) {
    if (!d.isDirectory()) continue;
    let names = [];
    try { names = fs.readdirSync(path.join(projectsDir, d.name)); } catch { continue; }
    for (const n of names) {
      if (!n.endsWith('.jsonl')) continue;
      const id = n.slice(0, -6);
      if (!out.has(id)) out.set(id, []);
      out.get(id).push(path.join(projectsDir, d.name, n));
    }
  }
  return out;
}

/**
 * Sets `familyActivity` on every chat: the newest `lastActivity` of the chat and every chat it started (its
 * sub-chats, at any depth). The list shows and sorts a chat by it, so a sub-chat's work brings up the chat
 * that started it, and that chat's time says so. `together(parent, sub)` says whether a sub-chat counts
 * (it's listed with its parent).
 */
export function addFamilyActivity(list, together = () => true) {
  const byId = new Map(list.map((s) => [s.id, s]));
  const kids = new Map();
  for (const s of list) {
    const p = s.parentId && s.parentId !== s.id ? byId.get(s.parentId) : null;
    if (!p || !together(p, s)) continue;
    if (!kids.has(p.id)) kids.set(p.id, []);
    kids.get(p.id).push(s);
  }
  const done = new Map(), going = new Set();
  const visit = (s) => {
    if (done.has(s.id)) return done.get(s.id);
    if (going.has(s.id)) return s.lastActivity || 0;   // chats that started each other (never expected)
    going.add(s.id);
    let at = s.lastActivity || 0;
    for (const k of kids.get(s.id) || []) at = Math.max(at, visit(k));
    going.delete(s.id);
    done.set(s.id, at);
    return at;
  };
  for (const s of list) s.familyActivity = visit(s);
  return list;
}
