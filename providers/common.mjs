// Shared helpers for the server and the Codex and Forge providers.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';

export const HOME = os.homedir();
export const UPLOAD_DIR = path.join(HOME, '.claude-remote', 'uploads');

export function clip(s, n) {
  s = String(s ?? '');
  if (s.length <= n) return s;
  // V8 slices can pin a whole tool log for the lifetime of its cached preview.
  // Copy the prefix as UTF-16 to preserve the exact code units, even at a split surrogate.
  const prefix = Buffer.from(s.slice(0, n), 'utf16le').toString('utf16le');
  return prefix + `\n… (${s.length - n} more chars)`;
}

export function oneLine(s, n = 140) {
  return String(s ?? '').replace(/\s+/g, ' ').trim().slice(0, n);
}

/** Short, readable description of a tool call from its input (works for any agent's tool names). */
export function genericToolSummary(name, input) {
  const i = input && typeof input === 'object' ? input : {};
  if (typeof input === 'string') return input;
  const pick = (...keys) => keys.map((k) => i[k]).find((v) => typeof v === 'string' && v);
  const cmd = pick('command', 'cmd');
  if (cmd) return (i.description ? `${i.description}\n` : '') + `$ ${cmd}`;
  const file = pick('filePath', 'file_path', 'path', 'file');
  if (file && (i.content != null || i.oldString != null || i.old_string != null)) {
    if (i.oldString != null || i.old_string != null) {
      const o = String(i.oldString ?? i.old_string ?? ''), nw = String(i.newString ?? i.new_string ?? '');
      return `${file}\n\n- ${o.split('\n').join('\n- ')}\n+ ${nw.split('\n').join('\n+ ')}`;
    }
    return `${file}\n\n${i.content}`;
  }
  if (file) return file + (i.pattern ? `  (${i.pattern})` : '');
  const other = pick('pattern', 'url', 'query', 'description', 'prompt', 'title');
  if (other) return other + (i.path ? `  in ${i.path}` : '');
  const s = JSON.stringify(i);
  return s === '{}' ? '' : s;
}

// API pages and live events use the same absolute item offsets. "before" is
// exclusive so appending a reply never shifts the previous page.
export function transcriptPage(items, limit, before) {
  const total = items.length;
  const end = before != null && Number.isSafeInteger(+before) && +before >= 0 ? Math.min(+before, total) : total;
  const offset = Number.isSafeInteger(limit) && limit > 0 ? Math.max(0, end - limit) : 0;
  return { items: offset || end !== total ? items.slice(offset, end) : items, total, offset };
}

/**
 * Keeps what each open chat last sent to the phones and emits only the change:
 * `from` is the first item that differs, `items` everything after it. Clients replace
 * their list from that index on, so tool rows can update in place (running -> done).
 */
export class Feed {
  constructor(id, emit) { this.id = id; this.emit = emit; this.previous = null; }

  update(items) {
    const previous = this.previous;
    this.previous = items;
    if (!previous || previous === items) return;
    // Histories share immutable items across refreshes. Only compare the
    // serialized content for rows that were rebuilt from fresh turn data.
    let from = 0;
    while (from < previous.length && from < items.length) {
      const a = previous[from], b = items[from];
      if (a !== b && JSON.stringify(a) !== JSON.stringify(b)) break;
      from++;
    }
    if (from === previous.length && from === items.length) return;
    this.emit('transcript', { id: this.id, from, items: items.slice(from), total: items.length }, this.id);
  }
}

/** Saves a phone photo where a local agent can read it; returns the file path. */
export function saveUpload(img) {
  fs.mkdirSync(UPLOAD_DIR, { recursive: true });
  const ext = /png/.test(img.type || '') ? 'png' : 'jpg';
  const file = path.join(UPLOAD_DIR, `${Date.now()}-${crypto.randomBytes(4).toString('hex')}.${ext}`);
  fs.writeFileSync(file, Buffer.from(img.data, 'base64'), { mode: 0o600 });
  return file;
}

/** Removes uploads older than a week. */
export function pruneUploads() {
  try {
    const cutoff = Date.now() - 7 * 86400e3;
    for (const f of fs.readdirSync(UPLOAD_DIR)) {
      const p = path.join(UPLOAD_DIR, f);
      if (fs.statSync(p).mtimeMs < cutoff) fs.unlinkSync(p);
    }
  } catch {}
}

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export function withTimeout(promise, ms, fallback) {
  return Promise.race([promise, new Promise((r) => setTimeout(() => r(fallback), ms))]);
}

/** An error the HTTP layer sends as-is (status + JSON body). */
export class HttpError extends Error {
  constructor(status, body) { super(body?.message || body?.error || `HTTP ${status}`); this.status = status; this.body = body; }
}

