// The server itself, run for real in a throwaway home folder (see server-helper.mjs).
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { projectOf, nameProjects } from '../providers/common.mjs';
import { startServer } from './server-helper.mjs';

test('a WebSocket upgrade with a broken address is refused with 400, and the server stays up', async () => {
  const srv = await startServer();
  try {
    // The request from the review: an absolute URL with a port out of range, which new URL() rejects.
    const answer = await srv.raw('GET http://a:99999/x HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n');
    assert.match(answer, /^HTTP\/1\.1 400 /);
    await new Promise((r) => setTimeout(r, 300));
    assert.ok(srv.alive(), `the server stopped:\n${srv.log()}`);
    assert.equal((await srv.get('/api/hello')).status, 200);
    // The same address on a plain request is a 400 too, not a 500.
    assert.match(await srv.raw('GET http://a:99999/x HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n'), /^HTTP\/1\.1 400 /);
    // A good upgrade still gets past the address: refused for its key, not for the address.
    assert.match(await srv.raw('GET /api/voice/forge HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n'), /^HTTP\/1\.1 401 /);
    assert.ok(srv.alive());
  } finally { await srv.stop(); }
});

// ---------- messages waiting for the Mac ----------

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(check, ms = 20000) {
  const end = Date.now() + ms;
  for (;;) {
    const v = await check();
    if (v) return v;
    if (Date.now() > end) throw new Error('timed out');
    await sleep(250);
  }
}
/** A process standing in for Claude Code on the Mac; `stubborn` ignores SIGTERM, so Omni can't take its chat. */
function macProcess(stubborn) {
  return spawn('/bin/sh', ['-c', `${stubborn ? "trap '' TERM; " : ''}while :; do sleep 1; done`], { stdio: 'ignore' });
}

test('a waiting message that fails leaves the queue, shows as failed with its text, and never blocks later sends', { timeout: 60000 }, async () => {
  const id = crypto.randomUUID();
  const srv = await startServer({ sessions: { [id]: { title: 'Waiting test', cwd: os.tmpdir(), createdAt: Date.now() } } });
  const mac = macProcess(true);
  const sse = await srv.listen(id);
  try {
    srv.macChat(id, mac.pid, 'busy');
    // Working on the Mac: both wait there.
    const a = await srv.post(`/api/sessions/${id}/send`, { text: 'first message' });
    assert.equal(a.status, 200); assert.equal(a.body.waiting, true);
    const b = await srv.post(`/api/sessions/${id}/send`, { text: 'second message' });
    assert.equal(b.body.waiting, true);
    // The Mac's turn ends, but the chat can't be taken from it (the process won't quit): delivery fails.
    srv.macChat(id, mac.pid, 'idle');
    const list = await until(async () => { const w = (await srv.get(`/api/sessions/${id}`)).body.waiting; return w.length === 2 && w.every((x) => x.failed) && w; });
    assert.deepEqual(list.map((x) => [x.text, x.failed]), [['first message', true], ['second message', true]]);
    assert.match(list[0].error, /release/);
    // The phone and the web page heard about it over SSE.
    const told = sse.events.filter((e) => e.event === 'waiting' && e.data.id === id).at(-1);
    assert.deepEqual(told.data.items.map((x) => [x.text, x.failed]), [['first message', true], ['second message', true]]);

    // The chat is free on the Mac now. A new message goes straight out: the failed ones don't make it queue.
    mac.kill('SIGKILL');
    await until(async () => !(await srv.get(`/api/sessions/${id}`)).body.session.live);
    const c = await srv.post(`/api/sessions/${id}/send`, { text: 'third message' });
    assert.equal(c.status, 200, c.text);
    assert.equal(c.body.id, id);
    assert.equal(c.body.waiting, undefined);

    // Dismiss one, retry the other.
    assert.equal((await srv.post(`/api/sessions/${id}/waiting`, { do: 'dismiss', qid: list[1].qid })).status, 200);
    assert.deepEqual((await srv.get(`/api/sessions/${id}`)).body.waiting.map((x) => x.text), ['first message']);
    const r = await srv.post(`/api/sessions/${id}/waiting`, { do: 'retry', qid: list[0].qid });
    assert.equal(r.status, 200, r.text);
    assert.deepEqual((await srv.get(`/api/sessions/${id}`)).body.waiting, []);
    assert.equal((await srv.post(`/api/sessions/${id}/waiting`, { do: 'retry', qid: list[0].qid })).status, 404);
    assert.ok(srv.alive(), srv.log());
  } finally { sse.close(); mac.kill('SIGKILL'); await srv.stop(); }
});

