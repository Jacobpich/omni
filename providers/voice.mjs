// Forge's voice line (Aster): a call from the phone, passed through this Mac.
// forge-voice listens on the Mac's Tailscale address (port 8794, WebSocket /call) and takes Forge's
// pairing token (~/.forge/ws-token) as a Bearer header. The phone opens /api/voice/forge here with its
// Omni key; we open /call with Forge's token and pass the bytes both ways untouched, so the call
// works exactly as it does from Forge's own app. Only Macs whose voice line answers offer the call.
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { HOME } from './common.mjs';

const FORGE_HOME = process.env.FORGE_HOME || path.join(HOME, '.forge');
const TOKEN_FILE = path.join(FORGE_HOME, 'ws-token');
// The same overrides forge-voice itself reads; its settings routes (/health) are on the call's port plus one.
const CALL_PORT = Number(process.env.FORGE_VOICE_PORT) || 8794;
const SETTINGS_PORT = Number(process.env.FORGE_VOICE_SETTINGS_PORT) || CALL_PORT + 1;
const CHECK_MS = 30_000;

/// Forge's token, read again for every check and call (a new token in Forge takes effect at once).
function forgeToken() {
  try { return fs.readFileSync(TOKEN_FILE, 'utf8').trim() || null; } catch { return null; }
}

function refuse(socket, status, error) {
  const body = JSON.stringify({ error });
  const text = { 401: 'Unauthorized', 404: 'Not Found', 502: 'Bad Gateway', 503: 'Service Unavailable' }[status] || 'Error';
  try {
    socket.end(`HTTP/1.1 ${status} ${text}\r\ncontent-type: application/json\r\ncontent-length: ${Buffer.byteLength(body)}\r\nconnection: close\r\n\r\n${body}`);
  } catch {}
}

export class ForgeVoice {
  /// `hosts()`: where forge-voice may be listening, in order (the Mac's Tailscale address first).
  constructor({ hosts }) {
    this.hosts = hosts;
    this.host = null;     // the address that last answered /health
    this.checked = { at: 0, ok: false };
    this.checking = null;
    this.calls = 0;
  }

  /// True when the voice line answers GET /health with Forge's token. Asked at most every 30 s.
  async available() {
    if (Date.now() - this.checked.at < CHECK_MS) return this.checked.ok;
    if (!this.checking) {
      this.checking = this.check().then((ok) => { this.checked = { at: Date.now(), ok }; this.checking = null; return ok; });
    }
    return this.checking;
  }

  async check() {
    const token = forgeToken();
    if (!token) return false;
    for (const host of this.hosts()) {
      if (await this.healthy(host, token)) { this.host = host; return true; }
    }
    return false;
  }

  healthy(host, token) {
    return new Promise((resolve) => {
      const req = http.get({ host, port: SETTINGS_PORT, path: '/health', headers: { authorization: `Bearer ${token}` }, timeout: 2000 }, (res) => {
        res.resume();
        resolve(res.statusCode >= 200 && res.statusCode < 300);
      });
      req.on('timeout', () => req.destroy());
      req.on('error', () => resolve(false));
    });
  }

  /// Passes an upgraded request from the phone through to forge-voice's /call.
  async relay(req, socket, head) {
    const token = forgeToken();
    if (!token) return refuse(socket, 503, "Forge's voice line isn't set up on this Mac.");
    if (!this.host && !(await this.available())) return refuse(socket, 503, "Forge's voice line isn't answering on this Mac.");
    const host = this.host;
    const from = req.socket.remoteAddress || 'a phone';
    const headers = {
      host: `${host}:${CALL_PORT}`,
      connection: 'Upgrade',
      upgrade: 'websocket',
      'sec-websocket-key': req.headers['sec-websocket-key'] || '',
      'sec-websocket-version': req.headers['sec-websocket-version'] || '13',
      authorization: `Bearer ${token}`,
    };
    for (const h of ['sec-websocket-extensions', 'sec-websocket-protocol', 'user-agent']) if (req.headers[h]) headers[h] = req.headers[h];
    const up = http.request({ host, port: CALL_PORT, path: '/call', method: 'GET', headers, timeout: 10_000 });
    let done = false;
    // The phone gave up before forge-voice answered.
    socket.on('close', () => { if (!done) { done = true; up.destroy(); } });
    up.on('timeout', () => up.destroy(new Error('timed out')));
    up.on('error', (e) => {
      if (done) return;
      done = true;
      console.log(`voice: couldn't reach Forge's voice line for ${from}: ${e.code || e.message}`);
      this.checked.at = 0;   // ask /health again next time
      refuse(socket, 502, "Couldn't reach Forge's voice line on this Mac.");
    });
    up.on('response', (res) => {
      // forge-voice turned the call down (most likely a token it doesn't take).
      done = true;
      res.resume();
      console.log(`voice: Forge's voice line refused a call from ${from} (${res.statusCode})`);
      refuse(socket, 502, `Forge's voice line refused the call (${res.statusCode}).`);
    });
    up.on('upgrade', (res, line, lineHead) => {
      done = true;
      // Its 101 goes back to the phone as it came, then the bytes flow both ways.
      const lines = [`HTTP/1.1 ${res.statusCode} ${res.statusMessage || 'Switching Protocols'}`];
      for (let i = 0; i < res.rawHeaders.length; i += 2) lines.push(`${res.rawHeaders[i]}: ${res.rawHeaders[i + 1]}`);
      socket.write(lines.join('\r\n') + '\r\n\r\n');
      if (lineHead?.length) socket.write(lineHead);
      if (head?.length) line.write(head);
      for (const s of [socket, line]) { s.setNoDelay(true); s.setTimeout(0); s.setKeepAlive(true, 10_000); }
      const started = Date.now();
      this.calls++;
      console.log(`voice: call from ${from} put through to Forge's voice line`);
      let closed = false;
      const close = () => {
        if (closed) return;
        closed = true;
        this.calls--;
        socket.destroy(); line.destroy();
        console.log(`voice: call from ${from} ended after ${Math.round((Date.now() - started) / 1000)} s`);
      };
      line.on('error', close); line.on('close', close);
      socket.on('error', close); socket.on('close', close);
      line.pipe(socket); socket.pipe(line);
    });
    up.end();
  }
}

export { refuse as refuseUpgrade };
