import { fileURLToPath } from 'node:url';
// App hub: finds every installable iPhone build on this Mac (.ipa files and signed device .app builds),
// keeps the newest of each app, and serves it for over-the-air install. Also remembers which build the
// phone last downloaded, and, when the phone is paired with this Mac, reads what is really installed.
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { LinkFinder, appForLink } from './links.mjs';

const run = promisify(execFile);
const HOME = os.homedir();

export class AppHub {
  /// `publicURL`: () => the server's HTTPS address when set by hand (used as is). `guesses`: () => addresses
  /// Tailscale Serve may forward to the server, like 'https://host.ts.net/clauderemote' (checked before use).
  constructor({ dataDir, publicURL = () => null, guesses = () => [], port = 0, served = (p) => tailscaleServed(p) }) {
    this.dir = path.join(dataDir, 'apps');
    this.cacheDir = path.join(this.dir, 'cache');
    this.publishDir = path.join(this.dir, 'published');   // drop .ipa files here to add them by hand
    fs.mkdirSync(this.cacheDir, { recursive: true });
    fs.mkdirSync(this.publishDir, { recursive: true });
    this.otaDir = path.join(dataDir, 'ota');
    this.publicURL = publicURL;
    this.guesses = guesses;
    this.port = port;
    this.served = served;                                  // (port) => hub addresses Tailscale Serve forwards here
    this.hubId = crypto.randomBytes(8).toString('hex');   // what /apps/hub.json answers, so a check knows it reached this server
    this.https = null; this.httpsAt = 0; this.httpsCheck = null;
    this.metaFile = path.join(this.dir, 'meta.json');      // per-file facts, so ipas aren't unzipped every scan
    this.installsFile = path.join(this.dir, 'installs.json');
    this.meta = readJSON(this.metaFile, {});
    this.installs = readJSON(this.installsFile, {});       // bundleId -> { build, version, at, how }
    this.hiddenFile = path.join(this.dir, 'hidden.json');
    this.hidden = readJSON(this.hiddenFile, {});           // bundleId -> when it was deleted from the list (ms)
    this.links = new LinkFinder({ dataDir });
    this.scanned = null; this.scannedAt = 0; this.scanning = null;
    this.phone = null; this.phoneAt = 0; this.phoneBusy = null;
  }

  // ---------- finding builds ----------

  async candidates() {
    const out = new Set();
    // Spotlight finds .ipa files wherever a chat left them.
    try {
      const { stdout } = await run('mdfind', ['kMDItemFSName == "*.ipa"c'], { timeout: 15000, maxBuffer: 8 << 20 });
      for (const f of stdout.split('\n')) if (f) out.add(f);
    } catch {}
    // Places Spotlight skips (hidden folders, temp build folders). The personal server's folders are included
    // too, so Omni Connect lists the same builds when both run on one Mac.
    const own = [this.otaDir, this.publishDir, path.join(HOME, '.claude-remote/ota'), path.join(HOME, '.claude-remote/apps/published')];
    for (const d of new Set(own)) {
      for (const f of await ls(d)) if (f.endsWith('.ipa')) out.add(path.join(d, f));
    }
    // Spotlight can come back empty for an app the user hasn't granted every privacy permission to (or for a
    // drive that isn't indexed), so also walk the usual project places directly, a few folders deep.
    for (const f of await walkForIpas(projectPlaces())) out.add(f);
    const roots = [path.join(HOME, 'Library/Developer/Xcode/DerivedData'), '/private/tmp'];
    for (const r of roots) {
      for (const a of await ls(r)) {
        for (const base of [path.join(r, a), path.join(r, a, 'dd')]) {
          for (const cfg of await ls(path.join(base, 'Build/Products'))) {
            if (!cfg.endsWith('-iphoneos')) continue;
            for (const app of await ls(path.join(base, 'Build/Products', cfg))) {
              if (app.endsWith('.app')) out.add(path.join(base, 'Build/Products', cfg, app));
            }
          }
        }
      }
    }
    return [...out].filter(f => !/\/Downloads\/|CoreSimulator|MigrationRecovery|Transfer|SerializedPlaceholder|\/\.Trash|Backups\.backupdb|Time Machine/i.test(f));
  }

  /// Facts about one build (name, version, icon, signing), cached by path + modified time.
  async inspect(file) {
    let st; try { st = await fsp.stat(file); } catch { return null; }
    const isApp = st.isDirectory();
    const mtime = isApp ? (await fsp.stat(path.join(file, 'Info.plist')).catch(() => st)).mtimeMs : st.mtimeMs;
    const key = file;
    const old = this.meta[key];
    if (old && old.mtime === mtime) return old.info;
    let info = null;
    try { info = isApp ? await this.inspectApp(file) : await this.inspectIpa(file); } catch { info = null; }
    if (info) { info.file = file; info.kind = isApp ? 'app' : 'ipa'; info.mtime = mtime; info.size = isApp ? 0 : st.size; }
    this.meta[key] = { mtime, info };
    return info;
  }

