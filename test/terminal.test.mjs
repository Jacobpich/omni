// Terminal: a real shell on the Mac from a paired device, end to end through the real server.
// The server runs on a free port with a scratch home folder and data folder, so the shell starts clean and
// nothing here touches the real ~/.claude or Omni's own settings.
// Run with `npm test` (Node's own test runner; nothing to install).
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const scratch = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'omni-terminal-test-')));
const home = path.join(scratch, 'home');
const data = path.join(scratch, 'data');
const work = path.join(scratch, 'work folder');
for (const d of [home, data, work]) fs.mkdirSync(d, { recursive: true });
// An empty .zshrc keeps zsh from asking a new user to set it up.
for (const f of ['.zshrc', '.zprofile', '.bash_profile']) fs.writeFileSync(path.join(home, f), '');
const KEY = 'terminal-test-key-' + Math.random().toString(36).slice(2);
fs.writeFileSync(path.join(data, 'config.json'), JSON.stringify({ token: KEY, codex: false, forge: false, terminal: true }));

const port = await new Promise((resolve) => {
  const s = net.createServer().listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => resolve(p)); });
});
const base = `http://127.0.0.1:${port}`;
let log = '';
const server = spawn(process.execPath, [path.join(ROOT, 'server.mjs')], {
  cwd: ROOT,
  env: { ...process.env, HOME: home, OMNI_DATA_DIR: data, OMNI_EDITION: 'connect', CR_PORT: String(port), CR_BIND: '127.0.0.1',
    OMNI_TERMINAL_IDLE_MS: '1500', OMNI_TERMINAL_SHELL: '/bin/zsh', OMNI_CLAUDE_BIN: '/usr/bin/false' },
  stdio: ['ignore', 'pipe', 'pipe'],
});
server.stdout.on('data', (d) => { log += d; });
server.stderr.on('data', (d) => { log += d; });
await waitFor(() => log.includes(`listening on http://127.0.0.1:${port}`), 20000, 'the server to start');

test.after(async () => {
  server.kill('SIGTERM');
  await new Promise((r) => { if (server.exitCode !== null) r(); else { server.on('exit', r); setTimeout(r, 5000); } });
  fs.rmSync(scratch, { recursive: true, force: true });
});

// ---------- helpers ----------

async function waitFor(check, ms, what) {
  const end = Date.now() + ms;
  while (Date.now() < end) { if (await check()) return; await new Promise((r) => setTimeout(r, 50)); }
  throw new Error(`timed out waiting for ${what}`);
}

async function call(p, { method = 'GET', body, key = KEY, headers = {} } = {}) {
  const res = await fetch(base + p, {
    method, headers: { ...(key ? { 'x-token': key } : {}), ...(body ? { 'content-type': 'application/json' } : {}), ...headers },
    body: body ? JSON.stringify(body) : undefined,
  });
  return { status: res.status, body: await res.json().catch(() => ({})) };
}

/// The status a WebSocket handshake is answered with (101, or why not).
function handshake(p, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request(base + p, { headers: { connection: 'Upgrade', upgrade: 'websocket', 'sec-websocket-version': '13',
      'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ==', ...headers } });
    req.on('upgrade', (res, socket) => { socket.destroy(); resolve({ status: 101 }); });
    req.on('response', (res) => { res.resume(); resolve({ status: res.statusCode, error: res.headers['x-omni-error'] }); });
    req.on('error', reject);
    req.end();
  });
}

/// A device attached to a terminal: everything it has been sent, as text, and the control messages.
async function attach(id, { cols = 100, rows = 30 } = {}) {
  const ws = new WebSocket(`ws://127.0.0.1:${port}/api/terminals/${id}/socket?cols=${cols}&rows=${rows}`, { headers: { 'x-token': KEY } });
  ws.binaryType = 'arraybuffer';
  const dev = { ws, text: '', messages: [], closed: false };
  ws.onmessage = (e) => {
    if (typeof e.data === 'string') dev.messages.push(JSON.parse(e.data));
    else dev.text += Buffer.from(e.data).toString('utf8');
  };
  ws.onclose = () => { dev.closed = true; };
  await new Promise((resolve, reject) => { ws.onopen = resolve; ws.onerror = () => reject(new Error('could not attach')); });
  await waitFor(() => dev.messages.length, 3000, 'hello');
  dev.type = (s) => ws.send(new TextEncoder().encode(s));
  dev.until = (re, ms = 8000) => waitFor(() => re.test(dev.text.replace(/\x1b\[[0-9;?]*[A-Za-z]/g, '')), ms, String(re))
    .catch((e) => { e.message += `\nscreen so far: ${JSON.stringify(dev.text.slice(-600))}`; throw e; });
  dev.close = async () => { ws.close(); await waitFor(() => dev.closed, 3000, 'the socket to close'); };
  return dev;
}

const alive = (pid) => { try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; } };
const open = async (body = {}) => {
  const r = await call('/api/terminals', { method: 'POST', body: { cwd: work, cols: 100, rows: 30, ...body } });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  return r.body.terminal;
};

