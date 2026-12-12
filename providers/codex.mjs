// Codex provider. Talks to Codex through its own app-server protocol (JSON-RPC over stdio):
// - one long-lived "reader" app-server lists chats and reads their history;
// - each chat you send to gets its own app-server ("runner") that resumes the thread and runs turns.
// Codex lets only one program write a chat at a time (thread-writer-locks). If the Codex app or a
// terminal Codex has the chat open, resuming fails cleanly and we offer "send as a copy" instead.
// Idle runners exit after a couple of minutes so Codex on the Mac can pick the chat back up.
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import { spawn, execFile } from 'node:child_process';
import { Feed, clip, oneLine, genericToolSummary, saveUpload, HttpError, HOME, sleep, projectOf, isScratchFolder, readHead } from './common.mjs';
import { codexRequest, shellText } from './decisions.mjs';
import { codexAgents } from './subagents.mjs';
import { effortChoice, fitEffort } from './effort.mjs';
import { lastActivity, codexEntryTime } from './activity.mjs';
import { codexImages, imageRefs } from './images.mjs';

const CODEX_HOME = process.env.CODEX_HOME || path.join(HOME, '.codex');
const FORGE_HOME = process.env.FORGE_HOME || path.join(HOME, '.forge');

// Forge (github.com/drewddudney/local-AI-tools) is a build of Codex that runs on a local model (oMLX).
// Same app-server protocol, so the same provider drives it with its own home, binary and chat ids.
function findForge() {
  const bin = path.join(FORGE_HOME, 'bin', 'forge');
  return fs.existsSync(bin) ? bin : null;
}
export const FLAVORS = {
  codex: { id: 'codex', name: 'Codex', home: CODEX_HOME, homeEnv: 'CODEX_HOME', findBin: findCodex,
    appRe: /ChatGPT\.app|Codex\.app/, appName: 'the Codex app', missing: "Codex isn't installed on this Mac." },
  forge: { id: 'forge', name: 'Forge', home: FORGE_HOME, homeEnv: 'FORGE_HOME', findBin: findForge,
    appRe: /\/\.forge\/bin\/forge .*app-server --listen|Forge\.app/, appName: 'Forge (its engine or apps)',
    missing: "Forge isn't installed on this Mac (no ~/.forge/bin/forge)." },
};

const IDLE_CLOSE_MS = 2 * 60 * 1000;
// The Codex app lists interactive chats only (the app, the IDE extension, `codex` in a terminal); `codex exec`
// runs and other programs' app-server sessions stay out of its sidebar, so they stay out of ours too.
// Leaving sourceKinds out gives exactly that default.

function findCodex() {
  const cands = [];
  for (const dir of [path.join(HOME, '.local/bin'), '/opt/homebrew/bin', '/usr/local/bin']) cands.push(path.join(dir, 'codex'));
  for (const c of cands) {
    if (!fs.existsSync(c)) continue;
    try {
      const real = fs.realpathSync(c);
      if (real.endsWith('.js')) {
        // npm install: run the native binary directly (one process, clean to stop).
        const pkg = path.resolve(path.dirname(real), '..');
        const native = path.join(pkg, 'node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex');
        if (fs.existsSync(native)) return native;
      }
      return real;
    } catch {}
  }
  const app = '/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex';
  return fs.existsSync(app) ? app : null;
}

// Minimal TOML reading: top-level `key = "value"` lines only (enough for model/model_provider).
function tomlTop(file) {
  const out = {};
  let text = '';
  try { text = fs.readFileSync(file, 'utf8'); } catch { return out; }
  for (const line of text.split('\n')) {
    if (/^\s*\[/.test(line)) break;
    const m = line.match(/^\s*([\w.-]+)\s*=\s*"([^"]*)"/);
    if (m) out[m[1]] = m[2];
  }
  return out;
}