test('with takeover off, a send to a chat busy on the Mac is refused as before (409), and nothing waits', { timeout: 30000 }, async () => {
  const id = crypto.randomUUID();
  const srv = await startServer({ config: { autoTakeover: false }, sessions: { [id]: { title: 'Takeover test', cwd: os.tmpdir(), createdAt: Date.now() } } });
  const mac = macProcess(false);
  try {
    srv.macChat(id, mac.pid, 'busy');
    const a = await srv.post(`/api/sessions/${id}/send`, { text: 'hello' });
    assert.equal(a.status, 409, a.text);
    assert.equal(a.body.error, 'busy');
    assert.equal(a.body.waiting, undefined);
    assert.deepEqual((await srv.get(`/api/sessions/${id}`)).body.waiting, []);
    // Send now would stop the Mac's turn: not with takeover off.
    assert.equal((await srv.post(`/api/sessions/${id}/waiting`, { do: 'now' })).status, 409);
    // Idle but open on the Mac: still the Mac's, as before (the phone's own "take over" asks first).
    srv.macChat(id, mac.pid, 'idle');
    const b = await srv.post(`/api/sessions/${id}/send`, { text: 'hello' });
    assert.equal(b.status, 409);
    assert.equal(b.body.error, 'open_elsewhere');
    assert.equal(mac.exitCode, null, 'the Mac process was left alone');
  } finally { mac.kill('SIGKILL'); await srv.stop(); }
});

// ---------- prompts from the Mac's own Claude (the hook) ----------

test('the "even while I\'m at the Mac" setting is off until turned on, is saved, and holds Mac prompts for the phone', { timeout: 30000 }, async () => {
  const srv = await startServer();
  const sse = await srv.listen();   // Omni open somewhere, so there's something to show prompts on
  try {
    assert.deepEqual((await srv.get('/api/settings')).body, { macPromptsAtMac: false, suggestions: false });
    assert.equal((await srv.post('/api/settings', { macPromptsAtMac: 'yes' })).body.macPromptsAtMac, false);
    assert.equal((await srv.get('/api/settings', { 'x-token': 'wrong' })).status, 401);
    assert.deepEqual((await srv.post('/api/settings', { macPromptsAtMac: true })).body, { macPromptsAtMac: true, suggestions: false });
    assert.equal(JSON.parse(fs.readFileSync(path.join(srv.data, 'config.json'), 'utf8')).macPromptsAtMac, true);

    // With it on, a Terminal chat's permission prompt is held for the phone whoever's at the Mac.
    const secret = fs.readFileSync(path.join(srv.home, '.claude', 'omni-hook', `1-${srv.port}.secret`), 'utf8');
    const hook = (b, signal) => fetch(`${srv.base}/api/hook/permission`, { method: 'POST', signal, headers: { 'x-omni-hook': secret, 'content-type': 'application/json' },
      body: JSON.stringify({ hook_event_name: 'PermissionRequest', session_id: crypto.randomUUID(), tool_name: 'Bash', tool_input: { command: 'echo hi' }, permission_suggestions: [], ...b }) });
    const held = hook({});
    const box = await until(async () => (await srv.get('/api/approvals')).body.approvals.find((a) => a.fromMac));
    assert.equal(box.tool, 'Bash');
    assert.equal((await srv.post(`/api/approvals/${box.id}`, { decision: 'allow' })).status, 200);
    const res = await held;
    assert.equal(res.status, 200);
    assert.deepEqual((await res.json()).hookSpecificOutput, { hookEventName: 'PermissionRequest', decision: { behavior: 'allow' } });

    // Answered on the Mac instead: Claude stops the hook, and the box goes away.
    const ac = new AbortController();
    const second = hook({ tool_name: 'AskUserQuestion', tool_input: { questions: [{ question: 'Which?', options: [{ label: 'A' }] }] } }, ac.signal).catch(() => null);
    await until(async () => (await srv.get('/api/approvals')).body.approvals.some((a) => a.fromMac));
    ac.abort(); await second;
    await until(async () => !(await srv.get('/api/approvals')).body.approvals.some((a) => a.fromMac));

    assert.ok(srv.alive(), srv.log());
  } finally { sse.close(); await srv.stop(); }
});