  async inspectIpa(file) {
    const { stdout } = await run('unzip', ['-Z1', file], { timeout: 20000, maxBuffer: 32 << 20 });
    const entries = stdout.split('\n');
    const plistEntry = entries.find(e => /^Payload\/[^/]+\.app\/Info\.plist$/.test(e));
    if (!plistEntry) return null;
    const appDir = plistEntry.slice(0, -'Info.plist'.length);
    const plist = await plistJSON(await unzipBuf(file, plistEntry));
    const prov = entries.includes(appDir + 'embedded.mobileprovision') ? await provInfo(await unzipBuf(file, appDir + 'embedded.mobileprovision')) : null;
    const info = basics(plist, prov);
    if (!info) return null;
    const icon = pickIcon(plist, entries.filter(e => e.startsWith(appDir) && !e.slice(appDir.length).includes('/')).map(e => e.slice(appDir.length)));
    if (icon) {
      const out = path.join(this.cacheDir, `${info.bundleId}-${safe(info.build)}.png`);
      try { await fsp.writeFile(out + '.raw', await unzipBuf(file, appDir + icon)); info.icon = await normalPNG(out + '.raw', out); } catch {}
    }
    return info;
  }

  async inspectApp(dir) {
    const plist = await plistJSON(await fsp.readFile(path.join(dir, 'Info.plist')));
    if (plist.CFBundlePackageType && plist.CFBundlePackageType !== 'APPL') return null;
    const provFile = path.join(dir, 'embedded.mobileprovision');
    const prov = fs.existsSync(provFile) ? await provInfo(await fsp.readFile(provFile)) : null;
    const info = basics(plist, prov);
    if (!info) return null;
    const icon = pickIcon(plist, await ls(dir));
    if (icon) info.icon = await normalPNG(path.join(dir, icon), path.join(this.cacheDir, `${info.bundleId}-${safe(info.build)}.png`));
    return info;
  }

  /// Newest installable build of each app.
  async scan(fresh = false) {
    // Answer from the last scan right away; a stale one is refreshed in the background (a scan can take a while).
    if (!fresh && this.scanned) {
      if (Date.now() - this.scannedAt > 60_000 && !this.scanning) this.scan(true).catch(() => {});
      return this.scanned;
    }
    if (this.scanning) return this.scanning;
    this.scanning = (async () => {
      const files = await this.candidates();
      const infos = [];
      for (const f of files) { const i = await this.inspect(f); if (i) infos.push(i); }
      // Forget files that are gone.
      const keep = new Set(files);
      for (const k of Object.keys(this.meta)) if (!keep.has(k)) delete this.meta[k];
      writeJSON(this.metaFile, this.meta);
      const best = new Map();
      for (const i of infos) {
        const cur = best.get(i.bundleId);
        // Prefer builds the phone can install, then the newest; for the same build, a ready .ipa.
        const score = (x) => [x.installable ? 1 : 0, x.mtime];
        if (!cur) { best.set(i.bundleId, { ...i, others: 0 }); continue; }
        const [a1, a2] = score(i), [b1, b2] = score(cur);
        const better = a1 !== b1 ? a1 > b1 : (i.build === cur.build ? i.kind === 'ipa' && cur.kind !== 'ipa' : a2 > b2);
        if (better) best.set(i.bundleId, { ...i, others: cur.others + 1 }); else cur.others++;
      }
      this.firstSeen ??= readJSON(path.join(this.dir, 'first-seen.json'), {});
      let changed = false;
      for (const i of best.values()) {
        const k = `${i.bundleId}@${i.build}`;
        if (!this.firstSeen[k]) { this.firstSeen[k] = Math.round(i.mtime); changed = true; }
        i.published = Math.max(this.firstSeen[k], i.mtime);
      }
      if (changed) writeJSON(path.join(this.dir, 'first-seen.json'), this.firstSeen);
      this.scanned = [...best.values()];
      this.scannedAt = Date.now();
      return this.scanned;
    })().finally(() => { this.scanning = null; });
    return this.scanning;
  }

  async find(bundleId) { return (this.scanned || await this.scan()).find(a => a.bundleId === bundleId) || null; }

  // ---------- what's on the phone ----------

