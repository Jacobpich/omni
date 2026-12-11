// Finds the Tailscale install links chats have posted (Claude, Codex and Forge), and when, so the app hub
// can sort apps by the most recent link and tell which chat each link came from.
// Transcripts are read incrementally (only bytes added since the last pass), so this stays cheap.
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const run = promisify(execFile);
const HOME = os.homedir();
// Where each Claude account keeps its transcripts, and the prefix its chat ids carry in Omni (server.mjs sets these).
let claudeProjectDirs = [{ prefix: '', dir: path.join(HOME, '.claude/projects') }];
export function setClaudeProjectDirs(list) { if (Array.isArray(list) && list.length) claudeProjectDirs = list; }

const URL_RE = /https:\/\/[a-z0-9-]+(?:\.[a-z0-9-]+)*\.ts\.net(?::\d+)?[^\s"'`<>()\[\]\\*]*/gi;

export class LinkFinder {
  constructor({ dataDir }) {
    this.file = path.join(dataDir, 'apps', 'links.json');
    const s = readJSON(this.file, {});
    this.files = s.files || {};   // transcript path -> bytes already read
    this.hits = s.hits || {};     // "<chat id> <url>" -> newest time (ms) the chat posted it
    this.at = 0; this.busy = null;
  }

  /// Every link and the chat that posted it, newest first. Rescans at most once a minute.
  async list(wait = false) {
    if (Date.now() - this.at > 60_000) {
      this.busy ||= this.scan().catch(e => console.log('links scan failed', e.message)).finally(() => { this.busy = null; this.at = Date.now(); });
      // Only the first scan (or a pull-to-refresh) waits; otherwise the last results answer right away.
      if (wait || !this.at) await this.busy;
    }
    return Object.entries(this.hits).map(([k, at]) => { const i = k.indexOf(' '); return { chat: k.slice(0, i), url: k.slice(i + 1), at }; })
      .sort((a, b) => b.at - a.at);
  }

  async scan() {
    const before = JSON.stringify([this.files, Object.keys(this.hits).length]);
    // Claude: one transcript per chat; the file name is the chat id.
    for (const { prefix, dir: root } of claudeProjectDirs) {
      for (const dir of await ls(root)) {
        const d = path.join(root, dir);
        for (const f of await ls(d)) {
          if (!f.endsWith('.jsonl')) continue;
          const id = f.slice(0, -6);
          await this.readNew(path.join(d, f), (j) => {
            if (j.type !== 'assistant' || !Array.isArray(j.message?.content)) return;
            for (const c of j.message.content) if (c.type === 'text') this.add(prefix + (j.sessionId || id), c.text, Date.parse(j.timestamp));
          });
        }
      }
    }
    // Codex and Forge (a Codex build): rollout files named ...-<thread id>.jsonl (older compressed ones are skipped).
    for (const [prefix, home] of [['codex:', '.codex'], ['forge:', '.forge']]) {
      for (const f of await walk(path.join(HOME, home, 'sessions'), 4)) {
        const m = f.match(/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$/);
        if (!m) continue;
        await this.readNew(f, (j) => {
          const p = j.payload;
          if (j.type !== 'response_item' || p?.type !== 'message' || p.role !== 'assistant') return;
          for (const c of p.content || []) if (typeof c.text === 'string') this.add(prefix + m[1], c.text, Date.parse(j.timestamp));
        });
      }
    }
    if (JSON.stringify([this.files, Object.keys(this.hits).length]) !== before || this.dirty) {
      this.dirty = false;
      writeJSON(this.file, { files: this.files, hits: this.hits });
    }
  }

  add(chat, text, at) {
    if (!text || !text.includes('ts.net') || !Number.isFinite(at)) return;
    for (let u of text.match(URL_RE) || []) {
      u = u.replace(/[.,;:!?]+$/, '');
      const k = `${chat} ${u}`;
      if (!(this.hits[k] >= at)) { this.hits[k] = at; this.dirty = true; }
    }
  }

  /// Reads the lines added to a transcript since last time; only lines that mention ts.net are parsed.
  async readNew(file, onLine) {
    let st; try { st = await fsp.stat(file); } catch { return; }
    let from = this.files[file] || 0;
    if (st.size < from) from = 0;            // rewritten: start over
    if (st.size === from) return;
    const fh = await fsp.open(file, 'r');
    try {
      const chunk = 4 << 20;
      let pos = from, carry = '';
      while (pos < st.size) {
        const buf = Buffer.alloc(Math.min(chunk, st.size - pos));
        const { bytesRead } = await fh.read(buf, 0, buf.length, pos);
        if (!bytesRead) break;
        pos += bytesRead;
        const text = carry + buf.subarray(0, bytesRead).toString('utf8');
        const lines = text.split('\n');
        carry = lines.pop();
        for (const l of lines) {
          if (!l.includes('ts.net')) continue;
          try { onLine(JSON.parse(l)); } catch {}
        }
      }
      // Keep an unfinished last line for next time.
      this.files[file] = st.size - Buffer.byteLength(carry, 'utf8');
    } finally { await fh.close(); }
  }
}

/// Which app a posted link installs, or null when it isn't an install link (a web dashboard, an API call…).
export function appForLink(url, apps) {
  let u; try { u = new URL(url); } catch { return null; }
  const segs = u.pathname.split('/').filter(Boolean);
  // The hub's own per-app pages name the app outright.
  const hubIdx = segs.indexOf('apps');
  if (hubIdx >= 0 && segs[hubIdx + 1]) { const a = apps.find(x => x.bundleId === segs[hubIdx + 1]); if (a) return a; }
  const marked = /manifest\.plist|\.ipa$|^install$|^ota$|^index\.html$/i;
  const installish = segs.some(s => marked.test(s)) || segs.length === 1;
  // Mac downloads and web files aren't phone installs.
  if (!installish || segs.some(x => /^mac$/i.test(x)) || /\.(zip|dmg|js|css|json|png|jpe?g|svg)$/i.test(u.pathname)) return null;
  const host = u.hostname.split('.')[0];
  // This Mac's own host name (its Tailscale name) says nothing about which app a link installs.
  const ownHost = os.hostname().split('.')[0].toLowerCase();
  const tokens = [...(host.toLowerCase() === ownHost || /-mac(-|$)/i.test(host) ? [] : [host]), ...segs.filter(s => !marked.test(s) || /\.ipa$/i.test(s))]
    .map(t => squash(t.replace(/\.ipa$/i, '').replace(/[-_]?\d+$/, ''))).filter(t => t.length >= 4);
  for (const t of tokens) {
    const a = apps.find(x => squash(x.name) === t)
      || apps.find(x => x.bundleId.toLowerCase().split('.').some(w => w.length >= 5 && squash(w) === t));
    if (a) return a;
  }
  return null;
}

const squash = (s) => String(s).toLowerCase().replace(/[^a-z0-9]/g, '');
function readJSON(f, fb) { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return fb; } }
function writeJSON(f, v) { try { fs.writeFileSync(f + '.tmp', JSON.stringify(v)); fs.renameSync(f + '.tmp', f); } catch {} }
async function ls(d) { try { return await fsp.readdir(d); } catch { return []; } }
async function walk(d, depth) {
  const out = [];
  for (const e of await fsp.readdir(d, { withFileTypes: true }).catch(() => [])) {
    const p = path.join(d, e.name);
    if (e.isDirectory() && depth > 0) out.push(...await walk(p, depth - 1));
    else if (e.isFile()) out.push(p);
  }
  return out;
}