/// Turns a WebSocket upgrade down. The reason also goes in `x-omni-error`: the phone can't read the body of a
/// refused WebSocket, but it can read the headers, so it can show what really went wrong.
export function refuseUpgrade(socket, status, error) {
  const body = JSON.stringify({ error });
  const text = { 400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found', 429: 'Too Many Requests', 502: 'Bad Gateway', 503: 'Service Unavailable' }[status] || 'Error';
  const header = String(error).replace(/›/g, '>').replace(/[‘’]/g, "'").replace(/[“”]/g, '"').replace(/[^\x20-\x7e]/g, '?');
  try {
    socket.end(`HTTP/1.1 ${status} ${text}\r\ncontent-type: application/json\r\nx-omni-error: ${header}\r\ncontent-length: ${Buffer.byteLength(body)}\r\nconnection: close\r\n\r\n${body}`);
  } catch {}
}

/** The first bytes of a file as text ('' if it can't be read). */
export function readHead(file, bytes = 4096) {
  let fd;
  try {
    fd = fs.openSync(file, 'r');
    const buf = Buffer.alloc(bytes);
    return buf.toString('utf8', 0, fs.readSync(fd, buf, 0, bytes, 0));
  } catch { return ''; } finally { if (fd != null) try { fs.closeSync(fd); } catch {} }
}

// ---------- projects ----------
// A chat's project is the git repo its folder is in, shown by the repo's folder name. A worktree counts as
// its main repo, so a chat in <repo>/.claude/worktrees/x lands with the rest of <repo>. A folder outside any
// repo is its own project. Chats in the home folder, a temp folder or a scratch folder have none.
const projectCache = new Map(); // cwd -> { at, p }
export function projectOf(cwd) {
  if (!cwd || typeof cwd !== 'string') return null;
  const hit = projectCache.get(cwd);
  if (hit && Date.now() - hit.at < 5 * 60_000) return hit.p;
  const p = findProject(path.resolve(cwd));
  projectCache.set(cwd, { at: Date.now(), p });
  return p;
}
// A folder reached through a link is the same project as the folder itself.
const namedProject = (p) => { try { p = fs.realpathSync(p); } catch {} return { path: p, name: path.basename(p) || p }; };
const TEMP_RE = /^\/(private\/)?(tmp|var\/folders)(\/|$)/;
/**
 * A folder made for one chat rather than a project: temp folders, the Claude app's scratch spaces, and the
 * Codex app's dated folders for chats with no project (~/Documents/Codex/<date>/<name>).
 */
export function isScratchFolder(dir) {
  return TEMP_RE.test(dir) || dir.includes('/scratch-workspaces/') || /\/Documents\/Codex\/\d{4}-\d{2}-\d{2}(\/|-|$)/.test(dir);
}
function findProject(dir) {
  if (dir === HOME || dir === '/' || TEMP_RE.test(dir)) return null;
  // Walk up to the nearest .git (never the home folder itself, which may hold dotfiles).
  for (let d = dir; d !== HOME && d !== path.dirname(d); d = path.dirname(d)) {
    const git = path.join(d, '.git');
    let st;
    try { st = fs.statSync(git); } catch { continue; }
    if (st.isDirectory()) return namedProject(d);
    // A worktree's .git is a file: "gitdir: <main repo>/.git/worktrees/<name>".
    const m = readHead(git, 1024).match(/^gitdir:\s*(.+)$/m);
    const main = m && path.resolve(d, m[1].trim()).match(/^(.+)\/\.git\/worktrees\/[^/]+\/?$/);
    return namedProject(main ? main[1] : d);
  }
  // No repo found (or a worktree that's since been removed).
  if (isScratchFolder(dir)) return null;
  const wt = dir.match(/^(.+?)\/\.claude\/worktrees\/[^/]+/);
  return namedProject(wt ? wt[1] : dir);
}

/**
 * Gives each project folder one name across apps in `repo` (an app's own label, like a Codex sidebar project,
 * wins over the folder name), and adds the parent folder when two projects would share a name.
 */
export function nameProjects(list) {
  const names = new Map(); // project path -> name
  for (const s of list) {
    if (!s.projectPath || !s.repo) continue;
    if (!names.has(s.projectPath) || s.repo !== path.basename(s.projectPath)) names.set(s.projectPath, s.repo);
  }
  const paths = new Map(); // name -> how many project paths use it
  for (const n of names.values()) paths.set(n, (paths.get(n) || 0) + 1);
  for (const s of list) {
    if (!s.projectPath || !names.has(s.projectPath)) continue;
    const n = names.get(s.projectPath);
    s.repo = paths.get(n) > 1 ? `${n} (${path.basename(path.dirname(s.projectPath))})` : n;
  }
}
