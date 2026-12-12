// The server side of a WebSocket (RFC 6455): just what the terminal needs, so Omni adds no npm package.
// Text and binary messages, fragments, ping and pong, and the closing handshake. No extensions: compression
// is never offered, so frames from the client must not use it.
import crypto from 'node:crypto';
import { EventEmitter } from 'node:events';

const GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const PING_MS = 25_000;
// Nothing heard (not even a pong) for this long: the other end is gone.
const SILENT_MS = 75_000;

/// Accepts an upgrade request as a WebSocket. Returns the connection, or null when the request isn't a
/// WebSocket handshake (it's turned down with 400).
export function acceptWebSocket(req, socket, head, { maxMessage = 1 << 20 } = {}) {
  const key = String(req.headers['sec-websocket-key'] || '');
  if (String(req.headers.upgrade || '').toLowerCase() !== 'websocket' || !/^[A-Za-z0-9+/]{22}==$/.test(key)
      || String(req.headers['sec-websocket-version'] || '') !== '13') {
    try { socket.end('HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-length: 0\r\n\r\n'); } catch {}
    return null;
  }
  const accept = crypto.createHash('sha1').update(key + GUID).digest('base64');
  socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  const ws = new WebSocketConnection(socket, maxMessage);
  if (head?.length) ws.feed(head);
  return ws;
}

/// Events: 'message' (data: Buffer, binary: boolean), 'close' (once, however it ends), 'drain'.
export class WebSocketConnection extends EventEmitter {
  constructor(socket, maxMessage) {
    super();
    this.socket = socket;
    this.max = maxMessage;
    this.buf = Buffer.alloc(0);
    this.parts = [];
    this.partsLength = 0;
    this.partsOp = 0;
    this.closed = false;
    this.heard = Date.now();
    socket.setNoDelay(true);
    socket.setTimeout(0);
    socket.setKeepAlive(true, 10_000);
    socket.on('data', (d) => this.feed(d));
    socket.on('drain', () => this.emit('drain'));
    socket.on('close', () => this.finish());
    socket.on('error', () => this.finish());
    this.pinger = setInterval(() => {
      if (Date.now() - this.heard > SILENT_MS) return this.destroy();
      this.frame(0x9, Buffer.alloc(0));
    }, PING_MS);
    this.pinger.unref?.();
  }

  /// Bytes written but not yet sent on to the network.
  get buffered() { return this.socket.writableLength; }

  send(data) {
    if (this.closed) return;
    if (typeof data === 'string') this.frame(0x1, Buffer.from(data));
    else this.frame(0x2, data);
  }

  sendJSON(obj) { this.send(JSON.stringify(obj)); }

  /// Starts the closing handshake; the socket ends once the other side answers (or after a second).
  close(code = 1000, reason = '') {
    if (this.closed || this.closing) return;
    this.closing = true;
    const r = Buffer.from(String(reason).slice(0, 120));
    const payload = Buffer.alloc(2 + r.length);
    payload.writeUInt16BE(code, 0);
    r.copy(payload, 2);
    this.frame(0x8, payload);
    setTimeout(() => this.destroy(), 1000).unref?.();
  }

  destroy() {
    try { this.socket.destroy(); } catch {}
    this.finish();
  }

  finish() {
    if (this.closed) return;
    this.closed = true;
    clearInterval(this.pinger);
    this.emit('close');
  }

  frame(op, payload) {
    if (this.closed || this.socket.destroyed) return;
    const n = payload.length;
    let head;
    if (n < 126) { head = Buffer.from([0x80 | op, n]); }
    else if (n < 65536) { head = Buffer.alloc(4); head[0] = 0x80 | op; head[1] = 126; head.writeUInt16BE(n, 2); }
    else { head = Buffer.alloc(10); head[0] = 0x80 | op; head[1] = 127; head.writeBigUInt64BE(BigInt(n), 2); }
    this.socket.cork();
    this.socket.write(head);
    if (n) this.socket.write(payload);
    this.socket.uncork();
  }

  /// A protocol error from the other side: say so and hang up.
  fail(code) {
    this.close(code, code === 1009 ? 'message too big' : 'protocol error');
    this.buf = Buffer.alloc(0);
    this.failed = true;
  }

  feed(d) {
    if (this.closed || this.failed) return;
    this.heard = Date.now();
    this.buf = this.buf.length ? Buffer.concat([this.buf, d]) : d;
    while (this.buf.length >= 2 && !this.failed) {
      const b0 = this.buf[0], b1 = this.buf[1];
      const fin = (b0 & 0x80) !== 0, op = b0 & 0x0f;
      if (b0 & 0x70) return this.fail(1002);            // no extensions were agreed
      if (!(b1 & 0x80)) return this.fail(1002);         // a client's frames are always masked
      let len = b1 & 0x7f, at = 2;
      if (len === 126) {
        if (this.buf.length < 4) return;
        len = this.buf.readUInt16BE(2); at = 4;
      } else if (len === 127) {
        if (this.buf.length < 10) return;
        const big = this.buf.readBigUInt64BE(2);
        if (big > BigInt(this.max)) return this.fail(1009);
        len = Number(big); at = 10;
      }
      if (len > this.max) return this.fail(1009);
      if (this.buf.length < at + 4 + len) return;
      const mask = this.buf.subarray(at, at + 4);
      const payload = Buffer.from(this.buf.subarray(at + 4, at + 4 + len));
      for (let i = 0; i < len; i++) payload[i] ^= mask[i & 3];
      this.buf = this.buf.subarray(at + 4 + len);

      if (op >= 0x8) {
        if (!fin || len > 125) return this.fail(1002);
        if (op === 0x8) {
          // Their goodbye: answer it (unless this side started it) and hang up.
          if (!this.closing) { this.closing = true; this.frame(0x8, payload.subarray(0, 2)); }
          this.socket.end();
          this.finish();
          return;
        }
        if (op === 0x9) this.frame(0xA, payload);
        else if (op !== 0xA) return this.fail(1002);
        continue;
      }
      if (op === 0x0) { if (!this.partsOp) return this.fail(1002); }
      else if (op === 0x1 || op === 0x2) { if (this.partsOp) return this.fail(1002); this.partsOp = op; }
      else return this.fail(1002);
      this.parts.push(payload);
      this.partsLength += len;
      if (this.partsLength > this.max) return this.fail(1009);
      if (!fin) continue;
      const data = this.parts.length === 1 ? this.parts[0] : Buffer.concat(this.parts);
      const binary = this.partsOp === 0x2;
      this.parts = []; this.partsLength = 0; this.partsOp = 0;
      try { this.emit('message', data, binary); } catch {}
    }
  }
}