// Two Omni instances may serve the same chat across a restart or a change of host.
async function pendingPermission(t, sessionId) {
  const srv = await startServer({ config: { macPromptsAtMac: true } });
  t.after(() => srv.stop());
  const events = await srv.listen();
  t.after(() => events.close());
  const secret = fs.readFileSync(path.join(srv.home, '.claude', 'omni-hook', `1-${srv.port}.secret`), 'utf8');
  const result = fetch(srv.base + '/api/hook/permission', {
    method: 'POST', headers: { 'x-omni-hook': secret, 'content-type': 'application/json' },
    body: JSON.stringify({ hook_event_name: 'PermissionRequest', session_id: sessionId, tool_name: 'Read', tool_input: {} }),
  }).then(r => r.json()).catch(() => null);
  const box = await until(() => events.events.find(e => e.event === 'approval')?.data);
  return { srv, box, result };
}

test('a notification for a different Omni instance cannot answer a new request in the same chat', async t => {
  const sessionId = crypto.randomUUID();
  const first = await pendingPermission(t, sessionId);
  const next = await pendingPermission(t, sessionId);
  const stale = await next.srv.post('/api/approvals/' + first.box.id, { sessionId, decision: 'deny' });
  assert.equal(stale.status, 404);
  assert.deepEqual((await next.srv.get('/api/approvals')).body.approvals, [next.box]);
});

test('invalid decisions leave the prompt available, and only one device can answer', async t => {
  const sessionId = crypto.randomUUID();
  const { srv, box, result } = await pendingPermission(t, sessionId);
  const url = '/api/approvals/' + box.id;
  assert.equal((await srv.post(url, { sessionId: crypto.randomUUID(), decision: 'allow' })).status, 404);
  for (const decision of [undefined, 'unknown', 'acceptEdits', 'always']) {
    assert.equal((await srv.post(url, { sessionId, decision })).status, 400);
  }
  assert.deepEqual((await srv.get('/api/approvals')).body.approvals, [box]);
  const replies = await Promise.all(['deny', 'allow'].map(decision => srv.post(url, { decision, sessionId })));
  assert.deepEqual(replies.map(r => r.status).sort(), [200, 404]);
  assert.equal((await result).hookSpecificOutput.decision.behavior, replies[0].status === 200 ? 'deny' : 'allow');
  assert.deepEqual((await srv.get('/api/approvals')).body.approvals, []);
});

// ---------- suggestions ----------

