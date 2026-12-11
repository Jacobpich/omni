// Shared helpers for the Codex and OpenCode providers.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';

export const HOME = os.homedir();
export const UPLOAD_DIR = path.join(HOME, '.claude-remote', 'uploads');

export function clip(s, n) {
  s = String(s ?? '');
  return s.length > n ? s.slice(0, n) + `\n… (${s.length - n} more chars)` : s;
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

/**
 * Keeps what each open chat last sent to the phones and emits only the change:
 * `from` is the first item that differs, `items` everything after it. Clients replace
 * their list from that index on, so tool rows can update in place (running -> done).
 */
export class Feed {
  constructor(id, emit) { this.id = id; this.emit = emit; this.keys = null; }
  update(items) {
    const keys = items.map((x) => JSON.stringify(x));
    if (!this.keys) { this.keys = keys; return; }
    let i = 0;
    while (i < keys.length && i < this.keys.length && keys[i] === this.keys[i]) i++;
    if (i === keys.length && keys.length === this.keys.length) return;
    this.keys = keys;
    this.emit('transcript', { id: this.id, from: i, items: items.slice(i), total: items.length }, this.id);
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
