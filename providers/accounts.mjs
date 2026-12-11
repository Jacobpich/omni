// Signing phones in to this Mac: a password set on the Mac (in Omni Connect), or a one-time code from its QR.
// Each phone gets its own key, so one can be signed out without touching the others. Keys are stored
// hashed; the password is checked against a salted scrypt hash. A readable copy is also kept in this Mac's
// config (readable only by this user, like the server's master key) so Omni on this Mac can show and copy it;
// only this Mac's admin routes return it. Nothing here leaves the Mac.
import crypto from 'node:crypto';

const sha = (s) => crypto.createHash('sha256').update(String(s)).digest('hex');
const scrypt = (pw, salt) => crypto.scryptSync(String(pw), Buffer.from(salt, 'hex'), 32, { N: 16384, r: 8, p: 1 }).toString('hex');

export class Accounts {
  /// `config` is the server's config object (saved by `save`): login = { salt, hash }, devices = { id: {...} }.
  constructor({ config, save }) {
    this.config = config; this.save = save;
    this.config.devices ||= {};
    this.codes = new Map();     // one-time pairing codes: code -> expiry
    this.fails = new Map();     // address -> recent failed attempt times
  }

  get hasPassword() { return !!this.config.login?.hash; }
  /// The password itself, for this Mac's own Settings (only the admin routes return it).
  get shownPassword() { return this.config.login?.hash ? (this.config.login.shown || null) : null; }

  setPassword(pw) {
    pw = String(pw || '');
    if (pw.length < 6) return { ok: false, error: 'Use at least 6 characters.' };
    const salt = crypto.randomBytes(16).toString('hex');
    this.config.login = { salt, hash: scrypt(pw, salt), at: Date.now(), shown: pw };
    this.save();
    return { ok: true };
  }

  checkPassword(pw) {
    const l = this.config.login;
    if (!l?.hash) return false;
    const a = Buffer.from(scrypt(pw, l.salt), 'hex'), b = Buffer.from(l.hash, 'hex');
    const ok = a.length === b.length && crypto.timingSafeEqual(a, b);
    // A password set before copies were kept is learned the first time someone signs in with it.
    if (ok && l.shown !== String(pw)) { l.shown = String(pw); this.save(); }
    return ok;
  }

  /// Too many wrong tries from one address in 10 minutes → wait.
  limited(addr) {
    const now = Date.now();
    const recent = (this.fails.get(addr) || []).filter(t => now - t < 10 * 60_000);
    this.fails.set(addr, recent);
    return recent.length >= 8;
  }
  failed(addr) { (this.fails.get(addr) || this.fails.set(addr, []).get(addr)).push(Date.now()); }

  newCode() {
    for (const [c, exp] of this.codes) if (exp < Date.now()) this.codes.delete(c);
    const code = String(crypto.randomInt(0, 1_000_000)).padStart(6, '0');
    const expiresAt = Date.now() + 10 * 60_000;
    this.codes.set(code, expiresAt);
    return { code, expiresAt };
  }

  useCode(code) {
    code = String(code || '').replace(/\D/g, '');
    const exp = this.codes.get(code);
    if (!exp || exp < Date.now()) return false;
    this.codes.delete(code);
    return true;
  }

  /// A new key for one phone. Only its hash is kept.
  issue(name, how) {
    const token = crypto.randomBytes(32).toString('base64url');
    const id = crypto.randomBytes(6).toString('hex');
    this.config.devices[id] = { name: String(name || 'iPhone').slice(0, 60), hash: sha(token), how, createdAt: Date.now(), lastSeen: Date.now() };
    this.save();
    return { id, token };
  }

  /// The device a key belongs to, or null.
  check(token) {
    if (!token) return null;
    const h = sha(token);
    for (const [id, d] of Object.entries(this.config.devices)) {
      const a = Buffer.from(d.hash, 'hex'), b = Buffer.from(h, 'hex');
      if (a.length === b.length && crypto.timingSafeEqual(a, b)) {
        if (Date.now() - (d.lastSeen || 0) > 60_000) { d.lastSeen = Date.now(); this.save(); }
        return { id, ...d };
      }
    }
    return null;
  }

  list() {
    return Object.entries(this.config.devices).map(([id, d]) => ({ id, name: d.name, how: d.how, createdAt: d.createdAt, lastSeen: d.lastSeen }))
      .sort((a, b) => (b.lastSeen || 0) - (a.lastSeen || 0));
  }

  revoke(id) {
    if (!this.config.devices[id]) return false;
    delete this.config.devices[id];
    this.save();
    return true;
  }
}
