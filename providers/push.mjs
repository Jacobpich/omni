// Phone notifications through Apple Push (APNs): "<chat> finished" and "<chat> needs you".
// Needs an APNs key (AuthKey_<KEYID>.p8) from the Apple developer team that signs the iPhone app, plus that
// team's ID. Kept in the data folder (apns-key.p8 + push.json); never in the code.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import http2 from 'node:http2';
import crypto from 'node:crypto';


export class Push {
  constructor({ dataDir, skipKeyIds = [], teamId, topic }) {
    this.dataDir = dataDir;
    this.keyFile = path.join(dataDir, 'apns-key.p8');
    this.stateFile = path.join(dataDir, 'push.json');
    this.state = readJSON(this.stateFile, { devices: [], keyId: null });
    this.state.teamId ||= teamId || null;     // defaults from config.json "push"
    this.state.topic ||= topic || null;
    this.skip = new Set(skipKeyIds.filter(Boolean));   // App Store Connect API keys look the same but can't push
    this.jwtCache = null;
    this.lastError = null;
    this.checking = null;
  }

  get ready() { return !!(this.state.keyId && this.state.teamId && fs.existsSync(this.keyFile)); }
  save() { writeJSON(this.stateFile, this.state); }

  status() {
    return { ready: this.ready, devices: this.state.devices.length, error: this.lastError, keyId: this.state.keyId || null, teamId: this.state.teamId || null };
  }

  /// `topic` is the phone app's bundle ID (the TestFlight app and a development build differ).
  register(token, env = 'development', topic) {
    if (!/^[0-9a-f]{32,200}$/i.test(token)) return false;
    topic = /^[\w.-]{3,155}$/.test(String(topic || '')) ? String(topic) : this.state.topic || null;
    this.state.devices = this.state.devices.filter(d => d.token !== token);
    this.state.devices.push({ token, env, topic, at: Date.now() });
    this.save();
    return true;
  }

  unregister(token) {
    this.state.devices = this.state.devices.filter(d => d.token !== token);
    this.save();
  }

  /// Looks for a newly downloaded APNs key and keeps it if Apple accepts it. Cheap; call now and then.
  async findKey() {
    if (this.ready || this.checking) return this.ready;
    this.checking = (async () => {
      const dirs = [path.join(os.homedir(), 'Downloads'), path.join(os.homedir(), 'Desktop')];
      for (const d of dirs) {
        let names = []; try { names = fs.readdirSync(d); } catch {}
        for (const n of names) {
          const m = n.match(/^AuthKey_([A-Z0-9]{10})\.p8$/);
          if (!m || this.skip.has(m[1]) || this.state.rejected?.includes(m[1])) continue;
          const pem = fs.readFileSync(path.join(d, n), 'utf8');
          if (!this.state.teamId) continue;   // needs the team ID too (set in Omni Connect)
          if (await this.accepts(pem, m[1])) {
            fs.writeFileSync(this.keyFile, pem, { mode: 0o600 });
            this.state.keyId = m[1]; this.jwtCache = null; this.lastError = null; this.save();
            console.log(`push: using APNs key ${m[1]} from ${d}`);
            return true;
          }
          (this.state.rejected ||= []).push(m[1]); this.save();
          console.log(`push: ${n} is not an APNs key (Apple refused it)`);
        }
      }
      return false;
    })().finally(() => { this.checking = null; });
    return this.checking;
  }