  /// Installed apps read from a phone paired with this Mac (needs it paired once over USB). Cached 10 min.
  async phoneApps(wait = false) {
    // Asking the iPhone takes up to ~45 s, so the last answer is used while a fresh one is fetched.
    if (this.phone && (Date.now() - this.phoneAt < 10 * 60_000 || !wait)) {
      if (Date.now() - this.phoneAt >= 10 * 60_000 && !this.phoneBusy) this.phoneApps(true).catch(() => {});
      return this.phone;
    }
    if (this.phoneBusy) return this.phoneBusy;
    this.phoneBusy = (async () => {
      const tmp = path.join(os.tmpdir(), `omni-devices-${process.pid}.json`);
      let result = { device: null, apps: {}, at: Date.now() };   // when the check started
      try {
        await run('xcrun', ['devicectl', 'list', 'devices', '--json-output', tmp], { timeout: 30000 });
        const devs = readJSON(tmp, {})?.result?.devices || [];
        const phone = devs.find(d => d?.hardwareProperties?.reality === 'physical' && /iOS/i.test(d?.hardwareProperties?.platform || '')
          && d?.connectionProperties?.tunnelState !== 'unavailable');
        if (phone) {
          const id = phone.identifier || phone.hardwareProperties?.udid;
          await run('xcrun', ['devicectl', 'device', 'info', 'apps', '--device', id, '--json-output', tmp], { timeout: 45000 });
          const apps = readJSON(tmp, {})?.result?.apps || [];
          result.device = phone.deviceProperties?.name || 'iPhone';
          for (const a of apps) if (a.bundleIdentifier) result.apps[a.bundleIdentifier] = { build: String(a.bundleVersion ?? ''), version: String(a.version ?? '') };
        }
      } catch {}
      try { fs.unlinkSync(tmp); } catch {}
      this.phone = result; this.phoneAt = Date.now();
      return result;
    })().finally(() => { this.phoneBusy = null; });
    return this.phoneBusy;
  }

  noteInstall(bundleId, build, version, how) {
    const cur = this.installs[bundleId];
    if (cur && cur.build === build && cur.how === 'app' && how !== 'app') return;
    if (cur && cur.build === build && cur.how === how && how === 'app') return;   // Omni says this on every request
    this.installs[bundleId] = { build, version, at: Date.now(), how };
    writeJSON(this.installsFile, this.installs);
    // Something new went on the phone: check the phone again (after the install has had time to finish).
    clearTimeout(this.recheck);
    this.recheck = setTimeout(() => { this.phoneAt = 0; this.phoneApps(true).catch(() => {}); }, how === 'app' ? 1000 : 60_000);
  }

  /// Ask the phone again unless it was asked in the last `maxAge` ms (Omni does this each time it opens).
  async recheckPhone(maxAge = 20_000) {
    if (this.phone && Date.now() - this.phoneAt < maxAge) return this.phone;
    this.phoneAt = 0;
    return this.phoneApps(true);
  }

  forgetInstall(bundleId) {
    delete this.installs[bundleId];
    writeJSON(this.installsFile, this.installs);
  }

  // ---------- the list the phone shows ----------

  /// Archiving an app moves it to the Archived list; a link posted or a build made after that brings it back.
  setHidden(bundleId, hide) {
    // Unarchiving stores 0: kept on purpose, even if the chat that posted its link is deleted.
    this.hidden[bundleId] = hide ? Date.now() : 0;
    writeJSON(this.hiddenFile, this.hidden);
  }

