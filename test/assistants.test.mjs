// A chat assistant's reply is finished and kept on the Mac even when the phone leaves its page, and Stop stops it.
import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { startServer } from './server-helper.mjs';

/** A chat endpoint that writes "one two three four five ", a word every 150 ms. */
function endpoint() {
  const state = { aborted: 0 };
  const s = http.createServer((req, res) => {
    if (req.url.endsWith('/models')) { res.setHeader('content-type', 'application/json'); return res.end(JSON.stringify({ data: [{ id: 'm' }] })); }
    // Other tests look through this Mac's ports for web pages; only a question gets an answer.
    if (req.method !== 'POST') { res.statusCode = 404; return res.end(); }
    req.resume();
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    const words = ['one ', 'two ', 'three ', 'four ', 'five '];
    const t = setInterval(() => {
      const w = words.shift();
      if (w) return res.write(`data: ${JSON.stringify({ choices: [{ delta: { content: w } }] })}\n\n`);
      clearInterval(t); res.end('data: [DONE]\n\n');
    }, 150);
    res.on('close', () => { clearInterval(t); if (!res.writableFinished) state.aborted++; });
  });
  return new Promise((r) => s.listen(0, '127.0.0.1', () => r({ state, base: `http://127.0.0.1:${s.address().port}/v1`, close: () => { s.closeAllConnections(); s.close(); } })));
}
const wait = (ms) => new Promise((r) => setTimeout(r, ms));

test('a reply outlives the page it was asked from, and can be stopped', async () => {
  const ep = await endpoint();
  const srv = await startServer();
  try {
    const { body: { id } } = await srv.post('/api/assistants', { name: 'Tester', kind: 'chat', base: ep.base });
    const ask = (signal) => fetch(`${srv.base}/api/assistants/${id}/chat`, { method: 'POST', signal, headers: { 'x-token': srv.token, 'content-type': 'application/json' }, body: JSON.stringify({ text: 'hi' }) });
    const history = async () => (await srv.get(`/api/assistants/${id}/history`)).body;

    // Leave after the first word: the Mac says it's still answering, then keeps the whole reply.
    const ctl = new AbortController();
    const res = await ask(ctl.signal);
    await res.body.getReader().read();
    ctl.abort();
    await wait(200);
    const during = await history();
    assert.equal(during.messages.length, 1);
    assert.match(during.answering, /^one /);
    // A second message waits its turn rather than mixing into this one.
    assert.equal((await ask()).status, 400);
    await wait(1200);
    const after = await history();
    assert.equal(after.answering, null);
    assert.deepEqual(after.messages.map((m) => [m.role, m.content]), [['user', 'hi'], ['assistant', 'one two three four five ']]);
    assert.equal(ep.state.aborted, 0);

    // Stop ends it at once and keeps what was written.
    const again = await ask();
    await wait(350);
    assert.deepEqual((await srv.post(`/api/assistants/${id}/stop`)).body, { stopped: true });
    await again.text();
    const stopped = await history();
    assert.equal(stopped.answering, null);
    assert.equal(stopped.messages.length, 4);
    assert.ok(stopped.messages[3].content.length < 'one two three four five '.length);
    assert.equal(ep.state.aborted, 1);

    // Starting over drops a reply that's still coming.
    const third = await ask();
    await wait(200);
    await srv.post(`/api/assistants/${id}/reset`);
    await third.text();
    assert.deepEqual((await history()).messages, []);
  } finally { await srv.stop(); ep.close(); }
});