// ---------- tests ----------

test('every terminal route needs the key', async () => {
  assert.equal((await call('/api/terminals', { key: null })).status, 401);
  assert.equal((await call('/api/terminals', { method: 'POST', key: null, body: { cwd: work } })).status, 401);
  assert.equal((await call('/api/terminals', { key: 'wrong' })).status, 401);
  const t = await open();
  assert.equal((await call(`/api/terminals/${t.id}/close`, { method: 'POST', key: null })).status, 401);
  assert.equal((await handshake(`/api/terminals/${t.id}/socket`)).status, 401);
  assert.equal((await handshake(`/api/terminals/${t.id}/socket`, { 'x-token': 'wrong' })).status, 401);
  // A page on another site can't ride on the login cookie.
  assert.equal((await handshake(`/api/terminals/${t.id}/socket`, { 'x-token': KEY, origin: 'http://evil.example' })).status, 403);
  assert.equal((await handshake(`/api/terminals/${t.id}/socket`, { 'x-token': KEY, origin: base })).status, 101);
  assert.equal((await handshake('/api/terminals/nope/socket', { 'x-token': KEY })).status, 404);
  assert.equal((await call(`/api/terminals/${t.id}/close`, { method: 'POST' })).body.ok, true);
});

test('opens a login shell in the folder, and passes keys and output both ways', async () => {
  const t = await open();
  assert.equal(t.cwd, work);
  const dev = await attach(t.id);
  assert.equal(dev.messages[0].type, 'hello');
  assert.equal(dev.messages[0].id, t.id);
  dev.type('echo "omni-$((6*7))"; pwd; stty size; [[ -o login ]] && echo login-shell; printf "\\033[31mred\\033[0m\\n"\r');
  await dev.until(/omni-42/);
  await dev.until(new RegExp(work.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')));
  await dev.until(/30 100/);
  await dev.until(/login-shell/);
  assert.match(dev.text, /\x1b\[31mred\x1b\[0m/, 'colours come through as they are');
  // An interactive program reads single keys straight from the terminal.
  dev.type('read -k 1 "k?press a key: "; echo; echo "got=$k"\r');
  await dev.until(/press a key:/);
  dev.type('x');
  await dev.until(/got=x/);
  await dev.close();
  await call(`/api/terminals/${t.id}/close`, { method: 'POST' });
});

test('a new size reaches the terminal and the program in front', async () => {
  const t = await open();
  const dev = await attach(t.id);
  dev.type("trap 'echo winched' WINCH\r");
  await dev.until(/% $/m).catch(() => {});
  dev.ws.send(JSON.stringify({ type: 'resize', cols: 120, rows: 40 }));
  await dev.until(/winched/);
  dev.type('stty size\r');
  await dev.until(/40 120/);
  await dev.close();
  await call(`/api/terminals/${t.id}/close`, { method: 'POST' });
});

test('a shell keeps running without a device, and coming back replays its scrollback', async () => {
  const t = await open();
  let dev = await attach(t.id);
  dev.type('echo "before-$((1+1))"; cd ..; sleep 30\r');
  await dev.until(/before-2/);
  await dev.close();
  // Still there, with what's running and where.
  await waitFor(async () => (await call('/api/terminals')).body.terminals?.some((x) => x.id === t.id && x.command === 'sleep'), 8000, 'the list to show sleep');
  const listed = (await call('/api/terminals')).body.terminals.find((x) => x.id === t.id);
  assert.equal(listed.cwd, scratch);
  assert.equal(listed.attached, 0);
  dev = await attach(t.id);
  await dev.until(/before-2/);   // from the scrollback
  dev.type('\x03');               // Ctrl-C stops the sleep
  dev.type('echo "after-$((2+1))"\r');
  await dev.until(/after-3/);
  await dev.close();
  await call(`/api/terminals/${t.id}/close`, { method: 'POST' });
});

test('a long scrollback keeps its newest part, with the screen modes in force where it starts', async () => {
  const t = await open();
  let dev = await attach(t.id);
  // Application cursor keys on, then about 1 MB of output: more than the 512 KB the Mac keeps.
  dev.type("printf '\\033[?1h'; seq 1 150000; echo done-$((5*5))\r");
  await dev.until(/done-25/, 15000);
  await dev.close();
  dev = await attach(t.id);
  await dev.until(/done-25/);
  const replay = dev.text;
  assert.ok(replay.length < 600 * 1024, `replay is ${replay.length} bytes`);
  assert.ok(replay.startsWith('\x1b[?1h'), 'the cursor-key mode from before the cut comes first');
  assert.match(replay, /\n149999\r?\n150000\r?\n/);
  assert.doesNotMatch(replay, /\n1\r?\n2\r?\n3\r?\n/);
  await dev.close();
  await call(`/api/terminals/${t.id}/close`, { method: 'POST' });
});

test('closing a terminal ends its shell and everything started from it', async () => {
  const t = await open();
  const dev = await attach(t.id);
  dev.type('setopt no_bang_hist\r');
  dev.type('echo "shell=$$"; sleep 300 & echo "job=$!"; sleep 301\r');
  await dev.until(/job=\d+/);
  const shell = Number(dev.text.match(/shell=(\d+)/)[1]);
  const job = Number(dev.text.match(/job=(\d+)/)[1]);
  assert.ok(alive(shell) && alive(job));
  assert.equal((await call(`/api/terminals/${t.id}/close`, { method: 'POST' })).body.ok, true);
  await waitFor(() => dev.closed, 3000, 'the device to be told');
  assert.ok(dev.messages.some((m) => m.type === 'closed'));
  await waitFor(() => !alive(shell) && !alive(job), 5000, 'the shell and its jobs to end');
  assert.equal((await call('/api/terminals')).body.terminals.some((x) => x.id === t.id), false);
  assert.equal((await handshake(`/api/terminals/${t.id}/socket`, { 'x-token': KEY })).status, 404);
});

test('typing exit ends the terminal and says so', async () => {
  const t = await open();
  const dev = await attach(t.id);
  dev.type('exit\r');
  await waitFor(() => dev.messages.some((m) => m.type === 'exit'), 5000, 'the exit message');
  await waitFor(() => dev.closed, 3000, 'the socket to close');
  assert.equal((await call('/api/terminals')).body.terminals.some((x) => x.id === t.id), false);
});

test('a shell nobody comes back to is closed after the idle time', async () => {
  const t = await open();
  const dev = await attach(t.id);
  dev.type('echo "pid=$$"\r');
  await dev.until(/pid=\d+/);
  const shell = Number(dev.text.match(/pid=(\d+)/)[1]);
  await dev.close();
  // OMNI_TERMINAL_IDLE_MS is 1.5 s for this test server.
  await waitFor(() => !alive(shell), 6000, 'the idle shell to end');
  assert.equal((await call('/api/terminals')).body.terminals.some((x) => x.id === t.id), false);
});

test('a folder that does not exist is refused', async () => {
  const r = await call('/api/terminals', { method: 'POST', body: { cwd: path.join(scratch, 'missing') } });
  assert.equal(r.status, 400);
  assert.match(r.body.error, /no folder/);
});

test('the page gets xterm.js as modules', async () => {
  for (const f of ['xterm.mjs', 'addon-fit.mjs']) {
    const r = await fetch(`${base}/vendor/xterm/${f}`);
    assert.equal(r.status, 200);
    assert.equal(r.headers.get('content-type'), 'text/javascript');
    assert.match(await r.text(), /export\{/);
  }
  const css = await fetch(`${base}/vendor/xterm/xterm.css`);
  assert.equal(css.headers.get('content-type'), 'text/css');
});

test('with the switch off, terminals are refused and open ones close', async () => {
  const t = await open();
  const dev = await attach(t.id);
  dev.type('echo "pid=$$"\r');
  await dev.until(/pid=\d+/);
  const shell = Number(dev.text.match(/pid=(\d+)/)[1]);
  // Only the Mac itself, with the master key, can flip it (Omni Connect's Settings).
  assert.equal((await call('/api/admin/terminal', { method: 'POST', body: { on: false }, key: 'wrong' })).status, 403);
  const off = await call('/api/admin/terminal', { method: 'POST', body: { on: false } });
  assert.deepEqual(off.body, { on: false, open: 0 });
  assert.equal(JSON.parse(fs.readFileSync(path.join(data, 'config.json'), 'utf8')).terminal, false);
  await waitFor(() => dev.closed, 3000, 'the open terminal to close');
  await waitFor(() => !alive(shell), 5000, 'its shell to end');
  const refused = await call('/api/terminals', { method: 'POST', body: { cwd: work } });
  assert.equal(refused.status, 403);
  assert.match(refused.body.error, /turned off/);
  assert.equal((await call('/api/terminals')).body.allowed, false);
  assert.equal((await call('/api/info')).body.terminal, false);
  assert.equal((await handshake(`/api/terminals/${t.id}/socket`, { 'x-token': KEY })).status, 403);
  // On again.
  assert.equal((await call('/api/admin/terminal', { method: 'POST', body: { on: true } })).body.on, true);
  const again = await open();
  assert.equal((await call(`/api/terminals/${again.id}/close`, { method: 'POST' })).body.ok, true);
});

test("what's typed and printed never reaches the server log", async () => {
  assert.match(log, /terminal: opened/);
  for (const secret of ['omni-42', 'before-2', 'after-3', 'echo', 'winched']) assert.equal(log.includes(secret), false, secret);
});