  /// A key handed over from the phone (Settings › Notifications). Kept only if Apple accepts it.
  async adopt(pem, keyId, teamId) {
    pem = String(pem || '').trim() + '\n';
    keyId = String(keyId || '').trim().toUpperCase();
    teamId = String(teamId || this.state.teamId || '').trim().toUpperCase();
    if (!/^[A-Z0-9]{10}$/.test(teamId)) return { ok: false, error: 'Enter the Apple developer Team ID (10 letters and numbers) that signs the iPhone app.' };
    if (!/^[A-Z0-9]{10}$/.test(keyId)) return { ok: false, error: "Couldn't tell the key's ID. Keep the file's name as Apple saved it (AuthKey_XXXXXXXXXX.p8)." };
    if (!/-----BEGIN PRIVATE KEY-----/.test(pem)) return { ok: false, error: "That file isn't an Apple key (.p8)." };
    if (this.skip.has(keyId)) return { ok: false, error: 'That is the App Store Connect key, not a push key. Make a new key with Apple Push Notifications service ticked.' };
    if (!(await this.accepts(pem, keyId, teamId))) return { ok: false, error: "Apple didn't accept it for push. Check the Team ID, and that Apple Push Notifications service (APNs) was ticked when the key was made." };
    fs.writeFileSync(this.keyFile, pem, { mode: 0o600 });
    this.state.keyId = keyId; this.state.teamId = teamId; this.jwtCache = null; this.lastError = null; this.save();
    console.log(`push: using APNs key ${keyId} sent from the phone`);
    return { ok: true };
  }

  /// Apple says "bad device token" (key fine) rather than "bad provider token" (not an APNs key).
  async accepts(pem, keyId, teamId = this.state.teamId) {
    try {
      const r = await this.post('development', '0'.repeat(64), { aps: { alert: 'test' } }, this.jwt(pem, keyId, true, teamId), {}, this.state.topic || 'app.omni.check');
      return (r.status === 400 && /BadDeviceToken|DeviceTokenNotForTopic|TopicDisallowed/.test(r.body)) || (r.status === 403 && /TopicDisallowed/.test(r.body));
    } catch { return false; }
  }

  jwt(pem, keyId, fresh = false, teamId = this.state.teamId) {
    pem ??= fs.readFileSync(this.keyFile, 'utf8');
    keyId ??= this.state.keyId;
    if (!fresh && this.jwtCache && Date.now() - this.jwtCache.at < 40 * 60 * 1000) return this.jwtCache.token;
    const b64 = (o) => Buffer.from(typeof o === 'string' ? o : JSON.stringify(o)).toString('base64url');
    const head = b64({ alg: 'ES256', kid: keyId }), claims = b64({ iss: teamId, iat: Math.floor(Date.now() / 1000) });
    const sig = crypto.sign('sha256', Buffer.from(`${head}.${claims}`), { key: pem, dsaEncoding: 'ieee-p1363' }).toString('base64url');
    const token = `${head}.${claims}.${sig}`;
    if (!fresh) this.jwtCache = { token, at: Date.now() };
    return token;
  }

  post(env, deviceToken, payload, jwt, extra = {}, topic = this.state.topic) {
    const host = env === 'production' ? 'https://api.push.apple.com' : 'https://api.sandbox.push.apple.com';
    return new Promise((resolve, reject) => {
      const client = http2.connect(host);
      client.on('error', reject);
      const req = client.request({
        ':method': 'POST', ':path': `/3/device/${deviceToken}`,
        authorization: `bearer ${jwt}`, 'apns-topic': topic, 'apns-push-type': 'alert', 'apns-priority': '10', ...extra,
      });
      let body = '', status = 0;
      req.on('response', (h) => { status = h[':status']; });
      req.on('data', (c) => { body += c; });
      req.on('end', () => { client.close(); resolve({ status, body }); });
      req.on('error', (e) => { client.close(); reject(e); });
      req.setTimeout(15000, () => { req.close(); client.close(); reject(new Error('timeout')); });
      req.end(JSON.stringify(payload));
    });
  }

  get canReach() { return this.ready && this.state.devices.length > 0; }