test('"Suggest my next message" is off until turned on, and new turns follow the setting', { timeout: 30000 }, async () => {
  // A stand-in for Claude Code that writes down what the SDK asks of it (its first message says whether to guess).
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-fake-claude-'));
  const log = path.join(dir, 'stdin.log');
  const bin = path.join(dir, 'claude');
  fs.writeFileSync(bin, `#!/bin/sh\nexec cat >> '${log}'\n`, { mode: 0o755 });
  const a = crypto.randomUUID(), b = crypto.randomUUID();
  const chat = (title) => ({ title, cwd: os.tmpdir(), createdAt: Date.now() });
  const srv = await startServer({ sessions: { [a]: chat('A'), [b]: chat('B') }, env: { OMNI_CLAUDE_BIN: bin } });
  const asked = async (n) => {
    const lines = await until(() => { try { const l = fs.readFileSync(log, 'utf8').split('\n').filter((x) => x.includes('"initialize"')); return l.length >= n && l; } catch { return false; } });
    return JSON.parse(lines[n - 1]).request.promptSuggestions;
  };
  try {
    assert.equal((await srv.get('/api/settings')).body.suggestions, false);
    assert.equal((await srv.post(`/api/sessions/${a}/send`, { text: 'hi' })).status, 200);
    assert.notEqual(await asked(1), true);
    assert.deepEqual((await srv.post('/api/settings', { suggestions: true })).body, { macPromptsAtMac: false, suggestions: true });
    assert.equal(JSON.parse(fs.readFileSync(path.join(srv.data, 'config.json'), 'utf8')).suggestions, true);
    assert.equal((await srv.post(`/api/sessions/${b}/send`, { text: 'hi' })).status, 200);
    assert.equal(await asked(2), true);
  } finally { await srv.stop(); fs.rmSync(dir, { recursive: true, force: true }); }
});

// ---------- the chat list ----------

test("a chat's project is its folder's name, as on main; By project uses repo and projectPath", { timeout: 30000 }, async () => {
  // A chat in this repo's ios folder: `project` is "ios" (the folder), `repo` is the repo.
  const cwd = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', 'ios');
  const repo = projectOf(cwd);
  const id = crypto.randomUUID(), other = crypto.randomUUID();
  const srv = await startServer({ sessions: { [id]: { title: 'In ios', cwd, createdAt: Date.now() }, [other]: { title: 'At the root', cwd: path.dirname(cwd), createdAt: Date.now() } } });
  try {
    const list = (await srv.get('/api/sessions')).body.sessions;
    const s = list.find((x) => x.id === id), t = list.find((x) => x.id === other);
    assert.equal(s.project, 'ios');
    assert.equal(s.repo, repo.name);
    assert.equal(s.projectPath, repo.path);
    assert.equal(t.project, path.basename(path.dirname(cwd)));
    assert.equal(t.repo, repo.name);
  } finally { await srv.stop(); }
});

test('two projects with the same name get their parent folder in repo, and project is left alone', () => {
  const list = [
    { project: 'app', repo: 'app', projectPath: '/a/x/app' },
    { project: 'src', repo: 'app', projectPath: '/a/y/app' },
    { project: 'web', repo: 'Website', projectPath: '/a/web' },
    { project: 'web', repo: 'web', projectPath: '/a/web' },
  ];
  nameProjects(list);
  assert.deepEqual(list.map((s) => [s.project, s.repo]), [['app', 'app (x)'], ['src', 'app (y)'], ['web', 'Website'], ['web', 'Website']]);
});

// ---------- Claude transcripts ----------

async function transcriptFixture(t) {
  const id = crypto.randomUUID(), cwd = '/Users/test/chat';
  const srv = await startServer({ sessions: { [id]: { title: 'Chat', cwd, createdAt: Date.now() } } });
  t.after(() => srv.stop());
  const dir = path.join(srv.home, '.claude', 'projects', '-Users-test-chat');
  fs.mkdirSync(dir, { recursive: true });
  return { srv, id, url: '/api/sessions/' + id, file: path.join(dir, id + '.jsonl') };
}

const jsonLine = (entry) => JSON.stringify(entry) + '\n';