  /// `deletedChats`: chats deleted in Omni. An app whose install links all came from deleted chats is archived too.
  /// `origin`: the address the phone asked at (http://<tailscale ip>:<port>), for install pages when no HTTPS one works.
  async list({ fresh = false, chats = [], deletedChats = {}, origin = null } = {}) {
    const [apps, phone, links, base] = await Promise.all([this.scan(fresh), fresh ? (this.phoneAt = 0, this.phoneApps(true)) : this.phoneApps(), this.links.list(fresh), this.httpsBase(fresh)]);
    // Without an HTTPS address iOS can't install, but the install page still opens (and says what to set up).
    const pageBase = base || (origin && `${origin}/apps`);
    const byId = new Map(chats.map(c => [c.id, c]));
    // Every install link a chat posted, grouped by the app it installs (newest first).
    const posted = new Map();
    for (const l of links) {
      const a = appForLink(l.url, apps);
      if (!a) continue;
      if (!posted.has(a.bundleId)) posted.set(a.bundleId, []);
      posted.get(a.bundleId).push(l);
    }
    const shown = [], archived = [];
    for (const a of apps) {
      const all = posted.get(a.bundleId) || [];
      const live = all.filter(l => !deletedChats[l.chat]);
      const link = live[0] || null;
      const hiddenAt = this.hidden[a.bundleId];
      let why = null;
      if (hiddenAt && !(link && link.at > hiddenAt) && !((a.published || a.mtime) > hiddenAt)) why = 'archived';
      else if (all.length && !live.length && hiddenAt !== 0) why = 'chat deleted';
      const onPhone = phone.apps[a.bundleId];
      const rec = this.installs[a.bundleId];
      let status = 'unknown', have = null, source = null;
      // A newer build Omni or a download reported after the last phone check wins over that check.
      const recNewer = rec && onPhone && (rec.at || 0) > (phone.at || 0) && compareBuilds(rec.build, onPhone.build) > 0;
      if (onPhone && !recNewer) { have = onPhone; source = 'phone'; }
      else if (recNewer) { have = rec; source = rec.how === 'app' ? 'app' : 'download'; }
      else if (phone.device) { status = 'missing'; source = 'phone'; }
      else if (rec) { have = rec; source = rec.how === 'app' ? 'app' : 'download'; }
      // Same build, or a newer one than the Mac has (built and installed some other way): nothing to update.
      if (have) { const c = compareBuilds(have.build, a.build); status = c === 0 ? 'current' : c > 0 ? 'newer' : 'update'; }
      const project = projectRoot(a.file);
      // The chats that posted its link come first, then other chats about it.
      const seen = new Set(), related = [];
      for (const l of live) {
        if (seen.has(l.chat)) continue;
        seen.add(l.chat);
        const c = byId.get(l.chat);
        if (c) related.push({ id: c.id, title: c.title, postedAt: l.at });
      }
      for (const c of chats.filter(c => !seen.has(c.id) && ((project && c.cwd && (c.cwd === project || c.cwd.startsWith(project + '/')))
          || (c.title && titleMatches(c.title, a)))).sort((x, y) => (y.lastActivity || 0) - (x.lastActivity || 0))) {
        related.push({ id: c.id, title: c.title });
      }
      const linkChat = link && byId.get(link.chat);
      const item = {
        id: a.bundleId, name: a.name, version: a.version, build: a.build, builtAt: Math.round(a.mtime), publishedAt: Math.round(a.published || a.mtime),
        linkAt: link ? link.at : null, linkChat: linkChat ? { id: linkChat.id, title: linkChat.title } : null,
        installable: a.installable, note: a.note || null, expires: a.expires || null,
        status, installed: have ? { build: have.build, version: have.version || null, at: have.at || null, source } : null,
        icon: a.icon ? `/apps/${a.bundleId}/icon.png` : null,
        install: base ? installLink(base, a) : null,
        page: pageBase ? `${pageBase}/${a.bundleId}/` : null,
        project, chats: related.slice(0, 3), olderBuilds: a.others,
      };
      if (why) archived.push({ ...item, archived: why }); else shown.push(item);
    }
    // Newest install link first; apps no chat has posted a link for go by when their build appeared.
    const when = (x) => x.linkAt || x.publishedAt;
    shown.sort((x, y) => when(y) - when(x));
    archived.sort((x, y) => when(y) - when(x));
    return { phone: phone.device, apps: shown, archived };
  }

  // ---------- public files (no key: the iPhone installer can't send one; tailnet only) ----------

