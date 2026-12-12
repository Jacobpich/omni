// Terminal: a shell on this Mac for paired devices. The person's own login shell runs as them in a real
// pseudo-terminal, so vim, top, claude, git's prompts, colours and resizing all work.
//
// No npm package: macOS's own `script` makes the pseudo-terminal. `script` won't take a socket as its input
// (it asks it for terminal settings and gives up), so zsh hands it a plain pipe fed by `cat`, then becomes
// `script` itself; `script` runs a tiny sh that reports the terminal's name and the shell's pid on fd 3 before
// it becomes the login shell. A new size goes to the terminal with `stty -f`, which tells the program in front
// (SIGWINCH) like any terminal window does.
//
// A shell outlives the connection: with nobody attached it keeps running (and its output keeps going into
// its scrollback) for 30 minutes, so opening it again picks up where it was. Closing it hangs up every
// process group on it. What's typed or printed in a terminal is never logged.
//
// Routes (behind the server's key check):
//   GET  /api/terminals                    the open terminals: folder, the command in front, size
//   POST /api/terminals {cwd, cols, rows}  opens one (no cwd: the last folder used, else home)
//   POST /api/terminals/<id>/close         closes one
//   WebSocket /api/terminals/<id>/socket?cols=&rows=
//     Mac → device: binary = output (first the scrollback), text = JSON {type: hello | status | exit | closed}
//     device → Mac: binary = keys, text = JSON {type: "resize", cols, rows} or {type: "input", data}
import { spawn, execFile } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { acceptWebSocket } from './websocket.mjs';
import { refuseUpgrade } from './common.mjs';

const IDLE_MS = 30 * 60_000;
const SCROLLBACK = 512 * 1024;
const MAX_TERMINALS = 12;
// A device that falls this far behind makes the program wait (like a slow terminal would);
// one that stays behind this long is dropped, and catches up from the scrollback when it comes back.
const BEHIND = 1024 * 1024;
const BEHIND_MS = 20_000;
const STATUS_MS = 3000;
const MODES = [1, 25, 47, 1047, 1049, 1000, 1002, 1003, 1006, 2004];

function run(bin, args, timeout = 4000) {
  return new Promise((resolve) => {
    execFile(bin, args, { timeout, maxBuffer: 1 << 20 }, (err, stdout) => resolve(err && !stdout ? '' : String(stdout)));
  });
}

/// The person's login shell, as the Mac's user record has it. (OMNI_TERMINAL_SHELL picks one for tests.)
export function loginShell() {
  for (const s of [process.env.OMNI_TERMINAL_SHELL, safe(() => os.userInfo().shell), process.env.SHELL, '/bin/zsh']) {
    try { if (s && path.isAbsolute(s) && (fs.statSync(s).mode & 0o111)) return s; } catch {}
  }
  return '/bin/zsh';
}
function safe(f) { try { return f(); } catch { return null; } }

/// What a new Terminal window on this Mac starts with; the login shell sets up the rest (PATH and so on).
/// Nothing of the server's own environment (its port, data folder, Node or Claude settings) leaks in.
function shellEnv(shell) {
  const keep = ['HOME', 'USER', 'LOGNAME', 'TMPDIR', 'SSH_AUTH_SOCK', '__CF_USER_TEXT_ENCODING', 'LANG', 'LC_ALL', 'LC_CTYPE'];
  const env = {};
  for (const k of keep) if (process.env[k]) env[k] = process.env[k];
  const me = safe(() => os.userInfo());
  env.HOME ||= os.homedir();
  env.USER ||= me?.username || '';
  env.LOGNAME ||= env.USER;
  env.SHELL = shell;
  env.PATH = '/usr/bin:/bin:/usr/sbin:/sbin';
  env.TERM = 'xterm-256color';
  env.COLORTERM = 'truecolor';
  if (!env.LANG && !env.LC_ALL && !env.LC_CTYPE) env.LANG = 'en_US.UTF-8';
  return env;
}

class Terminal {
  constructor(id, cwd) {
    this.id = id;
    this.cwd = cwd;            // where it started
    this.folder = cwd;         // where the program in front is now
    this.command = null;
    this.createdAt = Date.now();
    this.lastUsed = Date.now();
    this.cols = 80; this.rows = 24;
    this.clients = new Set();
    this.chunks = []; this.size = 0;
    this.trimmed = false;
    this.modes = new Map();     // DEC private modes as they stood where the scrollback now starts
    this.modeTail = '';
    this.nowModes = new Map();  // and as they stand now
    this.nowTail = '';
    this.exited = null;
    this.idle = null;
    this.paused = false;
  }

