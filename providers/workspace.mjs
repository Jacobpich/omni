// The side panel's tabs beside a chat: Files and Changes in its folder, the web pages this Mac serves (Browser),
// and the iOS Simulator (simulator.mjs). Terminal has its own file.
//
// They're behind the same switch as Terminal ("Allow Terminal, Files and Browser from paired devices"): a shell can already read every
// file, reach every local port and drive a simulator, so these give a paired device nothing Terminal doesn't.
//
// Routes (behind the server's key check):
//   GET /api/panel                         what this Mac offers: {allowed, sameMac, simulator}
//   GET /api/files?path=                   a folder: {path, parent, entries: [{name, dir, size, changed}]}
//   GET /api/files/find?dir=&q=            files under a folder whose path has all of q's words
//   GET /api/files/read?path=              a text file (the first 1 MB), or {kind: "image" | "pdf" | "binary"}
//   GET /api/files/raw?path=               a picture or PDF as it is
//   GET /api/changes?cwd=                  git: what isn't committed, and the latest commits
//   GET /api/changes/diff?root=&path=|&commit=   one file's changes, or a commit's
//   GET /api/local                         web servers running on this Mac: [{port, title, command, folder}]
//   upgrade /api/local/<port>              a plain connection to that port on this Mac, so `localhost:3000` opens on
//                                          the phone or laptop too ("Upgrade: omni-tcp")
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { refuseUpgrade } from './common.mjs';
import { sameOrigin } from './terminal.mjs';

const OFF_TEXT = 'This is turned off on the Mac. Turn on "Allow Terminal, Files and Browser from paired devices" in Omni Connect › Settings › Phone.';
const TEXT_MAX = 1 << 20;
const DIFF_MAX = 400_000;
const IMAGES = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', heic: 'image/heic', bmp: 'image/bmp', tiff: 'image/tiff', ico: 'image/x-icon' };
// macOS's own bookkeeping, which Finder hides too.
const JUNK = new Set(['.DS_Store', '.fseventsd', '.Spotlight-V100', '.TemporaryItems', '.Trashes', '.DocumentRevisions-V100', '.localized']);
const SKIP_DIRS = new Set(['node_modules', '.git', '.build', 'DerivedData', 'Pods', '.venv', 'venv', '__pycache__', '.next', 'dist', 'build', 'Library', '.Trash', '.Spotlight-V100', '.fseventsd']);

function run(bin, args, { timeout = 10_000, max = 16 << 20, cwd, env } = {}) {
  return new Promise((resolve) => {
    execFile(bin, args, { timeout, maxBuffer: max, cwd, env: { ...process.env, ...env }, encoding: 'buffer' }, (err, stdout) => resolve({ ok: !err, code: err?.code, out: stdout?.toString('utf8') ?? '' }));
  });
}
/// Reads only: takes no lock a running chat could trip over, and runs no program the folder's own git settings name.
const git = (root, args, opt) => run('/usr/bin/git', ['-C', root, '-c', 'core.fsmonitor=false', '-c', 'core.quotepath=false', ...args], { env: { GIT_OPTIONAL_LOCKS: '0', GIT_TERMINAL_PROMPT: '0' }, ...opt });

const bad = (status, message) => Object.assign(new Error(message), { status });

export class Workspace {
  /// `ports()`: Omni's own ports, which a paired device can't reach through here (some of its routes trust this Mac).
  constructor({ allowed = () => true, ports = () => [], home = os.homedir(), simulators = null } = {}) {
    this.allowed = allowed;
    this.ownPorts = ports;
    this.home = home;
    this.simulators = simulators;
    this.web = { at: 0, list: [], busy: null };
  }