  async serve(req, res, p) {
    // Answered before anything else: checking an address fetches this through it.
    if (p === '/apps/hub.json') { res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' }); res.end(JSON.stringify({ hub: this.hubId })); return true; }
    let base = await this.httpsBase();
    if (p === '/apps' || p === '/apps/') return html(res, await this.indexPage(base));
    const m = p.match(/^\/apps\/([\w.-]+)\/([\w.-]*)$/);
    if (!m) return false;
    const a = await this.find(m[1]);
    if (!a) { res.writeHead(404); res.end('not found'); return true; }
    const name = m[2] || 'index.html';
    if (name === 'index.html') return html(res, page(a, base, [a], this.port));
    if (name === 'icon.png') {
      if (!a.icon) { res.writeHead(404); res.end(); return true; }
      const buf = await fsp.readFile(a.icon);
      res.writeHead(200, { 'content-type': 'image/png', 'content-length': buf.length, 'cache-control': 'max-age=300' });
      res.end(buf); return true;
    }
    if (name === 'manifest.plist') {
      console.log(`apps ${a.bundleId} manifest ${req.headers['user-agent'] || ''}`);
      // The phone got here, so an address may have just started working: look again before giving up.
      if (!base && !(base = await this.httpsBase(true))) { res.writeHead(404); res.end('no HTTPS address for installs'); return true; }
      res.writeHead(200, { 'content-type': 'text/xml', 'cache-control': 'no-store' });
      res.end(manifest(a, base)); return true;
    }
    if (name === `${safe(a.build)}.ipa`) {
      const file = await this.ipaFile(a);
      const st = await fsp.stat(file);
      const ua = String(req.headers['user-agent'] || '');
      console.log(`apps ${a.bundleId} ipa ${a.build} ${ua}`);
      res.writeHead(200, { 'content-type': 'application/octet-stream', 'content-length': st.size, 'cache-control': 'no-store' });
      const stream = fs.createReadStream(file);
      stream.pipe(res);
      // The phone's installer took the whole file: count that build as installed.
      res.on('finish', () => { if (/appstored|itunesstored|com\.apple|iOS|iPhone/i.test(ua) && !/Macintosh|MacAppStore/i.test(ua)) this.noteInstall(a.bundleId, a.build, a.version, 'download'); });
      return true;
    }
    res.writeHead(404); res.end('not found'); return true;
  }

  /// A ready .ipa: the file itself, or a device .app zipped into one (kept in the cache).
  async ipaFile(a) {
    if (a.kind === 'ipa') return a.file;
    const out = path.join(this.cacheDir, `${a.bundleId}-${safe(a.build)}-${Math.round(a.mtime)}.ipa`);
    if (fs.existsSync(out)) return out;
    const work = await fsp.mkdtemp(path.join(os.tmpdir(), 'omni-ipa-'));
    try {
      await fsp.mkdir(path.join(work, 'Payload'));
      await run('ditto', [a.file, path.join(work, 'Payload', path.basename(a.file))], { timeout: 120000 });
      await run('ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', path.join(work, 'Payload'), out + '.tmp'], { timeout: 300000 });
      await fsp.rename(out + '.tmp', out);
    } finally { fsp.rm(work, { recursive: true, force: true }).catch(() => {}); }
    return out;
  }

  async indexPage(base) {
    const apps = (await this.scan()).slice().sort((x, y) => y.mtime - x.mtime);
    return page(null, base, apps, this.port);
  }

  /// The HTTPS address of the hub (the '/apps' folder) that iOS can install from, or null. A guessed address is
  /// only used once fetching /apps/hub.json through it reaches this server: Tailscale Serve answers 404 for
  /// paths it doesn't forward, and every link built on such an address fails on the phone.
  async httpsBase(fresh = false) {
    const fixed = this.publicURL();
    if (fixed) return `${fixed.replace(/\/+$/, '')}/apps`;
    if (this.httpsCheck) return this.httpsCheck;
    if (!fresh && this.httpsAt && Date.now() - this.httpsAt < (this.https ? 10 * 60_000 : 60_000)) return this.https;
    this.httpsCheck = (async () => {
      const tries = [...new Set([...this.guesses().map(g => `${g.replace(/\/+$/, '')}/apps`), ...await this.served(this.port).catch(() => [])])];
      let found = null;
      for (const b of tries) if (await this.reaches(b)) { found = b; break; }
      if (found !== this.https || !this.httpsAt) {
        console.log(found ? `apps: installs go through ${found}`
          : `apps: no HTTPS address reaches this server${tries.length ? ` (tried ${tries.join(', ')})` : ''}; to install from the phone, run on this Mac: ${serveCommand(this.port)}`);
      }
      this.https = found; this.httpsAt = Date.now();
      return found;
    })().finally(() => { this.httpsCheck = null; });
    return this.httpsCheck;
  }

  async reaches(base) {
    try {
      const r = await fetch(`${base}/hub.json`, { signal: AbortSignal.timeout(5000), redirect: 'error' });
      return r.ok && (await r.json()).hub === this.hubId;
    } catch { return false; }
  }
}

// ---------- helpers ----------

function readJSON(f, fb) { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return fb; } }
function writeJSON(f, v) { try { fs.writeFileSync(f + '.tmp', JSON.stringify(v)); fs.renameSync(f + '.tmp', f); } catch {} }
async function ls(d) { try { return await fsp.readdir(d); } catch { return []; } }

/// Folders where projects usually live: home project folders, iCloud Drive, and every attached drive.
function projectPlaces() {
  const places = [...(process.env.OMNI_PROJECT_ROOTS || '').split(':').filter(Boolean),
    ...['Desktop', 'Documents', 'Developer', 'Projects', 'Code', 'src'].map(d => path.join(HOME, d)),
    path.join(HOME, 'Library/Mobile Documents/com~apple~CloudDocs')];
  let vols = []; try { vols = fs.readdirSync('/Volumes'); } catch {}
  for (const v of vols) {
    const p = path.join('/Volumes', v);
    try { if (fs.realpathSync(p) === '/') continue; } catch { continue; }     // the startup disk
    if (/time machine|backup|recovery/i.test(v)) continue;
    places.push(p);
  }
  return places;
}

