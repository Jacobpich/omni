// The iOS Simulator for the side panel: this Mac's simulators, and a live picture of one you can touch and type into.
// sim-helper.m does the work; it's built here with the Mac's own Xcode the first time (about a second) and kept.
//
// Routes (behind the server's key check and the Terminal switch):
//   GET  /api/simulators                        [{id, name, kind, system, state}]
//   POST /api/simulators/<id>/start | stop
//   WebSocket /api/simulators/<id>/socket?h=    Mac → device: binary = a JPEG of the screen, text = JSON {state…}
//                                               device → Mac: the JSON lines in sim-helper.m
import { execFile, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { acceptWebSocket } from './websocket.mjs';
import { refuseUpgrade } from './common.mjs';
import { sameOrigin } from './terminal.mjs';

const OFF_TEXT = 'This is turned off on the Mac. Turn on "Allow Terminal, Files and Browser from paired devices" in Omni Connect › Settings › Phone.';
const SOURCE = path.join(path.dirname(fileURLToPath(import.meta.url)), 'sim-helper.m');
const MAX_OPEN = 4;
const COMMANDS = new Set(['ok', 'size', 'touch', 'key', 'button']);

const run = (bin, args, timeout = 30_000) => new Promise((resolve) => {
  execFile(bin, args, { timeout, maxBuffer: 16 << 20 }, (err, stdout, stderr) => resolve({ ok: !err, out: String(stdout || ''), err: String(stderr || err?.message || '') }));
});

export class Simulators {
  constructor({ allowed = () => true, dir, log = console.log } = {}) {
    this.allowed = allowed;
    this.dir = dir;      // where the built helper is kept
    this.log = log;
    this.open = new Set();
    this.xcode = null;   // {at, path}
  }

  /// Xcode's folder, when this Mac has the full Xcode (the command line tools alone have no simulators).
  async developerDir() {
    if (this.xcode && Date.now() - this.xcode.at < 60_000) return this.xcode.path;
    const r = await run('/usr/bin/xcode-select', ['-p'], 4000);
    let p = r.ok ? r.out.trim() : '';
    if (!/\.app\/Contents\/Developer$/.test(p)) p = '/Applications/Xcode.app/Contents/Developer';
    this.xcode = { at: Date.now(), path: fs.existsSync(path.join(p, 'usr/bin/simctl')) ? p : null };
    return this.xcode.path;
  }
  async ready() { return !!(await this.developerDir()); }

  async simctl(...args) {
    const dev = await this.developerDir();
    if (!dev) return { ok: false, out: '', err: 'This Mac needs Xcode for iOS simulators.' };
    return run(path.join(dev, 'usr/bin/simctl'), args, 90_000);
  }

  async list() {
    const r = await this.simctl('list', 'devices', 'available', '-j');
    if (!r.ok) throw Object.assign(new Error(r.err.trim().split('\n').pop().slice(0, 200) || "Couldn't list the simulators."), { status: 503 });
    const all = [];
    for (const [runtime, devices] of Object.entries(JSON.parse(r.out).devices || {})) {
      const system = runtime.replace(/^.*SimRuntime\./, '').replace(/-/, ' ').replace(/-/g, '.');
      if (!/^iOS/.test(system)) continue;
      for (const d of devices) all.push({ id: d.udid, name: d.name, kind: /iPad/.test(d.deviceTypeIdentifier + d.name) ? 'ipad' : 'iphone', system, state: d.state === 'Booted' ? 'on' : d.state === 'Shutdown' ? 'off' : 'busy' });
    }
    const rank = (d) => (d.state === 'off' ? 2 : 0) + (d.kind === 'ipad' ? 1 : 0);
    return all.sort((a, b) => rank(a) - rank(b));   // otherwise in Xcode's order
  }

  async handle(req, res, url, { send }) {
    const p = url.pathname;
    if (p !== '/api/simulators' && !p.startsWith('/api/simulators/')) return false;
    if (!sameOrigin(req)) return send(res, 403, { error: 'Not from this page.' }), true;
    if (!this.allowed()) return send(res, 403, { error: OFF_TEXT }), true;
    try {
      if (p === '/api/simulators' && req.method === 'GET') return send(res, 200, { simulators: await this.list() }), true;
      const m = p.match(/^\/api\/simulators\/([0-9A-F-]{36})\/(start|stop)$/);
      if (m && req.method === 'POST') {
        const r = await this.simctl(m[2] === 'start' ? 'boot' : 'shutdown', m[1]);
        // Already that way: nothing to do.
        if (!r.ok && !/current state: (Booted|Shutdown)/.test(r.err)) return send(res, 500, { error: r.err.trim().split('\n').pop().slice(0, 300) }), true;
        return send(res, 200, { ok: true }), true;
      }
    } catch (e) { return send(res, e.status || 500, { error: e.message }), true; }
    return send(res, 404, { error: 'not found' }), true;
  }

  async helper() {
    const dev = await this.developerDir();
    if (!dev) throw new Error('This Mac needs Xcode for iOS simulators.');
    const src = fs.readFileSync(SOURCE);
    const bin = path.join(this.dir, `sim-helper-${crypto.createHash('sha256').update(src).digest('hex').slice(0, 12)}`);
    if (fs.existsSync(bin)) return { bin, dev };
    this.building ||= (async () => {
      fs.mkdirSync(this.dir, { recursive: true });
      for (const f of fs.readdirSync(this.dir)) if (f.startsWith('sim-helper-')) fs.rmSync(path.join(this.dir, f), { force: true });
      const tmp = `${bin}.${process.pid}`;
      const sdk = (await run('/usr/bin/xcrun', ['--sdk', 'macosx', '--show-sdk-path'], 15_000)).out.trim();
      const r = await run('/usr/bin/xcrun', ['clang', '-O2', '-fobjc-arc', ...(sdk ? ['-isysroot', sdk] : []), '-framework', 'Foundation', '-framework', 'CoreImage', '-framework', 'IOSurface', '-framework', 'ImageIO', '-framework', 'CoreGraphics', SOURCE, '-o', tmp], 120_000);
      if (!r.ok) throw new Error(`Couldn't build the simulator helper: ${r.err.trim().slice(0, 300)}`);
      fs.renameSync(tmp, bin);
      this.log('simulator: built the helper');
    })().finally(() => { this.building = null; });
    await this.building;
    return { bin, dev };
  }

  /// /api/simulators/<id>/socket (the caller has already checked the key).
  async upgrade(req, socket, head, url) {
    const id = url.pathname.match(/^\/api\/simulators\/([0-9A-F-]{36})\/socket$/)?.[1];
    if (!id) return refuseUpgrade(socket, 404, 'not found');
    if (!sameOrigin(req)) return refuseUpgrade(socket, 403, 'Not from this page.');
    if (!this.allowed()) return refuseUpgrade(socket, 403, OFF_TEXT);
    if (this.open.size >= MAX_OPEN) return refuseUpgrade(socket, 429, `${MAX_OPEN} simulators are being shown already.`);
    let h;
    try { h = await this.helper(); } catch (e) { return refuseUpgrade(socket, 503, e.message); }
    if (socket.destroyed) return;
    const ws = acceptWebSocket(req, socket, head);
    if (!ws) return;
    const child = spawn(h.bin, [h.dev, id], { stdio: ['pipe', 'pipe', 'ignore'] });
    this.open.add(child);
    this.log(`simulator: showing one (${this.open.size} open)`);
    const tell = (o) => { try { child.stdin.write(JSON.stringify(o) + '\n'); } catch {} };
    child.stdin.on('error', () => {});
    tell({ t: 'size', h: Number(url.searchParams.get('h')) || 1400 });
    let buf = Buffer.alloc(0);
    child.stdout.on('data', (d) => {
      buf = buf.length ? Buffer.concat([buf, d]) : d;
      while (buf.length >= 5) {
        const n = buf.readUInt32BE(0);
        if (buf.length < 5 + n) break;
        const body = buf.subarray(5, 5 + n);
        if (buf[4] === 0x4a) ws.send(body); else ws.send(body.toString('utf8'));
        buf = buf.subarray(5 + n);
      }
    });
    const end = () => { if (this.open.delete(child)) { try { child.kill(); } catch {} ws.close(1000, 'done'); this.log(`simulator: closed (${this.open.size} open)`); } };
    child.on('error', end); child.on('exit', end);
    ws.on('close', end);
    ws.on('message', (data, binary) => {
      if (binary || data.length > 4096) return;
      let m; try { m = JSON.parse(String(data)); } catch { return; }
      if (COMMANDS.has(m?.t)) tell(m);
    });
  }

  closeAll() { for (const c of this.open) { try { c.kill(); } catch {} } }
}