  /// The caller has already checked the key. Returns false for other paths.
  async handle(req, res, url, { send }) {
    const p = url.pathname, q = url.searchParams;
    if (!/^\/api\/(panel$|files($|\/)|changes($|\/)|local$)/.test(p)) return false;
    if (!sameOrigin(req)) return send(res, 403, { error: 'Not from this page.' }), true;
    if (req.method !== 'GET') return send(res, 405, { error: 'Not that way.' }), true;
    if (p === '/api/panel') {
      const on = this.allowed();
      return send(res, 200, { allowed: on, sameMac: isThisMac(req.socket.remoteAddress), simulator: on && !!(await this.simulators?.ready()), home: this.home }), true;
    }
    if (!this.allowed()) return send(res, 403, { error: OFF_TEXT }), true;
    try {
      if (p === '/api/files/raw') { await this.raw(res, this.path(q.get('path'))); return true; }
      const r = p === '/api/files' ? await this.folder(this.path(q.get('path')))
        : p === '/api/files/find' ? await this.find(this.path(q.get('dir')), q.get('q') || '')
        : p === '/api/files/read' ? await this.file(this.path(q.get('path')))
        : p === '/api/changes' ? await this.changes(this.path(q.get('cwd')))
        : p === '/api/changes/diff' ? await this.diff(this.path(q.get('root')), { file: q.get('path'), commit: q.get('commit') })
        : p === '/api/local' ? { ports: await this.webServers() } : null;
      if (!r) return send(res, 404, { error: 'not found' }), true;
      return send(res, 200, r), true;
    } catch (e) {
      const why = e.code === 'ENOENT' ? "It isn't there any more." : e.code === 'EACCES' || e.code === 'EPERM' ? "macOS doesn't let Omni open this." : e.message;
      return send(res, e.status || (e.code ? 404 : 500), { error: why }), true;
    }
  }

  path(p) {
    let d = String(p || '').trim() || this.home;
    if (d === '~' || d.startsWith('~/')) d = path.join(this.home, d.slice(1));
    if (!path.isAbsolute(d) || d.includes('\0')) throw bad(400, 'Say which file or folder.');
    return path.normalize(d).replace(/(.)\/$/, '$1');
  }

  // ---------- Files ----------