const SKIP_DIRS = /^(Downloads|node_modules|Pods|Carthage|DerivedData|SourcePackages|venv|\.venv|__pycache__|site-packages|Library|System|Applications|Backups\.backupdb|Photos Library\.photoslibrary)$|\.(app|xcarchive|framework|bundle|xcodeproj|xcworkspace|photoslibrary|dSYM)$/;

// A top folder whose listing hangs (macOS is waiting on a privacy prompt, or iCloud is stuck) is skipped
// until that listing finally answers, so one blocked folder never stalls the whole scan.
const BLOCKED = new Set();
function readdirOrSkip(dir) {
  const p = fsp.readdir(dir, { withFileTypes: true });
  return Promise.race([p, new Promise((_, no) => setTimeout(() => {
    BLOCKED.add(dir); p.then(() => BLOCKED.delete(dir), () => BLOCKED.delete(dir));
    no(new Error('blocked'));
  }, 2000).unref())]);
}

/// Bounded walk for .ipa files: depth 5, skips hidden and dependency folders, gives up after a few seconds.
async function walkForIpas(roots, { depth = 5, budgetMs = 8000, maxDirs = 40000 } = {}) {
  const found = [], seen = new Set(), stopAt = Date.now() + budgetMs;
  let dirs = 0;
  let level = roots.map(r => r.replace(/\/$/, ''));
  for (let d = 0; d <= depth && level.length; d++) {
    const next = [];
    for (const dir of level) {
      if (seen.has(dir)) continue; seen.add(dir);
      if (++dirs > maxDirs || Date.now() > stopAt) return found;
      if (d === 0 && BLOCKED.has(dir)) continue;
      let entries; try { entries = d === 0 ? await readdirOrSkip(dir) : await fsp.readdir(dir, { withFileTypes: true }); } catch { continue; }
      for (const e of entries) {
        if (e.name.startsWith('.')) continue;
        if (e.isFile() && e.name.toLowerCase().endsWith('.ipa')) found.push(path.join(dir, e.name));
        else if (e.isDirectory() && !SKIP_DIRS.test(e.name)) next.push(path.join(dir, e.name));
      }
    }
    level = next;
  }
  return found;
}
const safe = (s) => String(s).replace(/[^\w.-]/g, '_');
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

/// App bundles keep icons in Apple's squeezed PNG form, which browsers can't show. sips turns them back into plain PNGs.
async function normalPNG(src, out) {
  try { await run('sips', ['-s', 'format', 'png', src, '--out', out], { timeout: 20000 }); }
  catch { await fsp.copyFile(src, out); }
  if (src.endsWith('.raw')) fsp.rm(src, { force: true }).catch(() => {});
  return out;
}

async function unzipBuf(file, entry) {
  const { stdout } = await run('unzip', ['-p', file, entry], { timeout: 30000, maxBuffer: 64 << 20, encoding: 'buffer' });
  return stdout;
}

function plistJSON(buf) {
  return new Promise((resolve, reject) => {
    const p = execFile('plutil', ['-convert', 'json', '-o', '-', '--', '-'], { timeout: 10000, maxBuffer: 16 << 20 }, (e, out) => {
      if (e) return reject(e);
      try { resolve(JSON.parse(out)); } catch (x) { reject(x); }
    });
    p.stdin.end(buf);
  });
}

/// Signing facts from embedded.mobileprovision: when it runs out, and whether it can go on a phone directly.
function provInfo(buf) {
  return new Promise((resolve) => {
    const p = execFile('security', ['cms', '-D'], { timeout: 10000, maxBuffer: 16 << 20, encoding: 'buffer' }, async (e, out) => {
      if (e) return resolve(null);
      try {
        // Dates don't survive JSON conversion, so read the expiry from the XML.
        const xml = out.toString();
        const exp = xml.match(/<key>ExpirationDate<\/key>\s*<date>([^<]+)<\/date>/)?.[1];
        const devices = /<key>ProvisionedDevices<\/key>/.test(xml);
        const all = /<key>ProvisionsAllDevices<\/key>\s*<true\/>/.test(xml);
        resolve({ expires: exp ? Date.parse(exp) : null, direct: devices || all });
      } catch { resolve(null); }
    });
    p.stdin.end(buf);
  });
}

