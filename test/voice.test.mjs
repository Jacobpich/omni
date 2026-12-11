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
let healthAsks = 0;
const settings = http.createServer((req, res) => {
  if (req.url === '/health') healthAsks++;
  res.writeHead(req.headers.authorization === 'Bearer right' ? 200 : 401, { 'content-type': 'application/json' });
  res.end('{}');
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
  assert.deepEqual(text, { role: 'user', content: 'Hello', at: Date.parse('2026-12-11T20:00:00Z') });
  const job = asterToMessage({ id: '5', kind: 'job', from: 'aster', date: '2026-12-11T20:00:00Z', text: 'Found it', job: { task: 'Look', state: 'done' } });
  assert.equal(job.content, '⚙️ **Job** (done): Look\nFound it');
});
