// Starts a real Omni server for a test, in a throwaway home folder: its own data folder, ~/.claude and
// ~/.claude/omni-hook, so nothing on this Mac is read or changed. Claude Code is replaced by /usr/bin/false.
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const SERVER = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'server.mjs');

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.on('error', reject);
    s.listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => resolve(port)); });
  });
}

/** The environment a test server runs with: keep the test's Claude, Codex and Forge homes isolated. */
function cleanEnv(extra) {
  const env = {};
  for (const [k, v] of Object.entries(process.env)) {
    if (k === 'CLAUDECODE' || k === 'CLAUDE_CONFIG_DIR' || k.startsWith('CLAUDE_CODE_') || k.startsWith('CLAUDE_AGENT_SDK') || k === 'CLAUDE_PID') continue;
    if (k.startsWith('CODEX_') || k.startsWith('FORGE_') || k.startsWith('OMNI_') || k.startsWith('CR_')) continue;
    env[k] = v;
  }
  return { ...env, ...extra };
}

/**
 * `config`: extra config.json keys. `sessions`: chats Omni itself started ({ id: { title, cwd, createdAt } }).
 * Returns { port, token, home, base, get, post, raw, log, stop }.
 */
export async function startServer({ config = {}, sessions = {}, env = {} } = {}) {
  const home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'omni-test-')));
  const data = path.join(home, 'data');
  fs.mkdirSync(data, { recursive: true });
  fs.mkdirSync(path.join(home, '.claude', 'sessions'), { recursive: true });
  const port = await freePort();
  const token = crypto.randomBytes(16).toString('hex');
  fs.writeFileSync(path.join(data, 'config.json'), JSON.stringify({ token, port, push: {}, codex: false, forge: false, ...config }));
  fs.writeFileSync(path.join(data, 'sessions.json'), JSON.stringify({ sessions, autoMacSync: false }));
  const proc = spawn(process.execPath, [SERVER], {
    env: cleanEnv({ HOME: home, OMNI_DATA_DIR: data, OMNI_EDITION: 'connect', CR_PORT: String(port), CR_BIND: '127.0.0.1', OMNI_CLAUDE_BIN: '/usr/bin/false', FORGE_HOME: path.join(home, '.forge'), ...env }),
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let out = '';
  proc.stdout.on('data', (d) => { out += d; });
  proc.stderr.on('data', (d) => { out += d; });
  const base = `http://127.0.0.1:${port}`;
  const request = async (method, p, b, headers = {}) => {
    const res = await fetch(base + p, { method, headers: { 'x-token': token, ...(b ? { 'content-type': 'application/json' } : {}), ...headers }, body: b ? JSON.stringify(b) : undefined });
    const text = await res.text();
    let json = null; try { json = JSON.parse(text); } catch {}
    return { status: res.status, body: json, text };
  };
  const srv = {
    port, token, home, data, base, proc,
    alive: () => proc.exitCode === null && proc.signalCode === null,
    log: () => out,
    get: (p, headers) => request('GET', p, null, headers),
    post: (p, b = {}, headers) => request('POST', p, b, headers),
    /** Sends raw bytes and resolves with everything the server answers before it closes (or `ms` pass). */
    raw: (text, ms = 3000) => new Promise((resolve) => {
      const s = net.connect(port, '127.0.0.1');
      let got = '';
      const done = () => { clearTimeout(t); s.destroy(); resolve(got); };
      const t = setTimeout(done, ms);
      s.on('data', (d) => { got += d; });
      s.on('end', done); s.on('error', done); s.on('close', done);
      s.write(text);
    }),
    /** Listens to /api/events (for one chat with `session`); `events` fills with { event, data } as they come. */
    async listen(session) {
      const ac = new AbortController();
      const res = await fetch(`${base}/api/events${session ? `?session=${encodeURIComponent(session)}` : ''}`, { headers: { 'x-token': token }, signal: ac.signal });
      const events = [];
      (async () => {
        let buf = '';
        try {
          for await (const chunk of res.body) {
            buf += Buffer.from(chunk).toString();
            let i;
            while ((i = buf.indexOf('\n\n')) >= 0) {
              const block = buf.slice(0, i); buf = buf.slice(i + 2);
              const ev = block.match(/^event: (.+)$/m)?.[1], data = block.match(/^data: (.+)$/m)?.[1];
              if (ev && data) events.push({ event: ev, data: JSON.parse(data) });
            }
          }
        } catch {}
      })();
      return { events, close: () => ac.abort() };
    },
    /** A Claude Code process "on the Mac" for chat `id`, as Claude Code records it in ~/.claude/sessions. */
    macChat(id, pid, status) {
      fs.writeFileSync(path.join(home, '.claude', 'sessions', `${pid}.json`), JSON.stringify({ sessionId: id, pid, status, entrypoint: 'cli', updatedAt: Date.now() }));
    },
    async stop() {
      if (srv.alive()) { proc.kill('SIGKILL'); await new Promise((r) => proc.once('exit', r)); }
      fs.rmSync(home, { recursive: true, force: true });
    },
  };
  for (let i = 0; i < 150; i++) {
    if (!srv.alive()) break;
    try { if ((await fetch(base + '/api/hello')).ok) return srv; } catch {}
    await new Promise((r) => setTimeout(r, 100));
  }
  await srv.stop();
  throw new Error(`test server didn't start:\n${out}`);
}