/** Small TOML reader for profile files: tables, quoted keys, strings, numbers, booleans, flat arrays. */
export function parseToml(text) {
  const root = {};
  let cur = root;
  const keyPath = (s) => {
    const parts = []; let i = 0;
    while (i < s.length) {
      while (s[i] === ' ' || s[i] === '\t' || s[i] === '.') i++;
      if (i >= s.length) break;
      if (s[i] === '"' || s[i] === "'") { const q = s[i]; const j = s.indexOf(q, i + 1); parts.push(s.slice(i + 1, j)); i = j + 1; }
      else { let j = i; while (j < s.length && s[j] !== '.' && s[j] !== ' ') j++; parts.push(s.slice(i, j)); i = j; }
    }
    return parts;
  };
  const value = (v) => {
    v = v.trim();
    if (v.startsWith('"')) return JSON.parse(v.slice(0, v.lastIndexOf('"') + 1));
    if (v.startsWith("'")) return v.slice(1, v.indexOf("'", 1));
    if (v.startsWith('[')) {
      const out = []; const body = v.slice(1, v.lastIndexOf(']'));
      const re = /"((?:[^"\\]|\\.)*)"|'([^']*)'|([^,\s]+)/g; let m;
      while ((m = re.exec(body))) out.push(m[1] != null ? JSON.parse('"' + m[1] + '"') : m[2] != null ? m[2] : value(m[3]));
      return out;
    }
    if (v === 'true' || v === 'false') return v === 'true';
    const n = Number(v.replace(/_/g, '').replace(/\s*#.*$/, ''));
    return Number.isNaN(n) ? v.replace(/\s*#.*$/, '') : n;
  };
  for (const raw of text.split('\n')) {
    const line = raw.trim();
    if (!line || line.startsWith('#')) continue;
    const h = line.match(/^\[([^\]]+)\]/);
    if (h) { cur = root; for (const k of keyPath(h[1])) cur = cur[k] = cur[k] && typeof cur[k] === 'object' ? cur[k] : {}; continue; }
    const eq = line.match(/^((?:"[^"]*"|'[^']*'|[\w.@-]+)(?:\s*\.\s*(?:"[^"]*"|'[^']*'|[\w@-]+))*)\s*=\s*(.*)$/);
    if (!eq) continue;
    const ks = keyPath(eq[1]); let o = cur;
    for (const k of ks.slice(0, -1)) o = o[k] = o[k] && typeof o[k] === 'object' ? o[k] : {};
    let v = eq[2];
    if (!/^["'\[]/.test(v.trim())) v = v.replace(/\s+#.*$/, '');
    try { o[ks[ks.length - 1]] = value(v); } catch {}
  }
  return root;
}
function profileConfig(name, home = CODEX_HOME) {
  if (!name || !/^[\w.-]+$/.test(name)) return null;
  try { return parseToml(fs.readFileSync(path.join(home, `${name}.config.toml`), 'utf8')); } catch { return null; }
}

function profiles(home = CODEX_HOME) {
  const out = [];
  let files = [];
  try { files = fs.readdirSync(home).filter((f) => f.endsWith('.config.toml') && f !== 'config.toml'); } catch {}
  for (const f of files) {
    const t = tomlTop(path.join(home, f));
    out.push({ name: f.replace(/\.config\.toml$/, ''), model: t.model || null, provider: t.model_provider || null });
  }
  return out;
}

/**
 * The models a Codex or Forge chat can use (the model button under the message box, and the new-chat sheet):
 * "Default", the app-server's model/list, the config's own model when model/list doesn't name it (Forge's
 * local model), then profiles, which can only be picked when a chat starts.
 */
export function modelChoices(base, listed = [], profs = []) {
  const models = [{ id: '', label: `Default${base.model ? ` (${base.model})` : ''}` }];
  // Each model has its own effort levels, and the one it uses when none is picked.
  const efforts = (m) => (m.supportedReasoningEfforts?.length
    ? { efforts: m.supportedReasoningEfforts.map((e) => effortChoice(e.reasoningEffort, e.description)), defaultEffort: m.defaultReasoningEffort || undefined } : {});
  for (const m of listed) models.push({ id: m.id, label: m.displayName || m.id, group: 'config', ...efforts(m) });
  if (base.model && !listed.some((m) => m.id === base.model)) models.push({ id: base.model, label: base.model, group: 'config' });
  for (const p of profs) models.push({ id: `profile:${p.name}`, label: `${p.name} profile${p.model ? ` — ${p.model}` : ''}${p.provider ? ` (${p.provider})` : ''}`, group: 'profile' });
  return { models, defaultModel: base.model || listed.find((m) => m.isDefault)?.id || null,
    // The effort in the person's own config, which every chat without a pick runs at.
    ...(base.model_reasoning_effort ? { effort: base.model_reasoning_effort } : {}) };
}

// ---------- projects (the Codex app's sidebar) ----------
// The Codex app's projects are the folders in config.toml's [projects."<path>"] tables. Their names live in
// the app's account data; the app hands them to its agent through the `list_projects` tool, so the latest
// such result in the chat logs gives the names. A folder with no known name shows as its own folder name.
const projectCaches = new Map(); // home -> { at, list }
function codexProjects(home = CODEX_HOME) {
  const cached = projectCaches.get(home);
  if (cached && Date.now() - cached.at < 60e3) return cached.list;
  let roots = [];
  try { roots = Object.keys(parseToml(fs.readFileSync(path.join(home, 'config.toml'), 'utf8')).projects || {}); } catch {}
  const labels = new Map();
  const files = [];
  const walk = (dir, depth) => {
    let ents = [];
    try { ents = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    for (const e of ents) {
      const p = path.join(dir, e.name);
      if (e.isDirectory() && depth < 4) walk(p, depth + 1);
      else if (e.name.endsWith('.jsonl')) { try { files.push([fs.statSync(p).mtimeMs, p]); } catch {} }
    }
  };
  walk(path.join(home, 'sessions'), 0);
  walk(path.join(home, 'archived_sessions'), 0);
  files.sort((a, b) => a[0] - b[0]); // oldest first, so newer names win
  for (const [, f] of files) {
    let text = '';
    try { text = fs.readFileSync(f, 'utf8'); } catch { continue; }
    if (!text.includes('list_projects')) continue;
    const re = /\\"label\\":\\"([^"\\]*)\\",\\"path\\":\\"([^"\\]*)\\"/g;
    let m;
    while ((m = re.exec(text))) labels.set(m[2], m[1]);
  }
  const all = new Set([...roots, ...labels.keys()]);
  const entry = {
    at: Date.now(),
    list: [...all].map((p) => ({ path: p, label: labels.get(p) || path.basename(p) || p })).sort((a, b) => b.path.length - a.path.length),
  };
  projectCaches.set(home, entry);
  return entry.list;
}
/** The Codex app's sidebar project a folder is in, if any. */
function sidebarProject(cwd, home = CODEX_HOME) {
  if (!cwd) return null;
  return codexProjects(home).find((x) => cwd === x.path || cwd.startsWith(x.path.replace(/\/$/, '') + '/')) || null;
}
/**
 * For grouping chats by project: the sidebar project a folder is in, else its git repo or folder: { name, path }.
 * The home folder and the app's dated chat folders are on the trusted list but aren't projects.
 */
function projectFor(cwd, home = CODEX_HOME) {
  const p = sidebarProject(cwd, home);
  const root = p && p.path.replace(/\/$/, '');
  return root && root !== HOME && !isScratchFolder(root) ? { name: p.label, path: root } : projectOf(cwd);
}
export { codexProjects };

// ---------- JSON-RPC over a codex app-server process ----------
class Rpc {
  constructor(bin, args, env, { onNotify, onRequest, onExit, label }) {
    this.label = label;
    this.seq = 0;
    this.pending = new Map();
    this.closed = false;
    this.stderr = '';
    this.p = spawn(bin, args, { stdio: ['pipe', 'pipe', 'pipe'], env, detached: true });
    readline.createInterface({ input: this.p.stdout }).on('line', (l) => {
      let m; try { m = JSON.parse(l); } catch { return; }
      if (m.id != null && m.method == null) {
        const h = this.pending.get(m.id);
        if (h) { this.pending.delete(m.id); clearTimeout(h.t); m.error ? h.reject(Object.assign(new Error(m.error.message || 'Codex error'), { rpc: m.error })) : h.resolve(m.result); }
      } else if (m.method && m.id != null) onRequest?.(m.id, m.method, m.params || {});
      else if (m.method) onNotify?.(m.method, m.params || {});
    });
    this.p.stderr.on('data', (d) => { this.stderr = (this.stderr + d.toString()).slice(-4000); });
    this.p.on('exit', (code, sig) => {
      this.closed = true;
      for (const h of this.pending.values()) { clearTimeout(h.t); h.reject(new Error(`Codex stopped (${sig || code})`)); }
      this.pending.clear();
      onExit?.(code, sig);
    });
    this.p.on('error', (e) => { this.stderr += String(e.message); });
    this.p.stdin.on('error', () => {});
  }
  call(method, params, timeout = 60000) {
    if (this.closed) return Promise.reject(new Error('Codex is not running'));
    return new Promise((resolve, reject) => {
      const id = ++this.seq;
      const t = setTimeout(() => { this.pending.delete(id); reject(new Error(`Codex didn't answer ${method}`)); }, timeout);
      this.pending.set(id, { resolve, reject, t });
      this.p.stdin.write(JSON.stringify({ id, method, params }) + '\n');
    });
  }
  notify(method, params) { if (!this.closed) this.p.stdin.write(JSON.stringify({ method, ...(params ? { params } : {}) }) + '\n'); }
  respond(id, result) { if (!this.closed) this.p.stdin.write(JSON.stringify({ id, result }) + '\n'); }
  respondError(id, message) { if (!this.closed) this.p.stdin.write(JSON.stringify({ id, error: { code: -32601, message } }) + '\n'); }
  async init() {
    await this.call('initialize', { clientInfo: { name: 'claude_remote', title: 'Claude Remote', version: '1.1' }, capabilities: { experimentalApi: true, requestAttestation: false } }, 30000);
    this.notify('initialized');
  }
  kill() {
    if (this.closed) return;
    try { process.kill(-this.p.pid, 'SIGTERM'); } catch { try { this.p.kill('SIGTERM'); } catch {} }
    setTimeout(() => { if (!this.closed) { try { process.kill(-this.p.pid, 'SIGKILL'); } catch {} } }, 4000);
  }
}

// ---------- modes ----------
const MODES = [
  { id: 'default', label: 'Codex default (your config)' },
  { id: 'auto', label: 'Ask before acting' },
  { id: 'read-only', label: 'Read only' },
  { id: 'full-access', label: 'Full access (careful)' },
];
function modePolicy(mode) {
  switch (mode) {
    case 'auto': return { approvalPolicy: 'on-request', sandbox: 'workspace-write', sandboxPolicy: { type: 'workspaceWrite', writableRoots: [], networkAccess: false, excludeTmpdirEnvVar: false, excludeSlashTmp: false } };
    case 'read-only': return { approvalPolicy: 'on-request', sandbox: 'read-only', sandboxPolicy: { type: 'readOnly', networkAccess: false } };
    case 'full-access': return { approvalPolicy: 'never', sandbox: 'danger-full-access', sandboxPolicy: { type: 'dangerFullAccess' } };
    default: return null;
  }
}

// ---------- the provider ----------
export class CodexProvider {
  constructor(ctx, flavor = FLAVORS.codex) {
    this.ctx = ctx;
    this.flavor = flavor;
    this.id = flavor.id;
    this.name = flavor.name;
    this.prefix = flavor.id + ':';
    this.home = flavor.home;
    this.bin = flavor.findBin();
    this.available = !!this.bin;
    this.error = this.bin ? null : flavor.missing;
    this.reader = null;
    this.readerStarting = null;
    this.threads = new Map();   // threadId -> Thread (from thread/list or thread/read)
    this.archived = new Set();
    this.listAt = 0;
    this.listing = null;
    this.locks = { at: 0, map: new Map(), running: null };
    this.cmdCache = new Map();
    this.parents = new Map();   // threadId -> the thread it was forked or spawned from (or null)
    this.extra = new Map();     // threads read on their own (sub-agents' threads), which the chat list leaves out
    this.agentThreads = new Map(); // threadId -> its sub-agents' threads in the last thread/list (their work is its activity)
    this.runners = new Map();   // threadId -> CodexRunner
    this.starting = new Map();
    this.cache = new Map();     // threadId -> { turns: Map, order: [], items, loaded, stamp }
    this.feeds = new Map();     // threadId -> { feed, count, timer, stamp }
    this.base = tomlTop(path.join(this.home, 'config.toml'));
  }

  env() {
    const env = this.ctx.childEnv();
    delete env.CODEX_SANDBOX; delete env.CODEX_SANDBOX_NETWORK_DISABLED;
    // Each flavor reads its own home (Forge: FORGE_HOME wins over CODEX_HOME).
    if (this.flavor.id !== 'codex') delete env.CODEX_HOME;
    env[this.flavor.homeEnv] = this.home;
    return env;
  }

  async readerRpc() {
    if (this.reader && !this.reader.closed) return this.reader;
    if (this.readerStarting) return this.readerStarting;
    if (!this.bin) throw new HttpError(503, { error: 'unavailable', message: this.error });
    this.readerStarting = (async () => {
      const r = new Rpc(this.bin, ['app-server'], this.env(), {
        label: 'reader',
        onRequest: (id, method) => r.respondError(id, `${method} is not supported here`),
        onExit: () => { if (this.reader === r) this.reader = null; },
      });
      try { await r.init(); } catch (e) { r.kill(); this.error = `${this.name} didn't start: ${e.message}`; this.available = false; throw new HttpError(503, { error: 'unavailable', message: this.error }); }
      this.available = true; this.error = null;
      this.reader = r;
      return r;
    })();
    try { return await this.readerStarting; } finally { this.readerStarting = null; }
  }

  // ---------- chat list ----------
  async list() {
    if (Date.now() - this.listAt < 3000 && this.threads.size) return this.summaries(await this.lockMap());
    if (this.listing) return this.listing;
    this.listing = (async () => {
      const rpc = await this.readerRpc();
      const [cur, arch, locks] = await Promise.all([
        rpc.call('thread/list', { limit: 200, sortKey: 'updated_at', modelProviders: [] }),
        rpc.call('thread/list', { limit: 100, sortKey: 'updated_at', modelProviders: [], archived: true }).catch(() => ({ data: [] })),
        this.lockMap(),
      ]);
      const map = new Map(), agents = new Map();
      for (const t of cur.data || []) if (!t.parentThreadId && !t.ephemeral) map.set(t.id, t);
      for (const t of cur.data || []) {
        if (!t.parentThreadId || t.ephemeral) continue;
        if (!agents.has(t.parentThreadId)) agents.set(t.parentThreadId, []);
        agents.get(t.parentThreadId).push(t);
      }
      this.agentThreads = agents;
      this.archived = new Set();
      for (const t of arch.data || []) if (!t.parentThreadId && !t.ephemeral) { map.set(t.id, t); this.archived.add(t.id); }
      // Threads we started or forked this session may not be indexed yet.
      for (const [id, r] of this.runners) if (!map.has(id) && r.thread) map.set(id, r.thread);
      this.threads = map;
      this.listAt = Date.now();
      return this.summaries(locks);
    })();
    try { return await this.listing; } finally { this.listing = null; }
  }

  summaries(locks) {
    return [...this.threads.values()].map((t) => this.summary(t, locks));
  }

  summary(t, locks = this.locks.map) {
    const r = this.runners.get(t.id);
    let live = null;
    if (r && !r.closed) live = { owner: 'remote', status: r.pending.size ? 'needs_you' : r.state, ...(r.compacting ? { compacting: true } : {}) };
    else if (locks.has(t.id)) {
      const h = locks.get(t.id);
      let recent = false;
      try { recent = t.path && Date.now() - fs.statSync(t.path).mtimeMs < 8000; } catch {}
      live = { owner: h.app ? `${this.id}-app` : 'cli', status: recent ? 'running' : 'idle', pid: h.pid };
    }
    const src = typeof t.source === 'string' ? t.source : Object.keys(t.source || {})[0] || '';
    const source = /^claude[-_]remote$/.test(t.originator || '') ? 'remote' : src === 'vscode' || /desktop/i.test(t.originator || '') ? 'app' : src === 'exec' ? 'exec' : src === 'cli' ? 'cli' : src || this.id;
    const proj = projectFor(t.cwd, this.home);
    return {
      id: this.prefix + t.id, provider: this.id, title: t.name || oneLine(t.preview, 120) || 'New chat', cwd: t.cwd,
      lastActivity: this.activityAt(t), createdAt: (t.createdAt || 0) * 1000,
      archived: this.archived.has(t.id), source, model: t.model || null, effort: r?.effort || t.reasoningEffort || undefined, modelProvider: t.modelProvider,
      // `project` as it has always been (the sidebar project's name); `repo` and `projectPath` for By project.
      permissionMode: r?.mode || 'default', live, project: sidebarProject(t.cwd, this.home)?.label || null, repo: proj?.name || null, projectPath: proj?.path || null,
      parentId: this.parentOf(t),
    };
  }

  /**
   * When a chat last happened (ms): its newest message, reasoning, tool call or turn, or its sub-agents', from
   * their rollout files (providers/activity.mjs). Not `updatedAt`, which settings and names written by any app
   * that opens the chat move too. A chat with nothing said yet goes by when it was made.
   */
  activityAt(t) {
    let at = (t.path && lastActivity(t.path, codexEntryTime)) || (t.createdAt || t.updatedAt || 0) * 1000;
    for (const a of this.agentThreads.get(t.id) || []) {
      const x = a.path && lastActivity(a.path, codexEntryTime);
      if (x > at) at = x;
    }
    return at;
  }

  /**
   * The chat a thread was forked or spawned from. thread/list leaves forkedFromId empty, so this falls back
   * to the first line of the thread's file, which names it; read once per thread.
   */
  parentOf(t) {
    const direct = t.forkedFromId || t.parentThreadId;
    if (direct) return this.prefix + direct;
    if (!this.parents.has(t.id)) {
      if (!t.path) return null;
      const head = readHead(t.path).split('\n')[0];
      if (!head && fs.existsSync(t.path)) return null;   // not written yet
      const m = head.match(/"forked_from_id":"([0-9a-f-]{36})"/) || head.match(/"parent_thread_id":"([0-9a-f-]{36})"/);
      this.parents.set(t.id, m && m[1] !== t.id ? m[1] : null);
    }
    const p = this.parents.get(t.id);
    return p ? this.prefix + p : null;
  }

  /** Which chats another program (Codex app, terminal) is holding, from the lock files. */
  async lockMap() {
    if (Date.now() - this.locks.at < 4000) return this.locks.map;
    if (this.locks.running) return this.locks.running;
    this.locks.running = new Promise((resolve) => {
      execFile('/usr/sbin/lsof', ['-F', 'pn', '+d', path.join(this.home, 'thread-writer-locks')], { timeout: 5000 }, async (err, out) => {
        const map = new Map();
        let pid = null;
        for (const line of String(out || '').split('\n')) {
          if (line[0] === 'p') pid = Number(line.slice(1));
          else if (line[0] === 'n') {
            const m = line.match(/([0-9a-f-]{36})\.lock$/);
            if (m && pid && !this.ownPid(pid)) map.set(m[1], { pid, app: await this.isAppPid(pid) });
          }
        }
        this.locks = { at: Date.now(), map, running: null };
        resolve(map);
      });
    });
    return this.locks.running;
  }
  ownPid(pid) { for (const r of this.runners.values()) if (r.rpc?.p?.pid === pid) return true; return this.reader?.p?.pid === pid; }
  isAppPid(pid) {
    if (this.cmdCache.has(pid)) return Promise.resolve(this.cmdCache.get(pid));
    return new Promise((resolve) => execFile('/bin/ps', ['-o', 'command=', '-p', String(pid)], { timeout: 3000 }, (e, out) => {
      const app = this.flavor.appRe.test(String(out || ''));
      this.cmdCache.set(pid, app);
      if (this.cmdCache.size > 200) this.cmdCache.delete(this.cmdCache.keys().next().value);
      resolve(app);
    }));
  }

  async thread(tid) {
    if (!this.threads.has(tid)) await this.list().catch(() => {});
    let t = this.threads.get(tid) || this.runners.get(tid)?.thread || this.extra.get(tid);
    if (!t) {
      try { t = (await (await this.readerRpc()).call('thread/read', { threadId: tid }))?.thread; } catch {}
      if (t?.parentThreadId) { this.extra.set(tid, t); if (this.extra.size > 50) this.extra.delete(this.extra.keys().next().value); }
      else if (t) this.threads.set(tid, t);
    }
    return t;
  }

  // ---------- transcripts ----------
  rpcFor(tid) {
    const r = this.runners.get(tid);
    return r && !r.closed && r.ready ? r.rpc : null;
  }
  stamp(t) {
    try { const st = fs.statSync(t.path); return `${st.size}:${st.mtimeMs}`; } catch { return ''; }
  }
  async load(tid) {
    let c = this.cache.get(tid);
    if (c?.loaded) return c;
    if (c?.loading) return c.loading;
    c = { turns: new Map(), order: [], items: [], loaded: false, chatId: this.prefix + tid };
    this.cache.set(tid, c);
    if (this.cache.size > 30) this.cache.delete(this.cache.keys().next().value);
    c.loading = (async () => {
      const t = await this.thread(tid);
      c.stamp = t ? this.stamp(t) : '';
      const rpc = this.rpcFor(tid) || await this.readerRpc();
      let cursor = null;
      const turns = [];
      for (let page = 0; page < 60; page++) {
        const r = await rpc.call('thread/turns/list', { threadId: tid, limit: 40, sortDirection: 'desc', itemsView: 'full', ...(cursor ? { cursor } : {}) });
        turns.push(...(r.data || []));
        if (!r.nextCursor || !(r.data || []).length) break;
        cursor = r.nextCursor;
      }
      turns.reverse();
      for (const turn of turns) { c.turns.set(turn.id, turn); c.order.push(turn.id); }
      this.rebuild(c);
      c.loaded = true;
      return c;
    })();
    try { return await c.loading; } catch (e) { this.cache.delete(tid); throw e; } finally { c.loading = null; }
  }
  rebuild(c) {
    c.items = c.order.flatMap((id) => normalizeTurn(c.turns.get(id), c.chatId));
    c.agents = codexAgents(c.order.map((id) => c.turns.get(id)));
  }

  /** Picture `n` of a thread item (see providers/images.mjs), from the chat's loaded history. */
  async image(tid, itemId, n) {
    const c = await this.load(tid);
    for (let i = c.order.length - 1; i >= 0; i--) {
      const it = (c.turns.get(c.order[i])?.items || []).find((x) => x.id === itemId);
      if (it) return codexImages(it)[n] || null;
    }
    return null;
  }

  /** Re-reads the newest turns (cheap) and merges them in. */
  async refreshRecent(tid) {
    const c = this.cache.get(tid);
    if (!c?.loaded) return (await this.load(tid)).items;
    const rpc = this.rpcFor(tid) || await this.readerRpc();
    const r = await rpc.call('thread/turns/list', { threadId: tid, limit: 4, sortDirection: 'desc', itemsView: 'full' });
    for (const turn of (r.data || []).slice().reverse()) {
      if (!c.turns.has(turn.id)) c.order.push(turn.id);
      c.turns.set(turn.id, turn);
    }
    this.rebuild(c);
    const t = this.threads.get(tid) || this.runners.get(tid)?.thread || this.extra.get(tid);
    if (t) c.stamp = this.stamp(t);
    return c.items;
  }

  scheduleRefresh(tid, ms = 150) {
    const f = this.feeds.get(tid);
    if (!f) { this.cache.delete(tid); return; }
    if (f.refreshT) return;
    f.refreshT = setTimeout(async () => {
      f.refreshT = null;
      try { f.feed.update(await this.refreshRecent(tid)); this.emitAgents(tid, f); } catch (e) { console.error(`${this.id} refresh`, tid, e.message); }
    }, ms);
  }

  watch(tid) {
    let f = this.feeds.get(tid);
    if (f) { f.count++; return; }
    f = { feed: new Feed(this.prefix + tid, this.ctx.emit), count: 1, refreshT: null };
    this.feeds.set(tid, f);
    this.load(tid).then((c) => f.feed.update(c.items)).catch(() => {});
    // Chats driven elsewhere (Codex app, terminal) are followed through their saved history.
    f.timer = setInterval(async () => {
      if (this.rpcFor(tid)) return; // our own runner reports changes as they happen
      const t = this.threads.get(tid) || this.extra.get(tid);
      const c = this.cache.get(tid);
      if (!t || !c?.loaded) return;
      const s = this.stamp(t);
      if (s && s !== c.stamp) { c.stamp = s; this.scheduleRefresh(tid, 0); }
    }, 1000);
  }
  unwatch(tid) {
    const f = this.feeds.get(tid);
    if (!f) return;
    if (--f.count <= 0) { clearInterval(f.timer); clearTimeout(f.refreshT); this.feeds.delete(tid); }
  }
  hello(tid) {
    const r = this.runners.get(tid);
    if (!r || r.closed) return [];
    const out = [['state', { id: this.prefix + tid, state: r.pending.size ? 'needs_you' : r.state, model: r.model, permissionMode: r.mode, ...(r.compacting ? { compacting: true } : {}) }]];
    if (r.partial) out.push(['partial', { id: this.prefix + tid, text: r.partial }]);
    return out;
  }

  async read(tid, limit) {
    const t = await this.thread(tid);
    if (!t) throw new HttpError(404, { error: 'Unknown chat' });
    const c = await this.load(tid);
    if (!this.feeds.has(tid) && this.stamp(t) !== c.stamp) await this.refreshRecent(tid).catch(() => {});
    const all = c.items;
    const offset = limit && all.length > limit ? all.length - limit : 0;
    const r = this.runners.get(tid);
    return {
      session: this.summary(t, await this.lockMap()), items: offset ? all.slice(offset) : all, total: all.length, offset,
      runner: r && !r.closed ? { state: r.pending.size ? 'needs_you' : r.state, model: r.model, effort: r.effort || undefined, permissionMode: r.mode, partial: r.partial, ...(r.compacting ? { compacting: true } : {}) } : null,
      agents: c.agents || [], activity: null,
    };
  }

  /** A sub-agent's thread, read only, with what its row in the parent chat shows. */
  async readAgent(parent, agentTid, limit) {
    const pc = this.cache.get(parent)?.loaded ? this.cache.get(parent) : await this.load(parent).catch(() => null);
    const agent = (pc?.agents || []).find((a) => a.agentId === agentTid);
    if (!agent) throw new HttpError(404, { error: 'No such agent' });
    const r = await this.read(agentTid, limit);
    return { agent, items: r.items, total: r.total, offset: r.offset, stream: this.prefix + agentTid, agents: r.agents };
  }

  /** The parent chat's agent rows follow its sub-agents as they start and finish. */
  emitAgents(tid, f) {
    const agents = this.cache.get(tid)?.agents || [];
    const key = JSON.stringify(agents.map((a) => [a.state, a.summary]));
    if (!agents.length || key === f.agentsKey) return;
    f.agentsKey = key;
    this.ctx.emit('agents', { id: this.prefix + tid, agents, activity: null }, this.prefix + tid);
  }

  // ---------- running chats ----------
  profileFor(choice, t) {
    if (choice && choice.startsWith('profile:')) return choice.slice(8);
    // Resuming: a thread made with a profile's provider (e.g. local Ollama) gets that profile back.
    if (t?.modelProvider && t.modelProvider !== (this.base.model_provider || 'openai')) {
      const p = profiles(this.home).find((x) => x.provider === t.modelProvider);
      if (p) return p.name;
    }
    return null;
  }

  async getRunner(tid, b) {
    while (this.starting.has(tid)) await this.starting.get(tid).catch(() => {});
    let r = this.runners.get(tid);
    if (r && !r.closed) return r;
    const t = await this.thread(tid);
    if (!t) throw new HttpError(404, { error: 'Unknown chat' });
    const locks = await this.lockMap();
    if (locks.has(tid)) throw this.lockedError(locks.get(tid));
    const choice = b.model && !b.model.startsWith('profile:') ? b.model : null;
    r = new CodexRunner(this, { threadId: tid, cwd: t.cwd, profile: this.profileFor(b.model, t), model: choice, effort: b.effort, mode: b.permissionMode || 'default' });
    this.runners.set(tid, r);
    const p = r.start();
    this.starting.set(tid, p);
    try { await p; } catch (e) {
      r.close();
      this.runners.delete(tid);
      if (/active writer|already.*(open|loaded|writer)/i.test(e.message)) {
        this.locks.at = 0;
        const h = (await this.lockMap()).get(tid);
        throw this.lockedError(h);
      }
      throw new HttpError(500, { error: `${this.name} couldn't open the chat: ${e.message}` });
    } finally { this.starting.delete(tid); }
    return r;
  }
  lockedError(h) {
    const where = h?.app ? this.flavor.appName : h ? `${this.name} in a terminal` : `another ${this.name} window`;
    return new HttpError(409, { error: 'busy', locked: true, message: `${where[0].toUpperCase() + where.slice(1)} on your Mac has this chat open, and ${this.name} lets only one program write to a chat. Close it there (or wait for Codex to let go of it), or send this as a separate copy.` });
  }

  async send(tid, b) {
    const images = (b.images || []).map(saveUpload);
    if (b.fork) {
      const t = await this.thread(tid);
      if (!t) throw new HttpError(404, { error: 'Unknown chat' });
      const r = new CodexRunner(this, { forkOf: tid, cwd: t.cwd, profile: this.profileFor(b.model, t), effort: b.effort, mode: b.permissionMode || 'default' });
      await r.start().catch((e) => { r.close(); throw new HttpError(500, { error: `${this.name} couldn't copy the chat: ${e.message}` }); });
      this.runners.set(r.threadId, r);
      if (t.name) r.rpc.call('thread/name/set', { threadId: r.threadId, name: `${t.name} (copy)`.slice(0, 120) }).catch(() => {});
      await r.send(b.text || '', images, b.clientId);
      this.listAt = 0; this.ctx.invalidate();
      return { id: this.prefix + r.threadId, forked: true };
    }
    const r = await this.getRunner(tid, b);
    if (b.permissionMode && b.permissionMode !== r.mode) r.mode = b.permissionMode;
    // The model picked for this chat; turn/start carries it (profiles can only be chosen when a chat starts).
    if (b.model && !b.model.startsWith('profile:')) r.model = b.model;
    if (b.effort) r.picked = b.effort;
    await r.send(b.text || '', images, b.clientId);
    return { id: this.prefix + tid };
  }

  async create(b) {
    const cwd = b.cwd || HOME;
    const choice = b.model && !b.model.startsWith('profile:') ? b.model : null;
    const r = new CodexRunner(this, { cwd, profile: this.profileFor(b.model, null), model: choice, effort: b.effort, mode: b.permissionMode || 'default' });
    await r.start().catch((e) => { r.close(); throw new HttpError(500, { error: `${this.name} didn't start: ${e.message}` }); });
    this.runners.set(r.threadId, r);
    const title = oneLine(b.text, 70);
    if (title) r.rpc.call('thread/name/set', { threadId: r.threadId, name: title }).catch(() => {});
    await r.send(b.text || '', (b.images || []).map(saveUpload), b.clientId);
    this.listAt = 0; this.ctx.invalidate();
    return { id: this.prefix + r.threadId };
  }

  async interrupt(tid) { await this.runners.get(tid)?.interrupt(); }
  async setMode(tid, mode) {
    const r = this.runners.get(tid);
    if (!r) return;
    r.mode = mode;
    this.ctx.emit('state', { id: this.prefix + tid, state: r.state, permissionMode: mode }, this.prefix + tid);
  }
  /// A model picked for an open chat: each turn/start names the model, so the next turn uses it.
  async setModel(tid, model) {
    const r = this.runners.get(tid);
    if (!r || r.closed || !model || model.startsWith('profile:')) return;
    r.model = model;
    this.ctx.emit('state', { id: this.prefix + tid, state: r.pending.size ? 'needs_you' : r.state, model, permissionMode: r.mode }, this.prefix + tid);
  }
  /// The effort picked for an open chat goes with its next turn, as the model does.
  async setEffort(tid, effort) {
    const r = this.runners.get(tid);
    if (r && !r.closed) r.picked = effort;
  }
  /// The effort levels a model has, if the model list says.
  levelsOf(model) { return this.infoCache?.value.models.find((m) => m.id === model)?.efforts?.map((e) => e.id); }
  async release(tid) { this.runners.get(tid)?.close(); }
  async rename(tid, title) {
    const rpc = this.rpcFor(tid) || await this.readerRpc();
    await rpc.call('thread/name/set', { threadId: tid, name: title });
    const t = this.threads.get(tid); if (t) t.name = title;
    this.listAt = 0;
  }
  busyCount() { return [...this.runners.values()].filter((r) => !r.closed && (r.state === 'running' || r.state === 'starting' || r.pending.size)).length; }
  closeAll() { for (const r of this.runners.values()) r.close(); this.reader?.kill(); }

  async info() {
    if (!this.bin) return { id: this.id, name: this.name, available: false, error: this.error, models: [], modes: [] };
    if (!this.infoCache || Date.now() - this.infoCache.at > 120000) {
      this.base = tomlTop(path.join(this.home, 'config.toml'));
      let models = [];
      // Forge runs only the local model in its config.toml; the built-in catalog is OpenAI's cloud models.
      if (this.flavor.id === 'codex') try { models = ((await (await this.readerRpc()).call('model/list', {}))?.data || []).filter((m) => !m.hidden); } catch {}
      this.infoCache = { at: Date.now(), value: { id: this.id, name: this.name, available: true, ...modelChoices(this.base, models, profiles(this.home)), modes: this.flavor.id === 'codex' ? MODES : MODES.map((m) => m.id === 'default' ? { ...m, label: `${this.name} default (your config)` } : m), defaultMode: 'default' } };
    }
    const projects = codexProjects(this.home).filter((p) => p.path.replace(/\/$/, '') !== HOME && !isScratchFolder(p.path));
    return { ...this.infoCache.value, projects: projects.map((p) => ({ label: p.label, path: p.path })) };
  }
}

// ---------- one chat being driven from Claude Remote ----------
class CodexRunner {
  constructor(provider, { threadId = null, forkOf = null, cwd, profile, model, effort, mode }) {
    this.pv = provider;
    this.ctx = provider.ctx;
    this.threadId = threadId;
    this.forkOf = forkOf;
    this.cwd = cwd;
    this.profile = profile;
    this.model = model || null;
    this.picked = effort || null;   // the effort picked for the chat; `effort` is what it runs at
    this.effort = null;
    this.mode = mode || 'default';
    this.state = 'starting';
    this.closed = false;
    this.ready = false;
    this.pending = new Map();  // rpc request id -> approval id
    this.requestTurn = new Map();  // rpc request id -> its turn, so a finished turn clears what it left waiting
    this.partial = '';
    this.partialItem = null;
    this.turnId = null;
    this.items = new Map();    // item id -> latest item (for approval details)
    this.lastActive = Date.now();
  }

  get key() { return this.pv.prefix + this.threadId; }

  async start() {
    // Profiles (e.g. ~/.codex/local.config.toml) are applied as this chat's config overrides.
    const prof = profileConfig(this.profile, this.pv.home);
    this.rpc = new Rpc(this.pv.bin, ['app-server'], this.pv.env(), {
      label: this.threadId || 'new',
      onNotify: (m, p) => this.onNotify(m, p),
      onRequest: (id, m, p) => this.onRequest(id, m, p),
      onExit: (code, sig) => {
        if (!this.closed) {
          const tail = this.rpc.stderr.trim().split('\n').slice(-3).join('\n');
          if (this.threadId && this.state !== 'idle') this.ctx.emit('error', { id: this.key, message: `${this.pv.name} stopped unexpectedly (${sig || code}).${tail ? '\n' + tail : ''}` }, this.key);
          this.close();
        }
      },
    });
    await this.rpc.init();
    const pol = modePolicy(this.mode);
    const over = pol ? { approvalPolicy: pol.approvalPolicy, sandbox: pol.sandbox } : {};
    if (prof) {
      const { model, model_provider: modelProvider, ...rest } = prof;
      delete rest.tui; delete rest.profile;
      over.config = rest;
      if (modelProvider) over.modelProvider = modelProvider;
      if (model && !this.model) this.model = model;
    }
    let res;
    if (this.forkOf) res = await this.rpc.call('thread/fork', { threadId: this.forkOf, excludeTurns: true, ...over });
    else if (this.threadId) res = await this.rpc.call('thread/resume', { threadId: this.threadId, excludeTurns: true, ...(this.model ? { model: this.model } : {}), ...over });
    else res = await this.rpc.call('thread/start', { cwd: this.cwd, ...(this.model ? { model: this.model } : {}), ...over });
    this.thread = res.thread;
    this.threadId = res.thread.id;
    this.model = res.model || res.thread.model || this.model;
    this.effort = res.reasoningEffort || null;
    this.ready = true;
    this.setState('idle');
    this.idleTimer = setInterval(() => {
      if (this.state === 'idle' && !this.pending.size && Date.now() - this.lastActive > IDLE_CLOSE_MS) this.close();
    }, 15000);
  }

  setState(s) {
    if (this.state === s) return;
    this.state = s;
    this.emitState();
  }
  emitState() {
    this.ctx.emit('state', { id: this.key, state: this.pending.size ? 'needs_you' : this.state, model: this.model, effort: this.effort || undefined, permissionMode: this.mode, ...(this.compacting ? { compacting: true } : {}) }, this.key);
    this.pv.listAt = 0;
    this.ctx.invalidate();
  }
  /// Compacting the conversation (a contextCompaction item between item/started and item/completed).
  setCompacting(on) {
    if (!!this.compacting === on) return;
    this.compacting = on;
    this.emitState();
  }

  async send(text, imagePaths = [], clientId) {
    const input = [];
    if (text) input.push({ type: 'text', text, text_elements: [] });
    for (const p of imagePaths) input.push({ type: 'localImage', path: p });
    if (!input.length) return;
    this.lastActive = Date.now();
    // "/compact", as in the Codex app: compact the conversation instead of sending it the text.
    if (text?.trim() === '/compact' && !imagePaths.length) {
      await this.rpc.call('thread/compact/start', { threadId: this.threadId });
      this.setState('running');
      this.pv.scheduleRefresh(this.threadId, 100);
      return;
    }
    if (this.turnId && this.state === 'running') {
      try { await this.rpc.call('turn/steer', { threadId: this.threadId, input, expectedTurnId: this.turnId }); return; } catch {}
    }
    const pol = modePolicy(this.mode);
    // Without a pick the chat keeps its own effort, unless the model it was switched to doesn't have that one.
    if (this.picked && !this.pv.infoCache) await this.pv.info().catch(() => {});
    const effort = fitEffort(this.picked || this.effort, this.pv.levelsOf(this.model));
    const res = await this.rpc.call('turn/start', {
      threadId: this.threadId, input, ...(clientId ? { clientUserMessageId: clientId } : {}),
      ...(pol ? { approvalPolicy: pol.approvalPolicy, sandboxPolicy: pol.sandboxPolicy } : {}),
      ...(this.model ? { model: this.model } : {}),
      ...(effort && (this.picked || effort !== this.effort) ? { effort } : {}),
    });
    this.effort = effort || this.effort;
    this.turnId = res?.turn?.id || this.turnId;
    this.setState('running');
    this.pv.scheduleRefresh(this.threadId, 100);
  }

  onNotify(method, p) {
    if (p.threadId && this.threadId && p.threadId !== this.threadId) return;
    this.lastActive = Date.now();
    switch (method) {
      case 'turn/started':
        this.turnId = p.turn?.id || this.turnId;
        this.setState('running');
        break;
      case 'turn/completed': {
        this.turnId = null;
        this.compacting = false;
        this.clearPartial();
        const t = p.turn || {};
        for (const [rid, turn] of this.requestTurn) if (turn === t.id) this.finishRequest(rid);
        if (t.status === 'failed') this.ctx.emit('result', { id: this.key, isError: true, text: t.error?.message || 'The turn failed.' }, this.key);
        this.setState('idle');
        this.pv.scheduleRefresh(this.threadId, 50);
        break;
      }
      case 'item/agentMessage/delta':
        if (this.partialItem !== p.itemId) { this.partialItem = p.itemId; this.partial = ''; }
        this.partial += p.delta || '';
        if (!this.partialT) this.partialT = setTimeout(() => {
          this.partialT = null;
          if (this.partial) this.ctx.emit('partial', { id: this.key, text: this.partial }, this.key);
        }, 120);
        break;
      case 'item/started':
      case 'item/completed':
        if (p.item?.id) this.items.set(p.item.id, p.item);
        if (p.item?.type === 'contextCompaction') this.setCompacting(method === 'item/started');
        if (method === 'item/completed' && p.item?.type === 'agentMessage') this.clearPartialSoon();
        this.pv.scheduleRefresh(this.threadId);
        break;
      case 'item/fileChange/patchUpdated':
        break;
      case 'thread/compacted':   // the older notice of a finished compaction
        this.setCompacting(false);
        break;
      case 'serverRequest/resolved':
        this.finishRequest(p.requestId);
        break;
      case 'thread/name/updated':
        if (this.pv.threads.get(this.threadId)) this.pv.threads.get(this.threadId).name = p.name ?? p.threadName;
        this.pv.listAt = 0; this.ctx.invalidate();
        break;
      case 'error':
        if (p.willRetry === false && p.error?.message) this.ctx.emit('error', { id: this.key, message: `${this.pv.name}: ${p.error.message}` }, this.key);
        break;
      case 'thread/closed':
        this.close();
        break;
      default: break;
    }
  }

  clearPartial() {
    clearTimeout(this.partialT); this.partialT = null;
    if (this.partial) { this.partial = ''; this.ctx.emit('partial', { id: this.key, text: '' }, this.key); }
  }
  // Let the saved message reach the phone before the streamed copy disappears.
  clearPartialSoon() { setTimeout(() => this.clearPartial(), 400); }

  onRequest(id, method, p) {
    this.lastActive = Date.now();
    // Approvals, questions and forms all become boxes on the phone (providers/decisions.mjs).
    const req = codexRequest(method, p, { name: this.pv.name, items: this.items });
    if (!req) return this.rpc.respondError(id, `${method} isn't supported by Claude Remote`);
    const aid = this.ctx.addApproval({ sessionId: this.key, provider: this.pv.id, ...req.payload }, async (b) => {
      if (!this.pending.has(id)) return;
      this.rpc.respond(id, req.reply(b));
      this.finishRequest(id);
      if (b.decision === 'deny' && b.message) this.send(b.message).catch(() => {});
    });
    this.pending.set(id, aid);
    if (p.turnId) this.requestTurn.set(id, p.turnId);
    this.ctx.emit('state', { id: this.key, state: 'needs_you' }, this.key);
    this.pv.listAt = 0; this.ctx.invalidate();
  }

  finishRequest(rpcId) {
    const aid = this.pending.get(rpcId);
    if (aid == null) return;
    this.pending.delete(rpcId);
    this.requestTurn.delete(rpcId);
    this.ctx.finishApproval(aid);
    this.ctx.emit('state', { id: this.key, state: this.pending.size ? 'needs_you' : this.state }, this.key);
    this.pv.listAt = 0; this.ctx.invalidate();
  }

  async interrupt() {
    if (!this.turnId) return;
    try { await this.rpc.call('turn/interrupt', { threadId: this.threadId, turnId: this.turnId }, 15000); } catch {}
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    clearInterval(this.idleTimer);
    for (const rpcId of [...this.pending.keys()]) this.finishRequest(rpcId);
    this.clearPartial();
    this.rpc?.kill();
    if (this.threadId && this.pv.runners.get(this.threadId) === this) this.pv.runners.delete(this.threadId);
    this.state = 'closed';
    if (this.threadId) this.ctx.emit('state', { id: this.key, state: 'closed' }, this.key);
    this.pv.listAt = 0;
    this.pv.locks.at = 0;
    this.ctx.invalidate();
  }
}

// ---------- Codex turns -> Claude Remote transcript items ----------
function textOf(content) {
  if (!content) return '';
  if (typeof content === 'string') return content;
  return (Array.isArray(content) ? content : [content]).map((c) => {
    if (typeof c === 'string') return c;
    if (c?.type === 'text' || c?.type === 'inputText') return c.text || '';
    if (c?.type === 'image' || c?.type === 'inputImage') return '[image]';
    return '';
  }).filter(Boolean).join('\n');
}

/**
 * A Codex or Forge turn as chat items. `chatId` lets items point at their pictures: a tool's result carries
 * `imageRefs` for what it looked at, your message for what you attached, and a picture a model made is its
 * own `image` item, shown full width as part of the reply.
 */
export function normalizeTurn(turn, chatId = null) {
  if (!turn) return [];
  const items = [];
  // Pictures in this item: what it looked at (on its tool result) or what it made (an `image` item after it).
  const seen = (it) => (chatId ? imageRefs(codexImages(it), chatId, it.id, (s) => !s.made) : []);
  const made = (it) => {
    const refs = chatId ? imageRefs(codexImages(it), chatId, it.id, (s) => s.made) : [];
    if (refs.length) items.push({ kind: 'image', uuid: `${it.id}:image`, imageRefs: refs });
  };
  const withRefs = (item, refs) => (refs.length ? { ...item, imageRefs: refs } : item);
  for (const it of turn.items || []) {
    const uuid = it.id;
    switch (it.type) {
      case 'userMessage': {
        let text = '', images = 0;
        for (const c of it.content || []) {
          if (c.type === 'text') text += (text ? '\n' : '') + c.text;
          else if (c.type === 'image' || c.type === 'localImage') images++;
          else if (c.type === 'mention' || c.type === 'skill') text += (text ? ' ' : '') + `@${c.name}`;
        }
        if (text || images) items.push(withRefs({ kind: 'user', uuid, text, images }, seen(it)));
        break;
      }
      case 'agentMessage':
        if (it.text?.trim()) items.push({ kind: 'assistant', uuid, text: it.text });
        break;
      case 'plan':
        if (it.text?.trim()) items.push({ kind: 'assistant', uuid, text: it.text });
        break;
      case 'commandExecution': {
        const cmd = shellText(it.command);
        items.push({ kind: 'tool', uuid, id: it.id, name: 'Shell', summary: clip(`$ ${cmd}`, 1500) });
        if (it.status && it.status !== 'inProgress') {
          const out = it.aggregatedOutput || (it.status === 'declined' ? 'Declined' : it.exitCode != null ? `exit ${it.exitCode}` : '');
          items.push({ kind: 'tool_result', uuid, toolUseId: it.id, isError: it.status !== 'completed' || (it.exitCode != null && it.exitCode !== 0), text: clip(out, 3000) });
        }
        break;
      }
      case 'fileChange': {
        const sum = (it.changes || []).map((c) => `${c.kind?.type || 'update'} ${c.path}\n${c.diff || ''}`).join('\n\n');
        items.push({ kind: 'tool', uuid, id: it.id, name: 'Edit', summary: clip(sum, 1500) });
        if (it.status && it.status !== 'inProgress') items.push({ kind: 'tool_result', uuid, toolUseId: it.id, isError: it.status !== 'completed', text: it.status === 'completed' ? '' : it.status });
        break;
      }
      case 'mcpToolCall': {
        items.push({ kind: 'tool', uuid, id: it.id, name: `${it.server}.${it.tool}`, summary: clip(genericToolSummary(it.tool, it.arguments), 1500) });
        if (it.status && it.status !== 'inProgress') {
          items.push(withRefs({ kind: 'tool_result', uuid, toolUseId: it.id, isError: it.status === 'failed', text: clip(it.error?.message || textOf(it.result?.content), 3000) }, seen(it)));
          made(it);
        }
        break;
      }
      case 'dynamicToolCall': {
        items.push({ kind: 'tool', uuid, id: it.id, name: it.tool, summary: clip(genericToolSummary(it.tool, it.arguments), 1500) });
        if (it.status && it.status !== 'inProgress') items.push(withRefs({ kind: 'tool_result', uuid, toolUseId: it.id, isError: it.success === false, text: clip(textOf(it.contentItems), 3000) }, seen(it)));
        break;
      }
      case 'webSearch':
        items.push({ kind: 'tool', uuid, id: it.id, name: 'WebSearch', summary: it.query || it.action?.query || '' });
        items.push({ kind: 'tool_result', uuid, toolUseId: it.id, isError: false, text: '' });
        break;
      case 'imageView':
        items.push({ kind: 'tool', uuid, id: it.id, name: 'ViewImage', summary: it.path || '' });
        items.push(withRefs({ kind: 'tool_result', uuid, toolUseId: it.id, isError: false, text: '' }, seen(it)));
        break;
      case 'imageGeneration':
        // A picture Codex made: part of the reply, full width.
        if (it.status !== 'failed') made(it);
        break;
      case 'collabAgentToolCall':
        // A spawned agent gets a row of its own (keyed by its thread); other calls to agents are tool steps.
        if (it.tool === 'spawnAgent' && it.receiverThreadIds?.length) { for (const tid of it.receiverThreadIds) items.push({ kind: 'agent', uuid: `${uuid}:${tid}`, id: tid, name: 'Agent', summary: oneLine(it.prompt || 'Agent', 100) }); break; }
        items.push({ kind: 'tool', uuid, id: it.id, name: 'Agent', summary: clip(it.prompt || String(it.tool || ''), 1500) });
        if (it.status && it.status !== 'inProgress') items.push({ kind: 'tool_result', uuid, toolUseId: it.id, isError: it.status === 'failed', text: '' });
        break;
      case 'subAgentActivity':
        if (it.kind === 'started' && it.agentThreadId) items.push({ kind: 'agent', uuid, id: it.agentThreadId, name: 'Agent', summary: it.agentPath || 'Agent' });
        break;
      case 'contextCompaction': {
        // A divider; Codex keeps no summary in the thread. Its time: when it finished (the item says, in
        // Codex 0.177), else the turn's start if it opened the turn, else the turn's end.
        const sec = turn.items[0] === it ? turn.startedAt : turn.completedAt;
        const at = it.completedAtMs || it.startedAtMs || (sec ? sec * 1000 : null);
        items.push({ kind: 'system', uuid, text: 'Conversation compacted', compact: { at, trigger: null, tokens: null, summary: null } });
        break;
      }
      case 'enteredReviewMode':
        items.push({ kind: 'system', uuid, text: 'Review started' });
        break;
      default: break;
    }
  }
  if (turn.status === 'failed' && turn.error?.message) items.push({ kind: 'system', uuid: turn.id + ':err', text: `Error: ${clip(turn.error.message, 600)}` });
  else if (turn.status === 'interrupted') items.push({ kind: 'system', uuid: turn.id + ':int', text: 'Interrupted' });
  return items;
}
