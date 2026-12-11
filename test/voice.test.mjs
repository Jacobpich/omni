// Forge's voice line: finding where forge-voice listens (shared by calls and Assistants › Aster),
// and how Aster's conversation shows on the phone.
// Run with `npm test` (Node's own test runner; nothing to install).
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';

// voice.mjs reads FORGE_HOME when it loads: point it at a scratch Forge before importing it.
const home = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-voice-test-'));
fs.mkdirSync(path.join(home, 'services'));
process.env.FORGE_HOME = home;
for (const k of ['FORGE_BIND_HOST', 'FORGE_HOST', 'FORGE_VOICE_PORT', 'FORGE_VOICE_SETTINGS_PORT']) delete process.env[k];
const { ForgeVoiceLine, refuseUpgrade } = await import('../providers/voice.mjs');
const { Assistants, asterToMessage } = await import('../providers/assistants.mjs');

const setToken = (t) => (t == null ? fs.rmSync(path.join(home, 'ws-token'), { force: true }) : fs.writeFileSync(path.join(home, 'ws-token'), t + '\n'));

// A stand-in for forge-voice's settings port on 127.0.0.1 only, taking the token "right".
// It also hands out a conversation (`conversationPage`) on /conversation, as forge-voice does.
let healthAsks = 0;
let conversationPage = { messages: [], revision: 0 };
const settings = http.createServer((req, res) => {
  if (req.url === '/health') healthAsks++;
  const ok = req.headers.authorization === 'Bearer right';
  res.writeHead(ok ? 200 : 401, { 'content-type': 'application/json' });
  res.end(ok && req.url.startsWith('/conversation') ? JSON.stringify(conversationPage) : '{}');
});
await new Promise((r) => settings.listen(0, '127.0.0.1', r));
const port = settings.address().port;
process.env.FORGE_VOICE_SETTINGS_PORT = String(port);
test.after(() => { settings.close(); fs.rmSync(home, { recursive: true, force: true }); });

test('addresses are tried in order: config, Forge settings, Tailscale, then 127.0.0.1', () => {
  fs.writeFileSync(path.join(home, 'services', 'service.env'), 'FORGE_BIND_HOST=10.1.2.3\nFORGE_HOST="127.0.0.1"\n');
  try {
    const line = new ForgeVoiceLine({ configHost: () => 'my-mac', tailscaleIP: () => '100.64.0.9' });
    assert.deepEqual(line.candidates(), ['my-mac', '10.1.2.3', '127.0.0.1', '100.64.0.9']);
    const plain = new ForgeVoiceLine({ tailscaleIP: () => '100.64.0.9' });
    fs.writeFileSync(path.join(home, 'services', 'service.env'), 'FORGE_BIND_HOST=0.0.0.0\n');
    assert.deepEqual(plain.candidates(), ['100.64.0.9', '127.0.0.1']);
  } finally {
    fs.rmSync(path.join(home, 'services', 'service.env'), { force: true });
  }
});

test("finds the voice line where it answers, and remembers it", async () => {
  setToken('right');
  // The "Tailscale address" here is ::1, where nothing listens: it's skipped for 127.0.0.1.
  const line = new ForgeVoiceLine({ tailscaleIP: () => '::1' });
  const e = await line.find();
  assert.equal(e.host, '127.0.0.1');
  assert.equal(e.base, `http://127.0.0.1:${port}`);
  assert.equal(e.settingsPort, port);
  assert.equal(e.callPort, 8794);
  assert.equal(e.token, 'right');
  const asked = healthAsks;
  assert.equal((await line.find()).host, '127.0.0.1');
  assert.equal(healthAsks, asked, 'the second ask comes from the cache');
  line.lost();
  assert.equal((await line.find()).host, '127.0.0.1');
  assert.equal(healthAsks, asked + 1, 'after lost() it asks again');
});

test('says why when the voice line can not be used', async () => {
  setToken('wrong');
  const refused = new ForgeVoiceLine({ tailscaleIP: () => null });
  assert.equal(await refused.find(), null);
  assert.match(refused.problemText(), /token/);

  setToken(null);
  const missing = new ForgeVoiceLine({ tailscaleIP: () => null });
  assert.equal(await missing.find(), null);
  assert.equal(missing.problemText(), "Forge isn't set up on this Mac");
  setToken('right');
});