  async folder(dir) {
    const ents = await fsp.readdir(dir, { withFileTypes: true });
    const entries = (await Promise.all(ents.filter((e) => !JUNK.has(e.name) && !e.name.startsWith('._')).slice(0, 3000).map(async (e) => {
      const st = await fsp.stat(path.join(dir, e.name)).catch(() => null);   // follows links, as a click on one does
      return st && { name: e.name, dir: st.isDirectory(), size: st.isDirectory() ? null : st.size, changed: st.mtimeMs };
    }))).filter(Boolean);
    entries.sort((a, b) => (b.dir - a.dir) || a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: 'base' }));
    return { path: dir, parent: dir === '/' ? null : path.dirname(dir), entries };
  }

  async find(dir, q) {
    const words = q.toLowerCase().split(/\s+/).filter(Boolean);
    if (!words.length) return { files: [] };
    const hit = (f) => { const l = f.toLowerCase(); return words.every((w) => l.includes(w)); };
    let files = [];
    const g = await git(dir, ['ls-files', '-co', '--exclude-standard', '-z'], { timeout: 6000 });
    if (g.ok && g.out) files = [...new Set(g.out.split('\0'))].filter((f) => f && hit(f));
    else {
      // Not a git folder: look through it, nearest first, for at most two seconds.
      const queue = [''], end = Date.now() + 2000;
      while (queue.length && files.length < 400 && Date.now() < end) {
        const rel = queue.shift();
        const ents = await fsp.readdir(path.join(dir, rel), { withFileTypes: true }).catch(() => []);
        for (const e of ents) {
          const f = rel ? `${rel}/${e.name}` : e.name;
          if (e.isDirectory()) { if (!SKIP_DIRS.has(e.name) && !e.name.startsWith('.')) queue.push(f); }
          else if (hit(f)) files.push(f);
        }
      }
    }
    // A name that matches beats a folder that does, and a short path beats a long one.
    const score = (f) => (words.every((w) => path.basename(f).toLowerCase().includes(w)) ? 0 : 1000) + f.length;
    return { files: files.sort((a, b) => score(a) - score(b)).slice(0, 200) };
  }

  async file(f) {
    const st = await fsp.stat(f);
    if (st.isDirectory()) throw bad(400, "That's a folder.");
    const base = { path: f, name: path.basename(f), size: st.size, changed: st.mtimeMs };
    const ext = path.extname(f).slice(1).toLowerCase();
    if (IMAGES[ext]) return { ...base, kind: 'image' };
    if (ext === 'pdf') return { ...base, kind: 'pdf' };
    if (!st.isFile()) return { ...base, kind: 'binary' };
    const h = await fsp.open(f);
    try {
      const buf = Buffer.alloc(Math.min(st.size, TEXT_MAX));
      const { bytesRead } = await h.read(buf, 0, buf.length, 0);
      const part = buf.subarray(0, bytesRead);
      if (part.subarray(0, 8000).includes(0)) return { ...base, kind: 'binary' };
      return { ...base, kind: 'text', text: part.toString('utf8'), cut: st.size > TEXT_MAX };
    } finally { await h.close(); }
  }

  async raw(res, f) {
    const st = await fsp.stat(f);
    const type = IMAGES[path.extname(f).slice(1).toLowerCase()] || (/\.pdf$/i.test(f) ? 'application/pdf' : null);
    if (!type || !st.isFile()) throw bad(415, 'Only pictures and PDFs.');
    if (st.size > 60 << 20) throw bad(413, 'Too big to show here.');
    res.writeHead(200, { 'content-type': type, 'content-length': st.size, 'cache-control': 'private, no-cache', 'x-content-type-options': 'nosniff', 'content-security-policy': 'sandbox' });
    await new Promise((done) => fs.createReadStream(f).on('error', () => { res.destroy(); done(); }).on('end', done).pipe(res));
  }

  // ---------- Changes ----------

  async root(dir) {
    const r = await git(dir, ['rev-parse', '--show-toplevel'], { timeout: 4000 });
    return r.ok ? r.out.trim() : null;
  }

  /// The chat's repository; or, for a folder that only holds projects, each one directly inside it with changes.
  async changes(cwd) {
    if (!(await fsp.stat(cwd)).isDirectory()) throw bad(400, "That isn't a folder.");
    const here = await this.root(cwd);
    if (here) return { repos: [await this.repo(here)] };
    const kids = (await fsp.readdir(cwd, { withFileTypes: true }).catch(() => []))
      .filter((e) => e.isDirectory() && fs.existsSync(path.join(cwd, e.name, '.git'))).slice(0, 60).map((e) => path.join(cwd, e.name));
    const all = (await Promise.all(kids.map((k) => this.repo(k).catch(() => null)))).filter(Boolean);
    const at = (r) => r.files.reduce((m, f) => Math.max(m, f.changed || 0), 0) || r.commits[0]?.at || 0;
    all.sort((a, b) => (!!b.files.length - !!a.files.length) || at(b) - at(a));
    return { repos: all.slice(0, 12) };
  }

  async repo(root) {
    const [st, num, head, branch, log] = await Promise.all([
      git(root, ['status', '--porcelain=v1', '-z', '--untracked-files=all', '--ignore-submodules=dirty']),
      git(root, ['diff', '--numstat', '-z', '--no-ext-diff', '--no-textconv', '--no-renames', 'HEAD']),
      git(root, ['rev-parse', '--verify', '-q', 'HEAD']),
      git(root, ['branch', '--show-current']),
      git(root, ['log', '-12', '--no-merges', '--shortstat', '--format=%x1e%h%x1f%ct%x1f%an%x1f%s']),
    ]);
    const counts = new Map();
    for (const l of num.out.split('\0')) { const m = l.match(/^(\d+|-)\t(\d+|-)\t([\s\S]+)$/); if (m) counts.set(m[3], [Number(m[1]) || 0, Number(m[2]) || 0]); }
    const files = [], parts = st.out.split('\0');
    for (let i = 0; i < parts.length && files.length < 800; i++) {
      const m = parts[i].match(/^(..) ([\s\S]+)$/);
      if (!m) continue;
      const [, xy, name] = m;
      let from = null;
      if (/[RC]/.test(xy)) from = parts[++i];
      const status = xy === '??' ? 'new' : /[U]|AA|DD/.test(xy) ? 'conflict' : xy.includes('D') ? 'deleted' : xy.includes('R') ? 'renamed' : xy.includes('A') ? 'new' : 'changed';
      files.push({ path: name, from, status, untracked: xy === '??' });
    }
    await Promise.all(files.map(async (f) => {
      const s = await fsp.stat(path.join(root, f.path)).catch(() => null);
      f.changed = s?.mtimeMs ?? null;
      const c = counts.get(f.path);
      if (c) [f.added, f.removed] = c;
      else if (s?.isFile() && s.size < 2 << 20) {
        const b = await fsp.readFile(path.join(root, f.path)).catch(() => Buffer.alloc(0));
        f.added = b.subarray(0, 8000).includes(0) ? 0 : b.length ? b.toString('latin1').split('\n').length - (b.at(-1) === 10 ? 1 : 0) : 0; f.removed = 0;
      } else { f.added = 0; f.removed = 0; }
    }));
    const commits = log.out.split('\x1e').slice(1).map((c) => {
      const [line, ...rest] = c.split('\n'); const [id, at, by, title] = line.split('\x1f'); const s = rest.join(' ');
      return { id, at: Number(at) * 1000, by, title, added: Number(s.match(/(\d+) insertion/)?.[1] || 0), removed: Number(s.match(/(\d+) deletion/)?.[1] || 0), files: Number(s.match(/(\d+) files? changed/)?.[1] || 0) };
    });
    return { root, name: path.basename(root), branch: branch.out.trim() || (head.ok ? `at ${head.out.slice(0, 7)}` : 'no commits yet'), files,
      added: files.reduce((n, f) => n + f.added, 0), removed: files.reduce((n, f) => n + f.removed, 0), commits };
  }

  /// Git's own text, for the app to color: one file's uncommitted changes, or everything in a commit.
  async diff(root, { file, commit }) {
    if ((await this.root(root)) !== await fsp.realpath(root) && (await this.root(root)) !== root) throw bad(400, "That isn't a git folder.");
    const flags = ['--no-ext-diff', '--no-textconv', '--no-color', '-U3'];
    if (commit) {
      if (!/^[0-9a-f]{4,40}$/.test(commit)) throw bad(400, 'Say which commit.');
      const r = await git(root, ['show', '--format=', ...flags, commit]);
      return { diff: r.out.slice(0, DIFF_MAX), cut: r.out.length > DIFF_MAX };
    }
    if (!file || path.isAbsolute(file) || path.normalize(file).startsWith('..')) throw bad(400, 'Say which file.');
    const tracked = await git(root, ['ls-files', '--error-unmatch', '--', `:(literal)${file}`]);
    const head = await git(root, ['rev-parse', '--verify', '-q', 'HEAD']);
    const inHead = head.ok && (await git(root, ['cat-file', '-e', `HEAD:${file}`])).ok;
    let r = tracked.ok || inHead ? await git(root, ['diff', ...flags, head.ok ? 'HEAD' : '--cached', '--', `:(literal)${file}`])
      // A new file: all of it is added. (--no-index says "they differ" with exit code 1.)
      : await git(root, ['diff', '--no-index', ...flags, '--', '/dev/null', file]);
    return { diff: r.out.slice(0, DIFF_MAX), cut: r.out.length > DIFF_MAX };
  }

  // ---------- Browser ----------

  /// Everything on this Mac answering web requests (looked for at most every 4 seconds).
  async webServers() {
    if (Date.now() - this.web.at < 4000) return this.web.list;
    this.web.busy ||= this.lookForServers().then((list) => { this.web.list = list; this.web.at = Date.now(); return list; }).finally(() => { this.web.busy = null; });
    return this.web.busy;
  }

  async lookForServers() {
    const { out } = await run('/usr/sbin/lsof', ['-nP', '-iTCP', '-sTCP:LISTEN', '-Fpcn', '-a', '-u', String(process.getuid())], { timeout: 5000 });
    const found = new Map(), own = new Set(this.ownPorts());
    let pid = 0, command = '';
    for (const l of out.split('\n')) {
      if (l[0] === 'p') pid = Number(l.slice(1));
      else if (l[0] === 'c') command = l.slice(1);
      else if (l[0] === 'n') {
        const port = Number(l.match(/:(\d+)$/)?.[1]);
        if (port >= 1024 && !own.has(port) && !found.has(port) && !/^(ControlCe|rapportd|sharingd|identitys)/.test(command)) found.set(port, { port, command, pid });
      }
    }
    const list = await Promise.all([...found.values()].slice(0, 60).map(async (s) => {
      const page = await look(s.port);
      if (!page) return null;
      const cwd = (await run('/usr/sbin/lsof', ['-a', '-p', String(s.pid), '-d', 'cwd', '-Fn'], { timeout: 3000 })).out.split('\n').find((l) => l[0] === 'n')?.slice(1);
      return { port: s.port, command: s.command, title: page.title, html: page.html, folder: cwd && cwd !== '/' ? cwd : null };
    }));
    // Pages first: something that answers in JSON is there for a page to use, not to look at.
    return list.filter(Boolean).sort((a, b) => (b.html - a.html) || a.port - b.port);
  }

  /// upgrade /api/local/<port>: joins the two connections and gets out of the way.
  upgrade(req, socket, head, url) {
    const port = Number(url.pathname.match(/^\/api\/local\/(\d{1,5})$/)?.[1]);
    if (!port || port > 65535) return refuseUpgrade(socket, 404, 'not found');
    if (!sameOrigin(req) || req.headers.origin) return refuseUpgrade(socket, 403, 'Not from a page.');
    if (!this.allowed()) return refuseUpgrade(socket, 403, OFF_TEXT);
    if (String(req.headers.upgrade || '').toLowerCase() !== 'omni-tcp') return refuseUpgrade(socket, 400, 'bad request');
    if (port < 1024 || this.ownPorts().includes(port)) return refuseUpgrade(socket, 403, "That port isn't open to Omni.");
    const to = net.connect({ host: 'localhost', port, autoSelectFamily: true });
    let joined = false;
    to.once('connect', () => {
      joined = true;
      socket.setNoDelay(true); to.setNoDelay(true); socket.setTimeout(0);
      socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: omni-tcp\r\nConnection: Upgrade\r\n\r\n');
      if (head?.length) to.write(head);
      socket.pipe(to); to.pipe(socket);
    });
    to.on('error', () => { if (joined) socket.destroy(); else refuseUpgrade(socket, 502, `Nothing on this Mac answers at port ${port}.`); });
    to.on('close', () => socket.destroy());
    socket.on('close', () => to.destroy());
  }
}

/// What a port answers to a plain web request: null when it isn't a web server.
function look(port) {
  return new Promise((resolve) => {
    const req = http.get({ host: 'localhost', port, path: '/', timeout: 900, autoSelectFamily: true, headers: { accept: 'text/html,*/*', 'user-agent': 'Omni' } }, (res) => {
      const html = /html/i.test(res.headers['content-type'] || '');
      let text = '';
      const done = () => { resolve({ html, title: text.match(/<title[^>]*>([^<]{1,120})/i)?.[1]?.replace(/&amp;/g, '&').trim() || null }); req.destroy(); };
      if (!html) return done();
      res.on('data', (d) => { text += d; if (text.length > 64_000 || /<\/title>/i.test(text)) done(); });
      res.on('end', done); res.on('error', done);
    });
    req.on('timeout', () => { resolve(null); req.destroy(); });
    req.on('error', () => resolve(null));
  });
}

function isThisMac(addr) {
  const a = String(addr || '').replace(/^::ffff:/, '');
  return a === '::1' || a.startsWith('127.') || Object.values(os.networkInterfaces()).some((l) => l?.some((i) => i.address === a));
}