  info() {
    return { id: this.id, cwd: this.folder, startedIn: this.cwd, command: this.command, cols: this.cols, rows: this.rows,
      createdAt: this.createdAt, lastUsed: this.lastUsed, attached: this.clients.size };
  }
}

/// Tracks `ESC [ ? n h` / `ESC [ ? n l` in output, so a replay that starts part-way can set them up first.
function scanModes(map, tail, buf) {
  const s = tail + buf.toString('latin1');
  for (const m of s.matchAll(/\x1b\[\?([\d;]+)([hl])/g)) {
    for (const n of m[1].split(';').map(Number)) if (MODES.includes(n)) map.set(n, m[2] === 'h');
  }
  return s.slice(-24);
}

export class Terminals {
  /// `allowed()`: the "Allow Terminal, Files and Browser from paired devices" switch. `idleMs`: how long a shell nobody's
  /// attached to keeps running.
  constructor({ allowed = () => true, idleMs = IDLE_MS, home = os.homedir(), log = console.log } = {}) {
    this.allowed = allowed;
    this.idleMs = idleMs;
    this.home = home;
    this.log = log;
    this.map = new Map();
    this.lastFolder = null;
    this.ticker = null;
  }

  get count() { return this.map.size; }

  // ---------- HTTP ----------

  /// Handles /api/terminals routes (the caller has already checked the key). Returns false for other paths.
  async handle(req, res, url, { send, body }) {
    const p = url.pathname;
    if (p !== '/api/terminals' && !p.startsWith('/api/terminals/')) return false;
    if (!sameOrigin(req)) return send(res, 403, { error: 'Not from this page.' }), true;
    if (p === '/api/terminals' && req.method === 'GET') {
      const on = this.allowed();
      const list = on ? await this.list() : [];
      return send(res, 200, { allowed: on, terminals: list, home: this.home, folder: this.defaultFolder() }), true;
    }
    if (!this.allowed()) return send(res, 403, { error: OFF_TEXT }), true;
    if (p === '/api/terminals' && req.method === 'POST') {
      const b = await body(req, 64 * 1024).catch(() => ({}));
      try { return send(res, 200, { terminal: (await this.create(b)).info() }), true; }
      catch (e) { return send(res, e.status || 500, { error: e.message }), true; }
    }
    const m = p.match(/^\/api\/terminals\/([\w-]{1,40})\/close$/);
    if (m && req.method === 'POST') return send(res, 200, { ok: this.close(m[1], 'closed') }), true;
    return send(res, 404, { error: 'not found' }), true;
  }

  // ---------- WebSocket ----------

  /// /api/terminals/<id>/socket (the caller has already checked the key).
  upgrade(req, socket, head, url) {
    const m = url.pathname.match(/^\/api\/terminals\/([\w-]{1,40})\/socket$/);
    if (!m) return refuseUpgrade(socket, 404, 'not found');
    if (!sameOrigin(req)) return refuseUpgrade(socket, 403, 'Not from this page.');
    if (!this.allowed()) return refuseUpgrade(socket, 403, OFF_TEXT);
    const t = this.map.get(m[1]);
    if (!t) return refuseUpgrade(socket, 404, 'That terminal has ended.');
    const ws = acceptWebSocket(req, socket, head);
    if (!ws) return;
    this.attach(t, ws, { cols: Number(url.searchParams.get('cols')), rows: Number(url.searchParams.get('rows')) });
  }

  // ---------- terminals ----------

  defaultFolder() {
    const f = this.lastFolder;
    return f && isDir(f) ? f : this.home;
  }

  async list() {
    const all = [...this.map.values()];
    await Promise.all(all.map((t) => this.describe(t)));
    return all.sort((a, b) => b.lastUsed - a.lastUsed).map((t) => t.info());
  }

  get(id) { return this.map.get(id) || null; }

  async create({ cwd, cols, rows } = {}) {
    if (!this.allowed()) throw status(403, OFF_TEXT);
    if (this.map.size >= MAX_TERMINALS) throw status(429, `${MAX_TERMINALS} terminals are open already. Close one first.`);
    let dir = typeof cwd === 'string' && cwd.trim() ? cwd.trim() : this.defaultFolder();
    if (dir === '~' || dir.startsWith('~/')) dir = path.join(this.home, dir.slice(1));
    if (!path.isAbsolute(dir) || !isDir(dir)) throw status(400, `There's no folder at ${dir}.`);
    const t = new Terminal(crypto.randomBytes(8).toString('hex'), dir);
    t.cols = clamp(cols, 2, 500, 80);
    t.rows = clamp(rows, 1, 300, 24);
    await this.spawn(t);
    this.map.set(t.id, t);
    this.lastFolder = dir;
    this.idleFrom(t);
    this.log(`terminal: opened ${t.id} (${this.map.size} open)`);
    return t;
  }

  spawn(t) {
    const shell = loginShell();
    // sh inside the new terminal: report the terminal and its own pid, take the size, become the login shell.
    const inner = 'printf "%s %s\\n" "$(tty)" "$$" >&3; exec 3>&-; stty rows "$1" cols "$2" 2>/dev/null; exec "$0" -l';
    const outer = 'cat 3>&- | exec /usr/bin/script -q /dev/null /bin/sh -c "$1" "$2" "$3" "$4"';
    const child = spawn('/bin/zsh', ['-fc', outer, 'omni-terminal', inner, shell, String(t.rows), String(t.cols)], {
      cwd: t.cwd, env: shellEnv(shell), stdio: ['pipe', 'pipe', 'pipe', 'pipe'], detached: true,
    });
    t.child = child;
    t.input = child.stdin;
    t.input.on('error', () => {});
    let errText = '';
    child.stderr.on('data', (d) => { if (errText.length < 400) errText += d; });
    child.stdout.on('data', (d) => this.output(t, d));
    child.on('exit', (code, signal) => this.ended(t, code, signal));
    return new Promise((resolve, reject) => {
      let line = '';
      const fail = (why) => { clearTimeout(timer); try { process.kill(-child.pid, 'SIGKILL'); } catch {} reject(status(500, `Couldn't start a shell: ${why}`)); };
      const timer = setTimeout(() => fail('it didn\'t start in time.'), 8000);
      child.on('error', (e) => fail(e.message));
      child.on('exit', () => { if (!t.tty) fail(errText.trim().slice(0, 200) || 'it quit straight away.'); });
      child.stdio[3].on('data', (d) => {
        if (t.tty) return;
        line += d;
        const m = line.match(/^(\/dev\/tty\w+) (\d+)\n/);
        if (!m) { if (line.includes('\n')) fail('no terminal.'); return; }
        clearTimeout(timer);
        t.tty = m[1];
        t.shellPid = Number(m[2]);
        t.command = path.basename(shell);
        resolve();
      });
      child.stdio[3].on('error', () => {});
    });
  }

  output(t, d) {
    t.chunks.push(d);
    t.size += d.length;
    t.nowTail = scanModes(t.nowModes, t.nowTail, d);
    while (t.size > SCROLLBACK && t.chunks.length > 1) {
      const old = t.chunks.shift();
      t.size -= old.length;
      t.modeTail = scanModes(t.modes, t.modeTail, old);
      t.trimmed = true;
    }
    for (const c of t.clients) {
      c.send(d);
      if (c.buffered > BEHIND && !t.paused) this.pause(t);
    }
  }

  /// A device is behind: hold the program's output until it catches up (or drop the device if it never does).
  pause(t) {
    t.paused = true;
    t.child.stdout.pause();
    const since = Date.now();
    const check = () => {
      if (!t.paused) return;
      const behind = [...t.clients].filter((c) => c.buffered > BEHIND / 4);
      for (const c of behind) if (Date.now() - since > BEHIND_MS) { c.close(4000, 'too far behind'); c.destroy(); }
      if (!behind.length || Date.now() - since > BEHIND_MS) { t.paused = false; t.child.stdout.resume(); return; }
      setTimeout(check, 50);
    };
    setTimeout(check, 50);
  }

  /// What a device sees first: modes as they stood where the scrollback starts, then the scrollback itself.
  replay(t) {
    let buf = Buffer.concat(t.chunks);
    if (t.trimmed) {
      // Start on a clean line, not part-way through a character or a control sequence.
      const nl = buf.subarray(0, 4096).indexOf(0x0a);
      buf = nl >= 0 ? buf.subarray(nl + 1) : buf;
      const pre = [...t.modes].filter(([n, on]) => on && n !== 25).map(([n]) => `\x1b[?${n}h`);
      if (t.modes.get(25) === false) pre.push('\x1b[?25l');
      buf = Buffer.concat([Buffer.from(pre.join('')), buf]);
    }
    return buf;
  }

  attach(t, ws, { cols, rows }) {
    t.clients.add(ws);
    clearTimeout(t.idle); t.idle = null;
    t.lastUsed = Date.now();
    this.log(`terminal: ${t.id} attached (${t.clients.size} device${t.clients.size === 1 ? '' : 's'})`);
    ws.sendJSON({ type: 'hello', id: t.id, cwd: t.folder, command: t.command, cols: t.cols, rows: t.rows });
    const buf = this.replay(t);
    for (let i = 0; i < buf.length; i += 256 * 1024) ws.send(buf.subarray(i, i + 256 * 1024));
    const sameSize = (!cols || cols === t.cols) && (!rows || rows === t.rows);
    if (cols && rows) this.resize(t, cols, rows);
    // A full-screen program (vim, top) draws itself again when the size changes; nudge it when it doesn't.
    if (sameSize && (t.nowModes.get(1049) || t.nowModes.get(47) || t.nowModes.get(1047))) this.nudge(t);
    ws.on('message', (data, binary) => {
      if (binary) return this.input(t, data);
      let msg; try { msg = JSON.parse(String(data)); } catch { return; }
      if (msg?.type === 'resize') this.resize(t, Number(msg.cols), Number(msg.rows));
      else if (msg?.type === 'input' && typeof msg.data === 'string') this.input(t, Buffer.from(msg.data));
    });
    ws.on('close', () => {
      t.clients.delete(ws);
      if (this.map.get(t.id) === t) {
        this.log(`terminal: ${t.id} detached (${t.clients.size} left)`);
        if (!t.clients.size) this.idleFrom(t);
      }
    });
    this.describe(t).then(() => this.sendStatus(t));
    this.tick();
  }

  input(t, data) {
    if (t.exited || !data.length) return;
    t.lastUsed = Date.now();
    t.input.write(data);
  }

  resize(t, cols, rows) {
    cols = clamp(cols, 2, 500, t.cols); rows = clamp(rows, 1, 300, t.rows);
    if (cols === t.cols && rows === t.rows) return;
    t.cols = cols; t.rows = rows;
    this.applySize(t);
  }

  /// One `stty` at a time per terminal; the latest size wins.
  applySize(t, override) {
    if (t.sizing) { t.sizeAgain = true; return; }
    t.sizing = true;
    const [rows, cols] = override || [t.rows, t.cols];
    execFile('/bin/stty', ['-f', t.tty, 'rows', String(rows), 'cols', String(cols)], { timeout: 3000 }, () => {
      t.sizing = false;
      if (t.sizeAgain) { t.sizeAgain = false; this.applySize(t); }
    });
  }

  nudge(t) {
    if (t.rows < 2) return;
    this.applySize(t, [t.rows - 1, t.cols]);
    setTimeout(() => { t.sizeAgain = false; this.applySize(t); }, 60);
  }

  idleFrom(t) {
    clearTimeout(t.idle);
    t.idle = setTimeout(() => {
      if (t.clients.size) return;
      this.log(`terminal: ${t.id} closed after ${Math.round(this.idleMs / 60_000)} min with nobody attached`);
      this.close(t.id, 'idle');
    }, this.idleMs);
    t.idle.unref?.();
  }

  /// Closes a terminal: hangs up every process group on it, then makes sure they're gone.
  close(id, reason = 'closed') {
    const t = this.map.get(id);
    if (!t) return false;
    this.map.delete(id);
    clearTimeout(t.idle);
    for (const c of t.clients) { c.sendJSON({ type: 'closed', reason }); c.close(1000, reason); }
    t.clients.clear();
    this.hangUp(t);
    if (reason !== 'idle') this.log(`terminal: closed ${t.id} (${this.map.size} open)`);
    return true;
  }

  closeAll(reason = 'closed') {
    for (const id of [...this.map.keys()]) this.close(id, reason);
  }

  async hangUp(t) {
    const groups = new Set([t.child.pid]);
    if (t.shellPid) groups.add(t.shellPid);
    if (t.tty && !t.exited) for (const p of await this.processes(t)) groups.add(p.pgid);
    for (const g of groups) { try { process.kill(-g, 'SIGHUP'); } catch {} }
    try { t.input.destroy(); } catch {}
    setTimeout(() => { for (const g of groups) { try { process.kill(-g, 'SIGKILL'); } catch {} } }, 2000).unref?.();
  }

  ended(t, code, signal) {
    if (t.exited) return;
    t.exited = { code, signal };
    try { t.input.destroy(); } catch {}
    try { process.kill(-t.child.pid, 'SIGKILL'); } catch {}   // the `cat` that fed it
    if (this.map.get(t.id) !== t) return;
    this.map.delete(t.id);
    clearTimeout(t.idle);
    this.log(`terminal: ${t.id} ended (${this.map.size} open)`);
    // Whatever the shell printed last is on its way already; the goodbye follows it.
    for (const c of t.clients) { c.sendJSON({ type: 'exit', code, signal }); c.close(1000, 'exited'); }
    t.clients.clear();
  }

  // ---------- what's running ----------

  async processes(t) {
    const out = await run('/bin/ps', ['-o', 'pid=,pgid=,tpgid=,comm=', '-t', t.tty.replace(/^\/dev\//, '')]);
    return out.split('\n').map((l) => l.trim().match(/^(\d+)\s+(\d+)\s+(-?\d+)\s+(.+)$/)).filter(Boolean)
      .map((m) => ({ pid: Number(m[1]), pgid: Number(m[2]), tpgid: Number(m[3]), comm: m[4] }));
  }

  /// The program in front (`zsh`, `vim`, `claude`) and the folder it's in.
  async describe(t) {
    if (!t.tty || t.exited) return;
    const procs = await this.processes(t);
    const fg = procs.find((p) => p.pid === p.tpgid) || procs.find((p) => p.pgid === p.tpgid) || procs.find((p) => p.pid === t.shellPid);
    if (!fg) return;
    t.command = path.basename(fg.comm).replace(/^-/, '');
    const cwd = (await cwdOf(fg.pid)) || (fg.pid !== t.shellPid ? await cwdOf(t.shellPid) : null);
    if (cwd) {
      t.folder = cwd;
      if (this.mostRecent() === t) this.lastFolder = cwd;
    }
  }

  mostRecent() {
    let best = null;
    for (const t of this.map.values()) if (!best || t.lastUsed > best.lastUsed) best = t;
    return best;
  }

  sendStatus(t) {
    const key = `${t.command}\n${t.folder}`;
    if (key === t.sentStatus) return;
    t.sentStatus = key;
    for (const c of t.clients) c.sendJSON({ type: 'status', command: t.command, cwd: t.folder });
  }

  /// While a device is attached, tell it when the program in front or its folder changes.
  tick() {
    if (this.ticker) return;
    this.ticker = setInterval(async () => {
      const busy = [...this.map.values()].filter((t) => t.clients.size);
      if (!busy.length) { clearInterval(this.ticker); this.ticker = null; return; }
      for (const t of busy) { await this.describe(t); this.sendStatus(t); }
    }, STATUS_MS);
    this.ticker.unref?.();
  }
}

const OFF_TEXT = 'Terminal is turned off on this Mac. Turn on "Allow Terminal, Files and Browser from paired devices" in Omni Connect › Settings › Phone.';

/// A browser always says which page opened a connection; one from another site is turned away, so a page
/// elsewhere can't use this Mac's login cookie to open a shell. The apps send no Origin.
export function sameOrigin(req) {
  const o = req.headers.origin;
  if (!o) return true;
  try { return new URL(o).host === String(req.headers.host || ''); } catch { return false; }
}

async function cwdOf(pid) {
  const out = await run('/usr/sbin/lsof', ['-a', '-p', String(pid), '-d', 'cwd', '-Fn']);
  const line = out.split('\n').find((l) => l.startsWith('n'));
  return line ? line.slice(1) : null;
}

function isDir(d) { try { return fs.statSync(d).isDirectory(); } catch { return false; } }
function clamp(n, lo, hi, dflt) { n = Math.round(Number(n)); return Number.isFinite(n) && n >= lo ? Math.min(n, hi) : dflt; }
function status(code, message) { const e = new Error(message); e.status = code; return e; }