test('Aster is ready and can be called while her voice line answers', async () => {
  setToken('right');
  const data = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-assistants-test-'));
  try {
    const assistants = new Assistants({ dataDir: data, voiceLine: new ForgeVoiceLine({ tailscaleIP: () => null }) });
    const aster = (await assistants.summary()).find((a) => a.kind === 'aster');
    assert.equal(aster.status, 'ready');
    assert.equal(aster.voice, true);
    assert.equal(aster.error, null);
  } finally {
    fs.rmSync(data, { recursive: true, force: true });
  }
});

test("a refused call says why in a header the phone can read", () => {
  let sent = '';
  refuseUpgrade({ end: (s) => { sent = s; } }, 503, "Aster's voice line isn't running on the Mac.");
  assert.match(sent, /^HTTP\/1\.1 503 Service Unavailable\r\n/);
  assert.match(sent, /\r\nx-omni-error: Aster's voice line isn't running on the Mac\.\r\n/);
});

test("Aster's calls and jobs read as chat", () => {
  const call = asterToMessage({
    id: '1', kind: 'call', from: 'aster', date: '2026-12-11T20:00:00Z', text: '',
    call: { ended: '2026-12-11T20:04:10Z', lines: [{ from: 'aster', text: 'Aster here.' }, { from: 'owner', text: 'Hi' }] },
  });
  assert.equal(call.role, 'assistant');
  assert.equal(call.content, '📞 **Call · 4 min**\n**Aster:** Aster here.\n**You:** Hi');
  const going = asterToMessage({ id: '2', kind: 'call', from: 'aster', date: '2026-12-11T20:00:00Z', text: '', call: { lines: [] } });
  assert.equal(going.content, '📞 **Call · now**');
  const short = asterToMessage({ id: '3', kind: 'call', from: 'aster', date: '2026-12-11T20:00:00Z', text: '', call: { ended: '2026-12-11T20:00:02Z', lines: [] } });
  assert.equal(short.content, '📞 **Call · 2 sec**');
  const text = asterToMessage({ id: '4', kind: 'text', from: 'owner', date: '2026-12-11T20:00:00Z', text: 'Hello' });
  assert.deepEqual(text, { role: 'user', content: 'Hello', at: Date.parse('2026-12-11T20:00:00Z'), id: '4', kind: 'text' });
  const job = asterToMessage({ id: '5', kind: 'job', from: 'aster', date: '2026-12-11T20:00:00Z', text: 'Found it', job: { task: 'Look', state: 'done' } });
  assert.equal(job.content, '⚙️ **Job** (done): Look\nFound it');
});

test("Aster's calls also come as data: when, how long, and each turn", () => {
  const m = asterToMessage({
    id: 'C1', kind: 'call', from: 'owner', date: '2026-12-11T18:56:32.623Z', text: '',
    call: {
      ended: '2026-12-11T18:57:23.623Z',
      lines: [{ from: 'aster', text: 'Aster here. What can I tell you?' }, { from: 'owner', text: ' Can you check on my account? ' }, { from: 'aster', text: '   ' }],
    },
  });
  // The text version stays for apps that only read `content`.
  assert.equal(m.content, '📞 **Call · 51 sec**\n**Aster:** Aster here. What can I tell you?\n**You:** Can you check on my account?');
  assert.equal(m.role, 'assistant');
  assert.equal(m.id, 'C1');
  assert.equal(m.kind, 'call');
  assert.deepEqual(m.call, {
    id: 'C1',
    start: Date.parse('2026-12-11T18:56:32.623Z'),
    end: Date.parse('2026-12-11T18:57:23.623Z'),
    seconds: 51,
    title: 'Call · 51 sec',
    turns: [{ speaker: 'aster', text: 'Aster here. What can I tell you?' }, { speaker: 'you', text: 'Can you check on my account?' }],
    tools: [],
  });
  // It survives the trip to the phone as JSON.
  assert.deepEqual(JSON.parse(JSON.stringify(m)).call, m.call);
});

