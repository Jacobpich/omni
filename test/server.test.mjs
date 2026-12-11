// The server itself, run for real in a throwaway home folder (see server-helper.mjs).
import test from 'node:test';
import assert from 'node:assert/strict';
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