test('partial UTF-8 and large image lines survive repeated reads, pagination and image lookup', async (t) => {
  const { srv, url, file } = await transcriptFixture(t);
  const prompt = Buffer.from(jsonLine({ type: 'user', uuid: 'q', message: { content: 'check 🖼️' } }));
  const split = prompt.indexOf('🖼') + 1;
  fs.writeFileSync(file, prompt.subarray(0, split));
  assert.equal((await srv.get(url)).body.total, 0);
  fs.appendFileSync(file, prompt.subarray(split));
  fs.appendFileSync(file, '{"type":"user",broken}\n\n');
  const data = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB' + 'A'.repeat(2 ** 21);
  const picture = jsonLine({ type: 'attachment', uuid: 'pic', attachment: {
    type: 'queued_command', commandMode: 'prompt',
    prompt: [{ type: 'image', source: { type: 'base64', media_type: 'image/png', data } }],
  } });
  fs.appendFileSync(file, picture.slice(0, -1));
  assert.deepEqual((await srv.get(url)).body.items.map(i => i.text), ['check 🖼️']);
  fs.appendFileSync(file, '\n');
  const { items, total, offset } = (await srv.get(url + '?limit=1')).body;
  assert.deepEqual([items.length, total, offset], [1, 2, 1]);
  const [ref] = items[0].imageRefs;
  assert.equal(ref.url, url + '/image/pic/0');
  const image = await fetch(srv.base + ref.url, { headers: { 'x-token': srv.token } });
  assert.equal(image.status, 200);
  assert.deepEqual(Buffer.from(await image.arrayBuffer()), Buffer.from(data, 'base64'));
});

test('replacing a transcript with one of equal size updates the open chat even if GET reads it first', async (t) => {
  const { srv, url, file, id } = await transcriptFixture(t);
  const line = (content) => jsonLine({ type: 'user', uuid: 'q', message: { content } });
  fs.writeFileSync(file, line('first'));
  const stream = await srv.listen(id);
  t.after(() => stream.close());
  assert.equal((await srv.get(url)).body.items[0].text, 'first');
  fs.writeFileSync(file + '.new', line('other'));
  fs.renameSync(file + '.new', file);
  assert.equal((await srv.get(url)).body.items[0].text, 'other');
  const change = await until(() => stream.events.find(e => e.event === 'transcript' && e.data.items.length), 3000);
  assert.equal(change.data.from, 0);
  assert.deepEqual(change.data.items.map(i => i.text), ['other']);
});

test('a running sub-agent starts its progress and history over after truncation', async (t) => {
  const { srv, url, file, id } = await transcriptFixture(t);
  srv.macChat(id, process.pid, 'busy');
  fs.writeFileSync(file, jsonLine({ type: 'assistant', uuid: 'a', message: { content: [
    { type: 'tool_use', id: 'call', name: 'Agent', input: { run_in_background: true } },
  ] } }) + jsonLine({ type: 'user', uuid: 'b', toolUseResult: { agentId: 'agent1', isAsync: true },
    message: { content: [{ type: 'tool_result', tool_use_id: 'call', content: 'Async agent launched' }] } }));
  const dir = path.join(file.slice(0, -6), 'subagents');
  fs.mkdirSync(dir, { recursive: true });
  const agentFile = path.join(dir, 'agent-agent1.jsonl');
  const tool = (name) => jsonLine({ type: 'assistant', uuid: name, isSidechain: true,
    message: { content: [{ type: 'tool_use', name, id: name, input: {} }] } });
  fs.writeFileSync(agentFile, tool('Read') + tool('Edit'));
  const progress = async () => {
    const [agent] = (await srv.get(url)).body.agents;
    return [agent.toolUses, agent.last];
  };
  const tools = async () => (await srv.get(url + '/agents/agent1')).body.items.map(i => i.name);
  assert.deepEqual(await progress(), [2, 'Edit']);
  assert.deepEqual(await tools(), ['Read', 'Edit']);
  fs.writeFileSync(agentFile, tool('Glob'));
  assert.deepEqual(await progress(), [1, 'Glob']);
  assert.deepEqual(await tools(), ['Glob']);
});