function basics(plist, prov) {
  const bundleId = plist.CFBundleIdentifier;
  if (!bundleId || !/^[\w.-]+$/.test(bundleId)) return null;
  if (plist.WKWatchKitApp || plist.WKApplication) return null;
  const name = plist.CFBundleDisplayName || plist.CFBundleName || bundleId;
  const info = { bundleId, name, version: String(plist.CFBundleShortVersionString || ''), build: String(plist.CFBundleVersion || ''),
                 minOS: plist.MinimumOSVersion || null, expires: prov?.expires || null, installable: true };
  if (!prov) { info.installable = false; info.note = 'Not signed for a phone'; }
  else if (!prov.direct) { info.installable = false; info.note = 'App Store / TestFlight build'; }
  else if (prov.expires && prov.expires < Date.now()) { info.installable = false; info.note = 'Signing expired'; }
  return info;
}

function pickIcon(plist, files) {
  const names = new Set();
  for (const k of ['CFBundleIcons', 'CFBundleIcons~iphone']) {
    const pi = plist[k]?.CFBundlePrimaryIcon;
    for (const n of pi?.CFBundleIconFiles || []) names.add(n);
    if (pi?.CFBundleIconName) names.add(pi.CFBundleIconName);
  }
  for (const n of plist.CFBundleIconFiles || []) names.add(n);
  const pngs = files.filter(f => f.endsWith('.png'));
  for (const suffix of ['@3x.png', '@2x.png', '.png']) {
    for (const n of names) { const f = pngs.find(x => x === n + suffix); if (f) return f; }
  }
  return pngs.find(f => /^AppIcon.*@3x\.png$/.test(f)) || pngs.find(f => /^AppIcon.*@2x\.png$/.test(f)) || null;
}

/// Orders two build numbers. Date-style builds of different lengths ("202612101921" vs "20261202235718")
/// are lined up from the left, so a newer day wins even with fewer digits.
export function compareBuilds(a, b) {
  if (a === b) return 0;
  const da = String(a).replace(/\D/g, ''), db = String(b).replace(/\D/g, '');
  if (da.length >= 8 && db.length >= 8 && da.length !== db.length && da.slice(0, 2) === db.slice(0, 2)) {
    const n = Math.max(da.length, db.length);
    const pa = da.padEnd(n, '0'), pb = db.padEnd(n, '0');
    return pa === pb ? 0 : pa > pb ? 1 : -1;
  }
  const c = String(a).localeCompare(String(b), undefined, { numeric: true });
  return c === 0 ? 0 : c > 0 ? 1 : -1;
}

/// A chat is about an app when its title names it, or a distinctive word of its bundle id ("clauderemote").
function titleMatches(title, a) {
  const t = title.toLowerCase(), squashed = t.replace(/[^a-z0-9]/g, '');
  if (a.name.length >= 4 && t.includes(a.name.toLowerCase())) return true;
  // Skip the reverse-DNS prefix (com.yourname.) — it's the developer, not the app.
  const words = a.bundleId.toLowerCase().split('.');
  return (words.length > 2 ? words.slice(2) : words).some(w => w.length >= 6 && !/^(mobile|remote|widget|example)$/.test(w) && squashed.includes(w));
}

/// The project a build came from: the first folder under a known workspace root.
function projectRoot(file) {
  // Under a Desktop folder anywhere (also on a mounted workspace disk), the project is the folder on the Desktop.
  const d = file.indexOf('/Desktop/');
  if (d >= 0) return file.slice(0, d + 9) + file.slice(d + 9).split('/')[0];
  const roots = [...(process.env.OMNI_PROJECT_ROOTS || '').split(':').filter(Boolean).map(r => r.replace(/\/?$/, '/')),
    HOME + '/Developer/', HOME + '/Projects/', HOME + '/Code/', HOME + '/src/'];
  for (const r of roots) if (file.startsWith(r)) return r + file.slice(r.length).split('/')[0];
  // An external drive: the first folder on it.
  const v = file.match(/^\/Volumes\/[^/]+\/[^/]+/);
  if (v) return v[0];
  if (file.includes('/.claude-remote/')) return OMNI_ROOT;
  return null;
}
const OMNI_ROOT = path.dirname(path.dirname(fileURLToPath(import.meta.url)));