test("a call that's going has no end or length yet", () => {
  const m = asterToMessage({ id: 'C2', kind: 'call', from: 'owner', date: '2026-12-11T20:00:00Z', text: '', call: { lines: [{ from: 'aster', text: 'Hi' }] } });
  assert.equal(m.call.end, null);
  assert.equal(m.call.seconds, null);
  assert.equal(m.call.title, 'Call · now');
  assert.equal(m.call.start, Date.parse('2026-12-11T20:00:00Z'));
  const long = asterToMessage({ id: 'C3', kind: 'call', from: 'owner', date: '2026-12-11T20:00:00Z', text: '', call: { ended: '2026-12-11T21:05:00Z' } });
  assert.equal(long.call.title, 'Call · 1 hr 5 min');
  assert.equal(long.call.seconds, 3900);
  assert.deepEqual(long.call.turns, []);
});

test('the steps Aster took come along, in the states the phone knows', () => {
  const tools = [
    { id: 't1', source: 'aster', title: 'Searched the web', detail: 'OpenAI models', state: 'done' },
    { id: 't2', source: 'job', title: 'Opened ChatGPT', state: 'failed' },
    { id: 't3', source: 'aster', title: 'Something new', state: 'paused' },
    { source: 'mystery', title: 'Git status', state: 'needsYes' },
    { id: 't5', title: '', state: 'done' },
  ];
  const call = asterToMessage({ id: 'C4', kind: 'call', from: 'owner', date: '2026-12-11T20:00:00Z', text: '', tools, call: { ended: '2026-12-11T20:01:00Z', lines: [] } });
  assert.deepEqual(call.call.tools, [
    { id: 't1', title: 'Searched the web', detail: 'OpenAI models', state: 'done', source: 'aster' },
    { id: 't2', title: 'Opened ChatGPT', state: 'failed', source: 'job' },
    { id: 'step-3', title: 'Git status', state: 'needsYes', source: 'aster' },
  ]);
  const reply = asterToMessage({ id: 'T1', kind: 'text', from: 'aster', date: '2026-12-11T20:00:00Z', text: 'Done.', tools: tools.slice(0, 1) });
  assert.deepEqual(reply.tools, [{ id: 't1', title: 'Searched the web', detail: 'OpenAI models', state: 'done', source: 'aster' }]);
  const plain = asterToMessage({ id: 'T2', kind: 'text', from: 'aster', date: '2026-12-11T20:00:00Z', text: 'Hi' });
  assert.equal('tools' in plain, false, 'no steps, no list');
  const job = asterToMessage({ id: 'J1', kind: 'job', from: 'aster', date: '2026-12-11T20:00:00Z', text: '', job: { task: 'Look', state: 'running' }, tools: tools.slice(1, 2) });
  assert.equal(job.kind, 'job');
  assert.deepEqual(job.tools, [{ id: 't2', title: 'Opened ChatGPT', state: 'failed', source: 'job' }]);
});

test("Aster's history keeps texts and calls in order, each saying what it is", async () => {
  setToken('right');
  conversationPage = {
    revision: 3,
    messages: [
      { id: 'A', kind: 'text', from: 'aster', date: '2026-12-11T17:54:00Z', text: 'Jonathan Rivera · Work email' },
      { id: 'B', kind: 'call', from: 'owner', date: '2026-12-11T18:56:00Z', text: '', call: { ended: '2026-12-11T18:56:51Z', lines: [{ from: 'aster', text: 'Aster here.' }] } },
      { id: 'C', kind: 'text', from: 'owner', date: '2026-12-11T20:20:00Z', text: 'Quick test' },
      { id: 'D', kind: 'text', from: 'aster', date: '2026-12-11T20:20:05Z', text: '' },
    ],
  };
  const data = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-assistants-test-'));
  try {
    const assistants = new Assistants({ dataDir: data, voiceLine: new ForgeVoiceLine({ tailscaleIP: () => null }) });
    const history = await assistants.history('aster');
    assert.deepEqual(history.map(m => [m.id, m.kind, m.role]), [['A', 'text', 'assistant'], ['B', 'call', 'assistant'], ['C', 'text', 'user']]);
    assert.equal(history[1].call.title, 'Call · 51 sec');
    assert.deepEqual(history[1].call.turns, [{ speaker: 'aster', text: 'Aster here.' }]);
    assert.equal(history[1].content, '📞 **Call · 51 sec**\n**Aster:** Aster here.');
  } finally {
    conversationPage = { messages: [], revision: 0 };
    fs.rmSync(data, { recursive: true, force: true });
  }
});