test('desktop refresh tracks edits, moves, and deletion without mixing accounts or losing Omni titles', async (t) => {
  const accounts = [{ dir: '~/.claude', appDir: '~/personal' }, { dir: '~/work-cli', appDir: '~/work', name: 'Work' }];
  const srv = await startServer({ config: { claudeAccounts: accounts } });
  t.after(() => srv.stop());
  const parent = crypto.randomUUID(), child = crypto.randomUUID();
  const folder = account => path.join(srv.home, account, 'claude-code-sessions', 'user', 'org');
  const record = (account, name, data) => {
    const file = path.join(folder(account), 'local_' + name + '.json');
    fs.mkdirSync(folder(account), { recursive: true });
    fs.writeFileSync(file, JSON.stringify({ sessionId: 'local_' + name, ...data }));
    return file;
  };
  const list = async () => new Map((await srv.get('/api/sessions?fresh=1')).body.sessions.map(s => [s.id, s]));
  const personal = record('personal', 'a', { cliSessionId: parent, title: 'Mine' });
  const work = record('work', 'a', { cliSessionId: parent, title: 'Work' });
  record('work', 'b', { cliSessionId: child, title: 'Fork', forkedFromSessionId: 'local_a' });
  let chats = await list();
  assert.equal(chats.get('claude-work:' + child).parentId, 'claude-work:' + parent);
  assert.equal(chats.get(parent).title, 'Mine');
  assert.equal(chats.get('claude-work:' + parent).title, 'Work');
  fs.writeFileSync(work + '.tmp', fs.readFileSync(work, 'utf8').replace('Work', 'Team'));
  fs.renameSync(work + '.tmp', work);
  fs.unlinkSync(personal);
  chats = await list();
  assert.equal(chats.has(parent), false);
  assert.equal(chats.get('claude-work:' + parent).title, 'Team');
  const route = '/api/sessions/' + encodeURIComponent('claude-work:' + parent) + '/rename';
  assert.equal((await srv.post(route, { title: 'From Omni' })).status, 200);
  fs.renameSync(work, path.join(folder('work'), 'local_moved.json'));
  assert.equal((await list()).get('claude-work:' + parent).title, 'From Omni');
  fs.writeFileSync(path.join(folder('work'), 'local_moved.json'), '{');
  assert.equal((await list()).get('claude-work:' + child).parentId, undefined);
});

test('overlapping status checks share one Claude invocation and a later check sees a changed login', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-status-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const bin = path.join(dir, 'claude'), log = path.join(dir, 'calls');
  fs.writeFileSync(bin, `#!/bin/sh
echo check >> "$STATUS_DIR/calls"
if [ -f "$STATUS_DIR/logout" ]; then
  echo '{"loggedIn":false,"authMethod":"none"}'
  exit 1
fi
sleep 0.2
echo '{"loggedIn":true,"authMethod":"test","loginExpiresAt":123}'
`, { mode: 0o700 });
  const srv = await startServer({ env: { OMNI_CLAUDE_BIN: bin, STATUS_DIR: dir } });
  t.after(() => srv.stop());
  const responses = await Promise.all([srv.get('/api/auth'), srv.get('/api/auth'), srv.get('/api/auth')]);
  for (const { body } of responses) {
    assert.equal(body.loggedIn, true);
    assert.equal(body.expiresAt, 123);
  }
  assert.equal(fs.readFileSync(log, 'utf8'), 'check\n');
  fs.writeFileSync(path.join(dir, 'logout'), '');
  const { body } = await srv.get('/api/auth');
  assert.equal(body.loggedIn, false);
  assert.equal(body.method, 'none');
});

test('paging back uses an exclusive item offset even while a live transcript grows or shrinks', async t => {
  const { srv, url, file } = await transcriptFixture(t);
  const message = n => jsonLine({ type: 'user', uuid: String(n), message: { content: 'Message ' + n } });
  fs.writeFileSync(file, [0, 1, 2, 3, 4].map(message).join(''));
  const page = async query => (await srv.get(url + '?limit=2' + query)).body;
  const recent = await page('');
  assert.deepEqual(recent.items.map(i => i.uuid), ['3', '4']);
  fs.appendFileSync(file, message(5));
  const earlier = await page('&before=' + recent.offset);
  assert.deepEqual([earlier.offset, earlier.total], [1, 6]);
  assert.deepEqual(earlier.items.map(i => i.uuid), ['1', '2']);
  assert.deepEqual((await page('&before=1')).items.map(i => i.uuid), ['0']);
  assert.deepEqual((await page('&before=0')).items, []);
  fs.writeFileSync(file, message(6));
  const replaced = await page('&before=3');
  assert.deepEqual([replaced.offset, replaced.total, replaced.items[0].uuid], [0, 1, '6']);
});