  /// Sends one notification to every registered phone. `approval` adds Approve/Deny (long-press the notification).
  async notify({ title, subtitle, body, chatId, kind, approval }) {
    if (!this.ready || !this.state.devices.length) return;
    const payload = {
      aps: { alert: { title, subtitle, body }, sound: 'default', 'thread-id': chatId, 'interruption-level': kind === 'needs' ? 'time-sensitive' : 'active',
        ...(approval?.buttons ? { category: approval.auto ? 'OMNI_APPROVAL' : 'OMNI_PERMISSION' } : {}) },
      chatId, kind, ...(approval ? { approvalId: approval.id } : {}),
    };
    for (const d of [...this.state.devices]) {
      try {
        const r = await this.post(d.env, d.token, payload, this.jwt(), { 'apns-collapse-id': `${kind}-${chatId}`.slice(0, 64) }, d.topic || this.state.topic);
        if (r.status === 410 || /BadDeviceToken|Unregistered|DeviceTokenNotForTopic/.test(r.body)) { this.unregister(d.token); continue; }
        if (r.status !== 200) { this.lastError = `${r.status} ${r.body}`; console.log(`push failed: ${r.status} ${r.body}`); }
        else this.lastError = null;
      } catch (e) { this.lastError = e.message; console.log(`push failed: ${e.message}`); }
    }
  }
}

/// Watches every chat and notifies when one finishes running or starts waiting on you.
export class ChatWatcher {
  constructor({ push, list, interval = 6000, hasApproval = () => false }) {
    this.push = push; this.list = list; this.interval = interval; this.hasApproval = hasApproval;
    this.prev = new Map();      // id -> last status
    this.ran = new Map();       // id -> true once seen running
    this.ending = new Map();    // id -> first poll it looked finished (confirm on the next poll, so brief pauses don't count)
    this.seeded = false;
  }

  start() {
    const tick = async () => {
      try { await this.check(); } catch (e) { console.log('watch failed', e.message); }
      setTimeout(tick, this.interval);
    };
    setTimeout(tick, 2000);
  }

  async check() {
    const chats = await this.list();
    const now = Date.now();
    for (const c of chats) {
      const st = c.live?.status || 'gone';
      const was = this.prev.get(c.id);
      this.prev.set(c.id, st);
      if (!this.seeded) { if (st === 'running' || st === 'starting') this.ran.set(c.id, true); continue; }
      const name = c.title || 'A chat';
      const app = c.providerName || (c.provider === 'codex' || c.id.startsWith('codex:') ? 'Codex' : c.provider === 'forge' || c.id.startsWith('forge:') ? 'Forge' : 'Claude Code');
      // Waiting on its background agents still counts as running: one "finished" when all of it is done.
      if (st === 'running' || st === 'starting' || st === 'background') { this.ran.set(c.id, true); this.ending.delete(c.id); continue; }
      if (st === 'needs_you') {
        this.ending.delete(c.id);
        // An approval already sent its own push (with Approve/Deny); don't cover it with a plain one.
        if (was !== 'needs_you' && !this.hasApproval(c.id)) {
          this.ran.set(c.id, true);
          await this.push.notify({ title: name, subtitle: `${app} needs you`, body: needsText(c.live?.detail), chatId: c.id, kind: 'needs' });
        }
        continue;
      }
      if (this.ran.get(c.id)) {
        if (!this.ending.has(c.id)) { this.ending.set(c.id, now); continue; }
        this.ran.delete(c.id); this.ending.delete(c.id);
        await this.push.notify({ title: name, subtitle: `${app} finished`, body: c.preview || 'Done. Tap to check in.', chatId: c.id, kind: 'done' });
      }
    }
    this.seeded = true;
  }
}

function needsText(d) {
  switch ((d || '').toLowerCase()) {
    case '': case 'dialog open': return 'Waiting for your OK';
    case 'input needed': return 'Has a question for you';
    default: return d[0].toUpperCase() + d.slice(1);
  }
}

function readJSON(f, fb) { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return fb; } }
function writeJSON(f, v) { fs.writeFileSync(f + '.tmp', JSON.stringify(v, null, 2), { mode: 0o600 }); fs.renameSync(f + '.tmp', f); }
