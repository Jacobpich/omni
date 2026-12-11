// Forge's voice line (Aster): calls from the phone, and Aster's conversation, both passed through this Mac.
// forge-voice takes Forge's pairing token (~/.forge/ws-token) as a Bearer header on two ports: calls on its
// WebSocket /call (8794), and its settings and conversation routes on the next port (8795).
// It listens on one address, which depends on the Mac: the Tailscale address (Forge's own setup), 127.0.0.1,
// or FORGE_BIND_HOST. `ForgeVoiceLine` finds where it answers and remembers it; `ForgeVoice` passes a call
// from the phone through to it untouched, so the call works exactly as it does from Forge's own app.
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { HOME } from './common.mjs';

const FORGE_HOME = process.env.FORGE_HOME || path.join(HOME, '.forge');
// A host that answered is trusted this long before it's asked again.
const FOUND_MS = 30_000;
// Nothing answered: ask again this soon (forge-voice is back a few seconds after a restart).
const DOWN_MS = 5_000;

/// Forge's token, read again for every check and call (a new token in Forge takes effect at once).
export function forgeToken() {
  try { return fs.readFileSync(path.join(FORGE_HOME, 'ws-token'), 'utf8').trim() || null; } catch { return null; }
}

/// Where forge-voice was told to listen: our environment first, then Forge's services/service.env (where a Mac has one).
function forgeSettings() {
  const env = {};
  try {
    for (const line of fs.readFileSync(path.join(FORGE_HOME, 'services', 'service.env'), 'utf8').split('\n')) {
      const m = line.match(/^\s*(?:export\s+)?([A-Z_]+)=(.*)$/); if (m) env[m[1]] = m[2].trim().replace(/^["']|["']$/g, '');
    }
  } catch {}
  const pick = (k) => process.env[k] || env[k] || '';
  const callPort = Number(pick('FORGE_VOICE_PORT')) || 8794;
  const settingsPort = Number(pick('FORGE_VOICE_SETTINGS_PORT')) || callPort + 1;
  return { hosts: [pick('FORGE_BIND_HOST'), pick('FORGE_HOST')], callPort, settingsPort };
}

const hostPart = (h) => (h.includes(':') ? `[${h}]` : h);

/// Where Forge's voice line answers on this Mac. Every address it might be on is tried in turn: `forgeVoiceHost`
/// from config.json, FORGE_BIND_HOST or FORGE_HOST, the Mac's Tailscale address, then 127.0.0.1. The one that
/// answers GET /health is kept, so later asks don't wait on the others.
export class ForgeVoiceLine {
  /// `configHost()`: config.json's `forgeVoiceHost`, if any. `tailscaleIP()`: this Mac's Tailscale address.
  constructor({ configHost = () => null, tailscaleIP = () => null } = {}) {
    this.configHost = configHost;
    // Asked at most once a minute: without a Tailscale interface it may ask the Tailscale CLI, which can be slow.
    let ts = { at: 0, ip: null };
    this.tailscaleIP = () => {
      if (Date.now() - ts.at > 60_000) ts = { at: Date.now(), ip: tailscaleIP() };
      return ts.ip;
    };
    this.found = null;     // { at, host, callPort, settingsPort }
    this.downAt = 0;       // when nothing last answered
    this.problem = null;   // 'setup' (no token), 'token' (refused it) or 'down'
    this.checking = null;
  }

  token() { return forgeToken(); }

  candidates(settings = forgeSettings()) {
    const all = [this.configHost(), ...settings.hosts, this.tailscaleIP(), '127.0.0.1'];
    // A wildcard bind is reached on 127.0.0.1, which comes last anyway.
    return all.filter((h, i) => h && !['0.0.0.0', '::', '*'].includes(h) && all.indexOf(h) === i);
  }

  /// `{ host, base, callPort, settingsPort, token }` for the voice line, or null when it isn't answering (see `problemText`).
  async find() {
    const now = Date.now();
    if (this.found && now - this.found.at < FOUND_MS) return this.endpoint(this.found);
    if (!this.found && now - this.downAt < DOWN_MS) return null;
    if (!this.checking) this.checking = this.locate().finally(() => { this.checking = null; });
    return this.checking;
  }

  /// A request to the voice line failed: look for it again next time.
  lost() {
    this.found = null;
    this.downAt = 0;
  }

  /// Why the voice line can't be used, in words for the phone.
  problemText() {
    if (this.problem === 'setup') return "Forge isn't set up on this Mac";
    if (this.problem === 'token') return "Forge's voice line didn't take Forge's token";
    return "Aster's voice line isn't running on the Mac";
  }

  endpoint(f) {
    const token = this.token();
    if (!token) return null;
    return { host: f.host, base: `http://${hostPart(f.host)}:${f.settingsPort}`, callPort: f.callPort, settingsPort: f.settingsPort, token };
  }

  async locate() {
    const token = this.token();
    if (!token) {
      this.found = null; this.downAt = Date.now(); this.problem = 'setup';
      return null;
    }
    const settings = forgeSettings();
    const hosts = this.candidates(settings);
    // The address that answered last time is asked first.
    const last = this.found?.host;
    if (last && hosts.includes(last)) hosts.sort((a, b) => (b === last) - (a === last));
    let refused = false;
    for (const host of hosts) {
      const status = await health(host, settings.settingsPort, token);
      if (status >= 200 && status < 300) {
        this.found = { at: Date.now(), host, callPort: settings.callPort, settingsPort: settings.settingsPort };
        this.problem = null;
        return this.endpoint(this.found);
      }
      if (status === 401 || status === 403) refused = true;
    }
    this.found = null;
    this.downAt = Date.now();
    this.problem = refused ? 'token' : 'down';
    return null;
  }
}

/// GET /health's status, or 0 when nothing answered.
function health(host, port, token) {
  return new Promise((resolve) => {
    const req = http.get({ host, port, path: '/health', headers: { authorization: `Bearer ${token}` }, timeout: 2000 }, (res) => {
      res.resume();
      resolve(res.statusCode || 0);
    });
    req.on('timeout', () => req.destroy());
    req.on('error', () => resolve(0));
  });
}

/// Turns a WebSocket upgrade down. The reason also goes in `x-omni-error`: the phone can't read the body of a
/// refused WebSocket, but it can read the headers, so the call screen shows what really went wrong.
function refuse(socket, status, error) {
  const body = JSON.stringify({ error });
  const text = { 400: 'Bad Request', 401: 'Unauthorized', 404: 'Not Found', 502: 'Bad Gateway', 503: 'Service Unavailable' }[status] || 'Error';
  const header = String(error).replace(/[^\x20-\x7e]/g, '?');
  try {
    socket.end(`HTTP/1.1 ${status} ${text}\r\ncontent-type: application/json\r\nx-omni-error: ${header}\r\ncontent-length: ${Buffer.byteLength(body)}\r\nconnection: close\r\n\r\n${body}`);
  } catch {}
}

export class ForgeVoice {
  /// `line`: the ForgeVoiceLine that finds forge-voice on this Mac.
  constructor({ line }) {
    this.line = line;
    this.calls = 0;
  }

  /// True when the voice line answers.
  async available() {
    return !!(await this.line.find());
  }

  /// Passes an upgraded request from the phone through to forge-voice's /call.
  async relay(req, socket, head) {
    const from = req.socket.remoteAddress || 'a phone';
    const where = await this.line.find();
    if (!where) {
      console.log(`voice: no call for ${from}: ${this.line.problemText()}`);
      return refuse(socket, 503, `${this.line.problemText()}.`);
    }
    const { host, callPort, token } = where;
    const headers = {
      host: `${hostPart(host)}:${callPort}`,
      connection: 'Upgrade',
      upgrade: 'websocket',
      'sec-websocket-key': req.headers['sec-websocket-key'] || '',
      'sec-websocket-version': req.headers['sec-websocket-version'] || '13',
      authorization: `Bearer ${token}`,
    };
    for (const h of ['sec-websocket-extensions', 'sec-websocket-protocol', 'user-agent']) if (req.headers[h]) headers[h] = req.headers[h];
    const up = http.request({ host, port: callPort, path: '/call', method: 'GET', headers, timeout: 10_000 });
    let done = false;
    // The phone gave up before forge-voice answered.
    socket.on('close', () => { if (!done) { done = true; up.destroy(); } });
    up.on('timeout', () => up.destroy(new Error('timed out')));
    up.on('error', (e) => {
      if (done) return;
      done = true;
      console.log(`voice: couldn't reach Forge's voice line for ${from}: ${e.code || e.message}`);
      this.line.lost();   // look for it again next time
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