function manifest(a, base) {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>items</key><array><dict>
<key>assets</key><array>
<dict><key>kind</key><string>software-package</string><key>url</key><string>${esc(`${base}/${a.bundleId}/${safe(a.build)}.ipa`)}</string></dict>
${a.icon ? `<dict><key>kind</key><string>display-image</string><key>url</key><string>${esc(`${base}/${a.bundleId}/icon.png`)}</string></dict>
<dict><key>kind</key><string>full-size-image</string><key>url</key><string>${esc(`${base}/${a.bundleId}/icon.png`)}</string></dict>` : ''}
</array>
<key>metadata</key><dict>
<key>bundle-identifier</key><string>${esc(a.bundleId)}</string>
<key>bundle-version</key><string>${esc(a.build)}</string>
<key>kind</key><string>software</string>
<key>title</key><string>${esc(a.name)}</string>
</dict></dict></array></dict></plist>
`;
}

/// `base`: the hub's HTTPS address ('https://host.ts.net/clauderemote/apps').
const installLink = (base, a) => `itms-services://?action=download-manifest&url=${base}/${a.bundleId}/manifest.plist`;

/// Forwards only the hub's pages and builds: forwarding the whole server would make every tailnet request look like
/// it came from this Mac (127.0.0.1), which the Mac-only pages trust.
export const serveCommand = (port) => `tailscale serve --bg --set-path /clauderemote/apps http://127.0.0.1:${port}/apps`;

/// Hub addresses Tailscale Serve forwards to the server on `port`: a handler for its root or its /apps folder.
/// None when the CLI can't answer (it often can't from a background service); the guesses still get checked.
export async function tailscaleServed(port) {
  for (const bin of ['/usr/local/bin/tailscale', '/opt/homebrew/bin/tailscale', '/Applications/Tailscale.app/Contents/MacOS/Tailscale']) {
    let status;
    try { status = JSON.parse((await run(bin, ['serve', 'status', '--json'], { timeout: 5000 })).stdout || '{}'); } catch { continue; }
    return servedBases(status, port);
  }
  return [];
}

export function servedBases(status, port) {
  const out = [];
  for (const [hostPort, web] of Object.entries(status?.Web || {})) {
    const [host, p] = hostPort.split(':');
    const origin = `https://${host}${p && p !== '443' ? `:${p}` : ''}`;
    for (const [mount, h] of Object.entries(web?.Handlers || {})) {
      let u; try { u = new URL(h?.Proxy); } catch { continue; }
      if (u.protocol !== 'http:' || Number(u.port || 80) !== port || !/^(127\.0\.0\.1|localhost|\[::1\]|100\.\d+\.\d+\.\d+)$/.test(u.hostname)) continue;
      const at = origin + mount.replace(/\/+$/, ''), to = u.pathname.replace(/\/+$/, '');
      if (to === '') out.push(`${at}/apps`);
      else if (to === '/apps') out.push(at);
    }
  }
  return out;
}

/// `base`: the hub's HTTPS address, or null when there's none yet: the page then says how to set one up.
function page(one, base, apps, port) {
  const title = one ? `Install ${one.name}` : 'Your apps';
  // Without an HTTPS address this page is opened straight from the server, so its own paths work.
  const file = (a, f) => `${base || '/apps'}/${a.bundleId}/${f}`;
  const row = (a) => {
    const when = new Date(a.mtime).toLocaleString('en-US', { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
    return `<div class="a">${a.icon ? `<img src="${esc(file(a, 'icon.png'))}">` : '<div class="i"></div>'}
<div class="t"><b>${esc(a.name)}</b><span>${esc(a.version)} (${esc(a.build)}) · built ${esc(when)}${a.note ? ` · ${esc(a.note)}` : ''}</span></div>
${a.installable && base ? `<a class="b" href="${esc(installLink(base, a))}">Install</a>` : ''}</div>`;
  };
  const setup = base ? '' : `<p class="n">Installing needs an HTTPS address for this Mac, and Tailscale Serve doesn't forward one to Omni yet. On the Mac, run:<code>${esc(serveCommand(port))}</code>Then pull down on the Apps page in Omni.</p>`;
  return `<!DOCTYPE html><meta name="viewport" content="width=device-width,initial-scale=1"><title>${esc(title)}</title>
<style>body{font:16px -apple-system,system-ui;background:#000;color:#f2f2f7;margin:0;padding:24px 16px}h1{font-size:28px;margin:8px 4px 20px}
.a{display:flex;align-items:center;gap:14px;padding:12px;border-radius:18px;background:#1c1c1e;margin-bottom:10px}
img,.i{width:56px;height:56px;border-radius:13px;background:#333}.t{flex:1;min-width:0}.t b{display:block}.t span{color:#8e8e93;font-size:13px}
.b{background:#0a84ff;color:#fff;text-decoration:none;font-weight:600;padding:8px 18px;border-radius:999px}
.n{background:#2c2c2e;border-radius:14px;padding:14px;margin:0 0 14px;font-size:14px;line-height:1.4}.n code{display:block;margin:8px 0;font:12px ui-monospace,Menlo,monospace;color:#ffd60a;word-break:break-all;user-select:all}</style>
<h1>${esc(title)}</h1>${setup}${apps.map(row).join('')}<p style="color:#8e8e93;font-size:13px;margin:20px 4px">Open this page on your iPhone. Builds come from your Mac over Tailscale.</p>`;
}

function html(res, s) { res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' }); res.end(s); return true; }
