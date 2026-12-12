// A message to a Codex chat that another program has open (the Codex app, a terminal Codex) waits on the Mac
// and goes by itself once that program lets go, instead of failing with "close it there".
// Uses the real Codex program in the test's throwaway home: nothing is signed in there, so nothing reaches
// an account. A second Codex app-server, started by the test, plays the Codex app holding the chat.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { startServer } from './server-helper.mjs';

const CODEX = ['/opt/homebrew/bin/codex', '/usr/local/bin/codex', '/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex']
  .find((f) => fs.existsSync(f));

/** An Omni server with Codex on, in a throwaway home whose Codex has no plugins or apps to download. */
async function codexServer() {
  const srv = await startServer({ config: { codex: {}, forge: false } });
  const codexHome = path.join(srv.home, '.codex');
  fs.mkdirSync(codexHome, { recursive: true });
  fs.writeFileSync(path.join(codexHome, 'config.toml'), '[features]\nplugins = false\napps = false\n');
  return { srv, codexHome };
}

/** Stops the Codex app-servers the test server started, then the server and its home. */
async function stopServer(srv) {
  let kids = [];
  try { kids = execFileSync('/usr/bin/pgrep', ['-P', String(srv.proc.pid)]).toString().split('\n').filter(Boolean).map(Number); } catch {}
  for (const k of kids) { try { process.kill(k, 'SIGTERM'); } catch {} }
  await until(() => kids.every((k) => { try { process.kill(k, 0); return false; } catch { return true; } }), 5000);
  await srv.stop();
}

const until = async (fn, ms = 20000) => {
  const end = Date.now() + ms;
  for (;;) {
    const v = await fn();
    if (v) return v;
    if (Date.now() > end) return v;
    await new Promise((r) => setTimeout(r, 250));
  }
};

/** A Codex app-server that opens a new chat with one message and keeps it open, as the Codex app would. */
async function holder(codexHome, cwd) {
  const p = spawn(CODEX, ['app-server'], { env: { ...process.env, CODEX_HOME: codexHome }, stdio: ['pipe', 'pipe', 'ignore'] });
  let buf = '', n = 0;
  const waits = new Map();
  p.stdout.on('data', (d) => {
    buf += d;
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i); buf = buf.slice(i + 1);
      try { const m = JSON.parse(line); if (m.id != null && waits.has(m.id)) { waits.get(m.id)(m); waits.delete(m.id); } } catch {}
    }
  });
  const call = (method, params) => new Promise((r) => { const id = ++n; waits.set(id, r); p.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n'); });
  await call('initialize', { clientInfo: { name: 'omni-test-holder', version: '1' } });
  p.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'initialized' }) + '\n');
  const t = (await call('thread/start', { cwd })).result.thread;
  await call('turn/start', { threadId: t.id, input: [{ type: 'text', text: 'hello', text_elements: [] }] });
  const saved = await until(() => {
    const found = [];
    const walk = (d) => { try { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const q = path.join(d, e.name); if (e.isDirectory()) walk(q); else if (q.includes(t.id)) found.push(q); } } catch {} };
    walk(path.join(codexHome, 'sessions'));
    return found.length > 0;
  }, 15000);
  const exited = new Promise((r) => p.once('exit', r));
  return { id: t.id, saved, stop: () => { if (p.exitCode === null && p.signalCode === null) p.kill(); return exited; } };
}

test('a message to a Codex chat open in another program waits, then goes when it lets go', { skip: !CODEX && 'Codex is not installed', timeout: 120000 }, async () => {
  const { srv, codexHome } = await codexServer();
  const h = await holder(codexHome, srv.home);
  try {
    assert.ok(h.saved, 'Codex saved the held chat');
    const id = `codex:${h.id}`;
    const a = await srv.post(`/api/sessions/${id}/send`, { text: 'from the phone', clientId: 'c1' });
    assert.equal(a.status, 200, a.text);
    assert.equal(a.body.waiting, true);
    let w = (await srv.get(`/api/sessions/${id}?limit=1`)).body.waiting;
    assert.deepEqual(w.map((x) => [x.text, x.failed]), [['from the phone', false]]);

    // A second message lines up behind it; Cancel drops just that one.
    const b = await srv.post(`/api/sessions/${id}/send`, { text: 'second' });
    assert.equal(b.body.waiting, true);
    assert.equal((await srv.post(`/api/sessions/${id}/waiting`, { do: 'cancel', qid: b.body.qid })).status, 200);
    w = (await srv.get(`/api/sessions/${id}?limit=1`)).body.waiting;
    assert.deepEqual(w.map((x) => x.text), ['from the phone']);

    // "Send now" can't take a chat from the program that has it open: it keeps waiting and says why.
    const now = await srv.post(`/api/sessions/${id}/waiting`, { do: 'now' });
    assert.equal(now.status, 409);
    assert.match(now.body.message, /still has this chat open on your Mac\. Your message goes by itself/);
    assert.doesNotMatch(now.body.message, /only one program|separate copy/);
    w = (await srv.get(`/api/sessions/${id}?limit=1`)).body.waiting;
    assert.deepEqual(w.map((x) => [x.text, x.failed]), [['from the phone', false]]);

    // The same message sent again (a retry from the phone) isn't queued twice.
    assert.equal((await srv.post(`/api/sessions/${id}/send`, { text: 'from the phone', clientId: 'c1' })).body.duplicate, true);

    // The other program lets go: the message goes by itself, without being asked again.
    await h.stop();
    w = await until(async () => { const x = (await srv.get(`/api/sessions/${id}?limit=1`)).body.waiting; return x.length === 0 && x; }, 30000);
    assert.deepEqual(w, [], `still waiting: ${JSON.stringify((await srv.get(`/api/sessions/${id}?limit=1`)).body.waiting)}`);
    assert.doesNotMatch(srv.log(), /only one program/);
  } finally {
    await h.stop().catch(() => {});
    await stopServer(srv);
  }
});

test('a fork ("send as a separate copy") never waits', { skip: !CODEX && 'Codex is not installed', timeout: 120000 }, async () => {
  const { srv, codexHome } = await codexServer();
  const h = await holder(codexHome, srv.home);
  try {
    const r = await srv.post(`/api/sessions/codex:${h.id}/send`, { text: 'copy please', fork: true });
    assert.notEqual(r.body?.waiting, true, r.text);
    assert.deepEqual((await srv.get(`/api/sessions/codex:${h.id}?limit=1`)).body.waiting, []);
  } finally {
    await h.stop().catch(() => {});
    await stopServer(srv);
  }
});
