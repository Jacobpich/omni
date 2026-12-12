// Claude Remote — a private remote controller for this Mac's Claude Code account.
// Lists every Claude Code chat on this machine (desktop app + CLI), streams them live,
// and runs/resumes them locally on your own login. Phone/laptop connect over Tailscale.

import { promises as dnsPromises } from 'node:dns';
import http from 'node:http';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import { spawn, execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';
import { query, listSessions } from '@anthropic-ai/claude-agent-sdk';
import QRCode from 'qrcode';
import { CLAUDE_EFFORTS, ClaudeDefaults, cleanEffort } from './providers/effort.mjs';
import { CodexProvider, FLAVORS } from './providers/codex.mjs';
import { HttpError, withTimeout, pruneUploads, UPLOAD_DIR, projectOf, nameProjects, readHead } from './providers/common.mjs';
import { Assistants } from './providers/assistants.mjs';
import { AppHub } from './providers/apps.mjs';
import { Push, ChatWatcher } from './providers/push.mjs';
import { PermissionHook } from './providers/permhook.mjs';
import { Usage } from './providers/usage.mjs';
import { Accounts } from './providers/accounts.mjs';
import { setClaudeProjectDirs } from './providers/links.mjs';
import { findClaudeFolders } from './providers/claude-folders.mjs';
import { Suggestions, textKey } from './providers/suggest.mjs';
import { kindOf, claudeDecision, claudeForm, formResult, macPromptGate, MAC_AWAY_AFTER } from './providers/decisions.mjs';
import { ForgeVoice, ForgeVoiceLine, refuseUpgrade } from './providers/voice.mjs';
import { claudeImages, imageRefs, readImage } from './providers/images.mjs';
import { AgentTracker, AGENT_TOOLS, honestStatus } from './providers/subagents.mjs';
import { sdkCompacting, compactInfo, cleanSummary, CompactTrail } from './providers/compact.mjs';
import { Terminals } from './providers/terminal.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const HOME = os.homedir();
// Omni Connect (the Mac app) passes its own folder; a hand-run server uses ~/.claude-remote.
const DATA_DIR = process.env.OMNI_DATA_DIR || path.join(HOME, '.claude-remote');
// "connect" = a copy someone else runs: Claude goes only through their own Claude Code install and login.
const EDITION = process.env.OMNI_EDITION || 'personal';
const CONFIG_FILE = path.join(DATA_DIR, 'config.json');
const STATE_FILE = path.join(DATA_DIR, 'sessions.json');
// Which Claude Code to drive: OMNI_CLAUDE_BIN, else the copy that ships with the SDK (hand-run server),
// else the one installed on this Mac (Omni Connect, which doesn't bundle Claude Code).
// Claude Code binary. Looked up again whenever the one in use disappears (the Claude app updates its copy).
let cliCache = null;
function claudeCandidates() {
  const bundled = path.join(HERE, 'node_modules/@anthropic-ai/claude-agent-sdk-darwin-arm64/claude');
  const installed = [path.join(HOME, '.local/bin/claude'), path.join(HOME, '.claude/local/claude'), '/opt/homebrew/bin/claude', '/usr/local/bin/claude'];
  // The Claude desktop app keeps its own copy of Claude Code: …/Claude/claude-code/<version>/<build>/claude.app.
  const desktop = [];
  try {
    const root = path.join(HOME, 'Library/Application Support/Claude/claude-code');
    const vers = fs.readdirSync(root).filter((v) => /^\d+(\.\d+)*$/.test(v))
      .sort((a, b) => b.split('.').map(Number).reduce((r, n, i) => r || n - (a.split('.').map(Number)[i] || 0), 0));
    for (const v of vers) for (const b of fs.readdirSync(path.join(root, v))) desktop.push(path.join(root, v, b, 'claude.app/Contents/MacOS/claude'));
  } catch {}
  // Omni Connect drives the person's own, unmodified Claude Code (and its own sign-in), never the copy bundled with Omni.
  return [process.env.OMNI_CLAUDE_BIN, ...(EDITION === 'connect' ? [...installed, ...desktop] : [bundled, ...installed, ...desktop])];
}
function cliBin() {
  if (cliCache && fs.existsSync(cliCache)) return cliCache;
  for (const c of claudeCandidates()) { try { if (c && fs.statSync(c).isFile()) return (cliCache = c); } catch {} }
  // Installed somewhere else (npm global, nvm, …): ask the person's own shell, the way Terminal would find it.
  try {
    const out = execFileSync(process.env.SHELL || '/bin/zsh', ['-lic', 'command -v claude'],
      { timeout: 8000, stdio: ['ignore', 'pipe', 'ignore'] }).toString().trim().split('\n').pop();
    if (out && out.startsWith('/') && fs.statSync(out).isFile()) return (cliCache = out);
  } catch {}
  return 'claude';
}
const IDLE_CLOSE_MS = 5 * 60 * 1000; // hand idle chats back so the Mac app can resume them

fs.mkdirSync(DATA_DIR, { recursive: true });

// ---------- config ----------
function loadJSON(file, fallback) {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return fallback; }
}
function saveJSON(file, value) {
  const tmp = file + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(value, null, 2), { mode: 0o600 });
  fs.renameSync(tmp, file);
}
const config = loadJSON(CONFIG_FILE, {});
if (!config.token) config.token = crypto.randomBytes(24).toString('base64url');
if (!config.port) config.port = 8787;
saveJSON(CONFIG_FILE, config);
// Features that use the Mac owner's own Claude account directly (signing in to Claude from the phone).
// Only for the person's own hand-run copy; Omni Connect leaves it off (Anthropic's rules for apps).
const OWNER = EDITION !== 'connect' && config.ownerFeatures !== false;
const accounts = new Accounts({ config, save: () => saveJSON(CONFIG_FILE, config) });
if (process.env.CR_PORT) config.port = Number(process.env.CR_PORT); // test instances

// ---------- Claude accounts ----------
// A Mac can run Claude Code under more than one account, each with its own folder (CLAUDE_CONFIG_DIR):
// say Personal and Work. With "Separate Claude accounts" on (Omni Connect › Settings › AI tools), each account
// is its own app in Omni, with its own tab, chats, sign-in and usage. config.json keeps the setting:
//   "claudeAccountsOn": true,
//   "claudeAccounts": [
//     { "name": "Claude Personal", "short": "Personal", "dir": "~/…/Personal/cli-data", "appDir": "~/…/Personal/desktop-data" },
//     { "id": "claude-work", "name": "Claude Work", "short": "Work", "dir": "~/…/Work/cli-data", "appDir": "~/…/Work/desktop-data" } ]
// `dir` is the account's Claude Code folder, written exactly as its CLAUDE_CONFIG_DIR (Claude Code keys its
// sign-in to that exact path). `appDir` is the Claude desktop app's data folder for that account, if it has one.
// The first account is "claude" and keeps plain chat ids; the others are "claude-…" and their chat ids
// start with "<id>:". Without claudeAccountsOn (older configs), a non-empty list counts as on.
// Off, there is one Claude account in ~/.claude, run with this server's own environment, as Omni always has.
const DEFAULT_CLAUDE_DIR = path.join(HOME, '.claude');
const expandHome = (p) => (typeof p === 'string' && p.startsWith('~/') ? path.join(HOME, p.slice(2)) : p);
const listedAccounts = Array.isArray(config.claudeAccounts) ? config.claudeAccounts.filter((a) => a && a.dir) : [];
const ACCOUNTS_ON = listedAccounts.length > 0 && (typeof config.claudeAccountsOn === 'boolean' ? config.claudeAccountsOn : true);
/// An account's app id: "claude" for the first, "claude-<its id, short name or name>" for the others.
function claudeAccountId(a, i, taken) {
  let id = i === 0 ? 'claude' : String(a.id || a.short || a.name || '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
  if (i > 0 && !id.startsWith('claude-')) id = 'claude-' + (id.replace(/^claude/, '') || i + 1);
  if (taken.includes(id)) id += '-' + (i + 1);
  return id;
}
const CLAUDE_ACCOUNTS = (() => {
  const out = [];
  for (const [i, a] of (ACCOUNTS_ON ? listedAccounts : [{ name: 'Claude' }]).entries()) {
    const id = claudeAccountId(a, i, out.map((x) => x.id));
    const dir = a.dir ? expandHome(String(a.dir)) : DEFAULT_CLAUDE_DIR;
    // ~/.claude is Claude Code's own default: it runs without CLAUDE_CONFIG_DIR, so it finds its usual sign-in.
    const custom = path.resolve(dir) !== DEFAULT_CLAUDE_DIR;
    const appDir = a.appDir ? expandHome(String(a.appDir)) : (i === 0 ? path.join(HOME, 'Library/Application Support/Claude') : null);
    out.push({
      id, prefix: i === 0 ? '' : id + ':', name: String(a.name || (i === 0 ? 'Claude' : id)), short: a.short ? String(a.short) : null,
      dir, custom, ownApp: !!a.appDir, liveDir: path.join(dir, 'sessions'), projectsDir: path.join(dir, 'projects'),
      desktopDir: appDir ? path.join(appDir, 'claude-code-sessions') : null,
    });
  }
  return out;
})();
const CLAUDE_BY_ID = new Map(CLAUDE_ACCOUNTS.map((a) => [a.id, a]));
const isClaudeApp = (pid) => CLAUDE_BY_ID.has(pid);
/// The account a Claude chat id belongs to ("claude-work:<uuid>" → Work; a plain uuid → the first account).
function accountOf(id) {
  const i = String(id).indexOf(':');
  if (i < 0) return CLAUDE_ACCOUNTS[0];
  const a = CLAUDE_BY_ID.get(String(id).slice(0, i));
  return a?.prefix ? a : null;
}
/// The id Claude Code itself uses for a chat (no account prefix).
const rawId = (id) => { const i = String(id).indexOf(':'); return i < 0 ? String(id) : String(id).slice(i + 1); };
/// Environment for a Claude Code run in this account: this Mac's own login for that account.
/// With one account, Claude Code gets this server's environment as it is.
function claudeEnv(acct) {
  const env = childEnv();
  if (ACCOUNTS_ON) { if (acct.custom) env.CLAUDE_CONFIG_DIR = acct.dir; else delete env.CLAUDE_CONFIG_DIR; }
  return env;
}
/// Display name of any app (Claude accounts, Codex, Forge).
function appLabel(pid) {
  if (CLAUDE_BY_ID.has(pid)) return CLAUDE_BY_ID.get(pid).name;
  return pid === 'codex' ? 'Codex' : pid === 'forge' ? 'Forge' : 'Claude';
}
// Claude Code reads its folder from CLAUDE_CONFIG_DIR, so with separate accounts each one's chat list is read
// in a worker thread with that account's environment. With one account it's read right here.
const listWorkers = new Map();
function listClaudeSessions(acct, opts) {
  if (!ACCOUNTS_ON) return listSessions(opts).catch(() => []);
  let w = listWorkers.get(acct.id);
  if (!w) {
    const env = { ...process.env };
    if (acct.custom) env.CLAUDE_CONFIG_DIR = acct.dir; else delete env.CLAUDE_CONFIG_DIR;
    const worker = new Worker(new URL('./providers/claude-list.mjs', import.meta.url), { env });
    worker.unref();
    w = { worker, seq: 0, waiting: new Map() };
    worker.on('message', ({ seq, list, error }) => { const r = w.waiting.get(seq); w.waiting.delete(seq); r?.(error ? [] : list); });
    worker.on('error', (e) => { console.log(`chat list (${acct.name}): ${e.message}`); listWorkers.delete(acct.id); for (const r of w.waiting.values()) r([]); });
    listWorkers.set(acct.id, w);
  }
  const seq = ++w.seq;
  return withTimeout(new Promise((r) => { w.waiting.set(seq, r); w.worker.postMessage({ seq, opts }); }), 15000, []);
}
if (ACCOUNTS_ON) setClaudeProjectDirs(CLAUDE_ACCOUNTS.map((a) => ({ prefix: a.prefix, dir: a.projectsDir })));

/// The setting as config.json has it (the server goes by it from its next start), with the Claude Code
/// folders found on this Mac to pick from. Omni Connect shows it in Settings › AI tools.
function claudeAccountsSetting() {
  const list = Array.isArray(config.claudeAccounts) ? config.claudeAccounts.filter((a) => a && a.dir) : [];
  return {
    on: typeof config.claudeAccountsOn === 'boolean' ? config.claudeAccountsOn : list.length > 0,
    accounts: list.map((a) => ({ name: String(a.name || ''), short: a.short ? String(a.short) : null, dir: expandHome(String(a.dir)), appDir: a.appDir ? expandHome(String(a.appDir)) : null })),
    found: findClaudeFolders(HOME),
  };
}
/// Checks and saves { on, accounts: [{ name, short, dir, appDir }] } from Omni Connect.
function saveClaudeAccounts(b) {
  const bad = (error) => { throw new HttpError(400, { error }); };
  if (typeof b?.on !== 'boolean') bad('Say whether separate Claude accounts are on.');
  if (!Array.isArray(b.accounts) || b.accounts.length > 8) bad('Send a list of up to 8 accounts.');
  const isDir = (d) => { try { return fs.statSync(d).isDirectory(); } catch { return false; } };
  const same = (x, y) => path.resolve(expandHome(String(x))) === path.resolve(expandHome(String(y)));
  const old = Array.isArray(config.claudeAccounts) ? config.claudeAccounts.filter((a) => a && a.dir) : [];
  const list = [], ids = [];
  for (const [i, a] of b.accounts.entries()) {
    if (!a || typeof a !== 'object') bad(`Account ${i + 1} isn't readable.`);
    const text = (k) => (a[k] == null ? '' : typeof a[k] === 'string' ? a[k].trim() : bad(`Account ${i + 1}: ${k} should be text.`));
    const name = text('name'), short = text('short'), dir = expandHome(text('dir')), appDir = expandHome(text('appDir'));
    if (!name || name.length > 60) bad(`Give account ${i + 1} a name of up to 60 characters.`);
    if (short.length > 24) bad(`${name}: keep the short label to 24 characters.`);
    if (!path.isAbsolute(dir)) bad(`${name}: choose its Claude Code folder.`);
    if (appDir && !path.isAbsolute(appDir)) bad(`${name}: the Claude app folder needs a full path.`);
    if (b.on && !isDir(dir)) bad(`${name}: there's no folder at ${dir}.`);
    if (b.on && appDir && !isDir(appDir)) bad(`${name}: there's no folder at ${appDir}.`);
    if (list.some((x) => same(x.dir, dir))) bad(`Two accounts use ${dir}.`);
    // An account keeps its id when it's renamed, since its chats' ids start with it.
    const kept = old.find((o) => same(o.dir, dir))?.id || (ACCOUNTS_ON ? CLAUDE_ACCOUNTS.find((r) => r.prefix && same(r.dir, dir))?.id : null);
    const id = claudeAccountId({ id: kept, name, short }, i, ids);
    ids.push(id);
    list.push({ ...(kept || i > 0 ? { id: kept || id } : {}), name, ...(short ? { short } : {}), dir, ...(appDir ? { appDir } : {}) });
  }
  if (b.on && !list.length) bad('Add an account, or turn separate accounts off.');
  config.claudeAccountsOn = b.on;
  config.claudeAccounts = list;
  saveJSON(CONFIG_FILE, config);
  console.log(`Claude accounts: ${b.on ? `on, ${list.length}` : 'off'} from the next start`);
}
const remoteState = loadJSON(STATE_FILE, { sessions: {} });
const saveState = () => saveJSON(STATE_FILE, remoteState);
// HTTPS addresses `tailscale serve` may forward to this server (iPhone installs need HTTPS). They're only
// guesses: the app hub checks one really reaches it before handing out links. config.publicURL is used as is.
let tsNameCache;
const publicGuesses = () => {
  const out = [];
  // The Tailscale CLI often can't answer when this runs as a background service, so the name is kept once
  // known, and the address the old install page used is tried too.
  const d = tsNameCache || (tsNameCache = tailscaleDNS());
  if (d) out.push(`https://${d}/clauderemote`);
  try {
    const m = fs.readFileSync(path.join(DATA_DIR, 'ota', 'manifest.plist'), 'utf8').match(/<string>(https:\/\/[^<]+?)\/ota\/[^<]*\.ipa<\/string>/);
    if (m) out.push(m[1]);
  } catch {}
  return out;
};
const hub = new AppHub({ dataDir: DATA_DIR, port: config.port, publicURL: () => config.publicURL, guesses: publicGuesses });
// Forge's voice line (Aster), if this Mac runs one: its conversation (Assistants › Aster) and calls to her
// both go through here. It listens on one address (the Tailscale one, 127.0.0.1 or FORGE_BIND_HOST);
// `forgeVoiceHost` in config.json points elsewhere.
const voiceLine = new ForgeVoiceLine({ configHost: () => config.forgeVoiceHost, tailscaleIP: () => tailscaleIP() });
const forgeVoice = new ForgeVoice({ line: voiceLine });
const assistants = new Assistants({ dataDir: DATA_DIR, voiceLine });
// Warm the app hub (scan, phone check, posted links) so the first Apps open doesn't wait for it.
setTimeout(() => hub.list({ fresh: true }).catch(() => {}), 3000);
// Chats removed from Omni's list (their files stay on the Mac).
const hiddenChats = () => (remoteState.hidden ||= {});
// The permission mode picked for each chat (Ask first, Auto, Bypass…), kept so it survives restarts and updates.
const chatModes = () => (remoteState.modes ||= {});
function rememberMode(id, mode) {
  if (!id || !mode || chatModes()[id] === mode) return;
  chatModes()[id] = mode; saveState();
}
// The model picked for each chat (the model button under the message box): every later message uses it,
// whichever phone, Mac or browser sends it. Codex profiles are only picked when a chat starts, so they're not kept.
const chatModels = () => (remoteState.models ||= {});
function rememberModel(id, model) {
  model = typeof model === 'string' ? model.trim() : '';
  if (!id || !model || model.startsWith('profile:') || chatModels()[id] === model) return;
  chatModels()[id] = model; saveState();
}
// The effort picked beside it, and Claude Code's Ultracode switch: kept for the chat in the same way.
const chatEfforts = () => (remoteState.efforts ||= {});
const chatUltracode = () => (remoteState.ultracode ||= {});
function rememberEffort(id, { effort, ultracode } = {}) {
  effort = cleanEffort(effort);
  if (!id) return;
  let changed = false;
  if (effort && chatEfforts()[id] !== effort) { chatEfforts()[id] = effort; changed = true; }
  if (typeof ultracode === 'boolean' && !!chatUltracode()[id] !== ultracode) {
    if (ultracode) chatUltracode()[id] = true; else delete chatUltracode()[id];
    changed = true;
  }
  if (changed) saveState();
}
/// What was picked for a chat, as the phone gets it with the chat.
const picks = (id) => ({ chosenModel: chatModels()[id] || null, chosenEffort: chatEfforts()[id] || null, ultracode: !!chatUltracode()[id] });
// App Store Connect API key IDs look like push keys but can't push; listed here so they're never adopted.
const ascKeyId = config.ascKeyId || null;
const usage = new Usage({ claudeBin: () => cliBin(), claudeAccounts: ACCOUNTS_ON ? CLAUDE_ACCOUNTS.map((a) => ({ id: a.id, custom: a.custom, dir: a.dir })) : null });
const push = new Push({ dataDir: DATA_DIR, skipKeyIds: [ascKeyId], teamId: config.push?.teamId, topic: config.push?.topic });
// Omni Connect answers the hook first; the personal server is the fallback.
// Claude Code's guess at your next message, gray in the message box.
// Off unless turned on (Settings › "Suggest my next message"): each guess is an extra model request per turn.
const suggestOn = () => config.suggestions === true;
const suggestions = new Suggestions({ enabled: suggestOn() });
const permHook = new PermissionHook({ port: config.port, rank: EDITION === 'connect' ? 1 : 2, settingsFiles: ACCOUNTS_ON ? CLAUDE_ACCOUNTS.map((a) => path.join(a.dir, 'settings.json')) : null });
permHook.start();
// Terminal: a shell on this Mac from a paired device (providers/terminal.mjs). config.json's `terminal` is the
// "Allow Terminal from paired devices" switch in Omni Connect › Settings › Phone; it's off unless set to true.
const terminalAllowed = () => config.terminal === true;
const terminals = new Terminals({ allowed: terminalAllowed, idleMs: Number(process.env.OMNI_TERMINAL_IDLE_MS) || undefined });

// Child processes must use this Mac's own Claude Code login, not the desktop app's private proxy.
function childEnv() {
  const env = { ...process.env };
  for (const k of Object.keys(env)) {
    if (k === 'CLAUDECODE' || k.startsWith('CLAUDE_CODE_') || k.startsWith('CLAUDE_AGENT_SDK') ||
        k === 'ANTHROPIC_BASE_URL' || k === 'CLAUDE_PID' || k === 'CLAUDE_EFFORT' || k.startsWith('CLAUDE_PREVIEW')) delete env[k];
  }
  env.PATH = [path.join(HOME, '.local/bin'), '/opt/homebrew/bin', '/usr/local/bin', env.PATH || '/usr/bin:/bin'].join(':');
  return env;
}

// ---------- event bus (SSE) ----------
const clients = new Set(); // {res, session}
function emit(event, data, sessionId = null) {
  const line = `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`;
  for (const c of clients) {
    if (sessionId === null || c.session === sessionId || c.stream === sessionId || event === 'approval') c.res.write(line);
  }
}
setInterval(() => { for (const c of clients) c.res.write(': ping\n\n'); }, 20000);

// ---------- session index ----------
function pidAlive(pid) { try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; } }

/// Claude Code processes running on this Mac, by chat id (with its account prefix), across every account.
function liveProcesses() {
  const out = new Map();
  for (const acct of CLAUDE_ACCOUNTS) {
    let files = [];
    try { files = fs.readdirSync(acct.liveDir).filter(f => /^\d+\.json$/.test(f)); } catch {}
    for (const f of files) {
      const rec = loadJSON(path.join(acct.liveDir, f), null);
      if (!rec?.sessionId || !rec.pid || !pidAlive(rec.pid)) continue;
      if (String(rec.entrypoint || '').startsWith('sdk')) continue;
      const id = acct.prefix + rec.sessionId;
      const prev = out.get(id);
      if (prev && prev.updatedAt > (rec.updatedAt || 0)) continue;
      out.set(id, { pid: rec.pid, status: rec.status || 'idle', waitingFor: rec.waitingFor || null, since: rec.statusUpdatedAt || 0, entrypoint: rec.entrypoint || '', updatedAt: rec.updatedAt || 0, name: rec.name, startedAt: rec.startedAt || 0 });
    }
  }
  return out;
}

/// Every Claude desktop app chat record file, with the account it belongs to.
function* desktopFiles() {
  for (const acct of CLAUDE_ACCOUNTS) {
    if (!acct.desktopDir) continue;
    let users = [];
    try { users = fs.readdirSync(acct.desktopDir); } catch { continue; }
    for (const u of users) {
      let orgs = [];
      try { orgs = fs.readdirSync(path.join(acct.desktopDir, u)); } catch { continue; }
      for (const o of orgs) {
        const dir = path.join(acct.desktopDir, u, o);
        let files = [];
        try { files = fs.readdirSync(dir).filter(f => f.startsWith('local_') && f.endsWith('.json')); } catch { continue; }
        for (const f of files) yield { acct, file: path.join(dir, f) };
      }
    }
  }
}

/// The desktop app's chats, by chat id (with its account prefix).
function desktopRecords() {
  const out = new Map();
  for (const { acct, file } of desktopFiles()) {
    const r = loadJSON(file, null);
    if (!r?.cliSessionId) continue;
    out.set(acct.prefix + r.cliSessionId, {
      title: r.title, cwd: r.cwd, archived: !!r.isArchived, model: r.model, effort: r.effort,
      permissionMode: r.permissionMode, lastActivity: r.lastActivityAt || r.createdAt, createdAt: r.createdAt,
      desktopId: acct.prefix + r.sessionId, spawnedFrom: r.spawnedFrom?.sessionId ? acct.prefix + r.spawnedFrom.sessionId : null,
      forkedFrom: r.forkedFromSessionId ? acct.prefix + r.forkedFromSessionId : null, originCwd: r.originCwd || null,
      // What the desktop app's sidebar shows: a one-line summary of the last turn, and when the chat was last looked at.
      preview: r.postTurnSummary?.status_detail || null, outcome: r.postTurnSummary?.status_category || null,
      needsAction: r.postTurnSummary?.needs_action || null, seenAt: r.lastFocusedAt || null, turnEndAt: r.lastTurnEdgeAt || null,
    });
  }
  return out;
}

let indexCache = { at: 0, list: [] };
let indexBuilding = null;
async function sessionIndex(force = false) {
  if (!force && Date.now() - indexCache.at < 2500) return indexCache.list;
  if (indexBuilding) return indexBuilding;
  indexBuilding = (async () => {
    // Codex and Forge lists come from their own app-servers; a slow or missing one never blocks the rest.
    const [claude, ...others] = await Promise.all([
      claudeIndex(),
      ...PROVIDER_LIST.map((p) => withTimeout(p.list().catch((e) => { p.lastListError = e.message; return p.lastList || []; }), 6000, p.lastList || [])
        .then((l) => (p.lastList = l))),
    ]);
    // Throwaway chats that test scripts make in temp folders (e.g. model benchmarks) aren't the user's
    // chats: keep them out of the list unless config.showTempChats is set.
    const isTemp = (s) => /^\/(private\/)?(tmp|var\/folders)\//.test(s.cwd || '');
    const list = claude.concat(...others.map((l) => config.showTempChats ? l : l.filter((s) => !isTemp(s) || s.live)));
    list.sort((a, b) => (b.lastActivity || 0) - (a.lastActivity || 0));
    nameProjects(list);
    indexCache = { at: Date.now(), list };
    return list;
  })();
  try { return await indexBuilding; } finally { indexBuilding = null; }
}
async function claudeIndex() {
  const lists = await Promise.all(CLAUDE_ACCOUNTS.map((a) => listClaudeSessions(a, { includeProgrammatic: true })
    .then((l) => (Array.isArray(l) ? l : []).map((s) => ({ ...s, id: a.prefix + s.sessionId })))));
  const [desk, live] = [desktopRecords(), liveProcesses()];
  const byId = new Map();
  for (const s of lists.flat()) {
    byId.set(s.id, {
      id: s.id, title: s.customTitle || s.summary || s.firstPrompt || 'Untitled', cwd: s.cwd,
      lastActivity: s.lastModified, createdAt: s.createdAt, archived: !!s.archived, source: 'cli', branch: s.gitBranch,
    });
  }
  for (const [id, d] of desk) {
    const base = byId.get(id) || { id };
    byId.set(id, { ...base, id, title: d.title || base.title, cwd: d.cwd || base.cwd, archived: d.archived,
      lastActivity: Math.max(d.lastActivity || 0, base.lastActivity || 0), createdAt: d.createdAt || base.createdAt,
      source: 'desktop', model: d.model, effort: d.effort, permissionMode: d.permissionMode,
      preview: d.preview, outcome: d.outcome, needsAction: d.needsAction, seenAt: d.seenAt, turnEndAt: d.turnEndAt });
  }
  // The desktop app nests a chat under the chat that started (or forked) it; record ids are local_…, ours are
  // CLI ids. A chat another chat launched also says so in the first line of its transcript, which covers an
  // account without the desktop app.
  const cliOf = new Map([...desk].map(([cli, d]) => [d.desktopId, cli]));
  for (const [id, d] of desk) {
    const parent = cliOf.get(d.spawnedFrom) || cliOf.get(d.forkedFrom);
    if (parent && parent !== id && byId.has(id)) byId.get(id).parentId = parent;
  }
  for (const s of byId.values()) {
    if (s.parentId || !s.cwd) continue;
    const parent = launchedBy(s.id, s.cwd);
    if (parent && parent !== s.id) s.parentId = parent;
  }
  for (const [id, r] of Object.entries(remoteState.sessions)) {
    if (!accountOf(id)) continue;   // an account no longer in config.json
    const base = byId.get(id) || { id, cwd: r.cwd, lastActivity: r.createdAt, createdAt: r.createdAt };
    byId.set(id, { ...base, title: r.title || base.title, source: base.source === 'desktop' ? 'desktop' : 'remote', model: base.model || r.model, effort: base.effort || r.effort || undefined });
  }
  const list = [];
  for (const s of byId.values()) {
    const runner = runners.get(s.id);
    const lp = live.get(s.id);
    if (runner && !runner.closed) s.live = { owner: 'remote', status: runner.state, ...runner.bgInfo() };
    else if (lp) s.live = { owner: lp.entrypoint.includes('desktop') ? 'desktop' : 'cli', pid: lp.pid, since: lp.since || null,
      // Claude writes "waiting" (with what for: a permission dialog, a question…) when it's stopped on the person.
      status: lp.status === 'busy' ? 'running' : lp.status === 'waiting' ? 'needs_you' : 'idle', detail: lp.status === 'waiting' ? lp.waitingFor : null };
    else s.live = null;
    if (lp && (s.live?.status === 'running' || s.live?.status === 'idle') && s.live.owner !== 'remote') honestLive(s.live, s.id, lp, s.cwd);
    if ((runner?.pending.size || pendingApprovals(s.id)) && s.live) s.live.status = 'needs_you';
    s.permissionMode = (runner && !runner.closed && runner.permissionMode) || chatModes()[s.id] || s.permissionMode || null;
    if (s.title) s.title = String(s.title).replace(/\s+/g, ' ').slice(0, 140);
    const acct = accountOf(s.id) || CLAUDE_ACCOUNTS[0];
    s.provider = acct.id;
    if (CLAUDE_ACCOUNTS.length > 1) s.providerName = acct.name;
    // `project` is the chat's folder name, as it has always been. `repo` and `projectPath` are its project (its
    // git repo, or the folder), for the By project list; a desktop chat that moved into a worktree remembers the
    // folder it started in.
    s.project = s.cwd ? path.basename(s.cwd) || s.cwd : null;
    const proj = projectOf(desk.get(s.id)?.originCwd || s.cwd);
    s.repo = proj?.name || null;
    s.projectPath = proj?.path || null;
    list.push(s);
  }
  return list;
}

/// The chat that launched this one, from the "derived-from" line Claude Code writes first in a launched
/// chat's transcript. Read once per chat.
const launchedFrom = new Map(); // chat id -> parent chat id or null
function launchedBy(id, cwd) {
  if (launchedFrom.has(id)) return launchedFrom.get(id);
  const acct = accountOf(id);
  if (!acct) return null;
  // Claude Code keeps a chat's transcript in a folder named after its working folder.
  const file = path.join(acct.projectsDir, cwd.replace(/[^a-zA-Z0-9]/g, '-'), rawId(id) + '.jsonl');
  const head = readHead(file);
  if (!head) { if (!fs.existsSync(file)) launchedFrom.set(id, null); return null; }
  let parent = null;
  try {
    const first = JSON.parse(head.slice(0, head.indexOf('\n')));
    const from = first.type === 'derived-from' && (first.sessions || []).find((x) => x.via === 'launch' || x.via === 'fork');
    if (from?.id) parent = acct.prefix + from.id;
  } catch {}
  launchedFrom.set(id, parent);
  return parent;
}

// ---------- transcript normalization ----------
const REMINDER_RE = /<system-reminder>[\s\S]*?<\/system-reminder>/g;
function cleanUserText(t) {
  return String(t)
    .replace(REMINDER_RE, '')
    .replace(/<task-notification>[\s\S]*?<\/task-notification>/g, '')
    .replace(/<(ide_selection|ide_opened_file|user-prompt-submit-hook)>[\s\S]*?<\/\1>/g, '')
    .replace(/<command-(name|message|args)>[\s\S]*?<\/command-\1>/g, (m) => m.replace(/<\/?command-\w+>/g, ''))
    .replace(/<local-command-stdout>[\s\S]*?<\/local-command-stdout>/g, '')
    .trim();
}
function clip(s, n) { s = String(s ?? ''); return s.length > n ? s.slice(0, n) + `\n… (${s.length - n} more chars)` : s; }
function toolSummary(name, input = {}) {
  const i = input || {};
  switch (name) {
    case 'Bash': return i.description ? `${i.description}\n$ ${i.command}` : `$ ${i.command}`;
    case 'Read': case 'Write': case 'Edit': case 'NotebookEdit': return i.file_path || i.notebook_path || '';
    case 'Glob': case 'Grep': return `${i.pattern || ''}${i.path ? '  in ' + i.path : ''}`;
    case 'WebFetch': return i.url || '';
    case 'WebSearch': return i.query || '';
    case 'Agent': case 'Task': return i.description || i.prompt?.slice(0, 200) || '';
    case 'TodoWrite': return (i.todos || []).map(t => `${t.status === 'completed' ? '✓' : t.status === 'in_progress' ? '▸' : '○'} ${t.content}`).join('\n');
    default: {
      const s = JSON.stringify(i);
      return s.length > 300 ? s.slice(0, 300) + '…' : s;
    }
  }
}
// Approval cards show what will actually change, not just the file name.
function approvalSummary(name, i = {}) {
  if (name === 'Write') return `${i.file_path}\n\n${i.content ?? ''}`;
  if (name === 'Edit') return `${i.file_path}\n\n- ${String(i.old_string ?? '').split('\n').join('\n- ')}\n+ ${String(i.new_string ?? '').split('\n').join('\n+ ')}`;
  if (name === 'MultiEdit') return `${i.file_path}\n\n` + (i.edits || []).map(e => `- ${e.old_string}\n+ ${e.new_string}`).join('\n\n');
  return toolSummary(name, i);
}
function resultText(content) {
  if (typeof content === 'string') return content;
  if (Array.isArray(content)) return content.map(c => c.type === 'text' ? c.text : c.type === 'image' ? '[image]' : '').join('\n');
  return '';
}
/// Transcript messages as chat items. Pictures become references (providers/images.mjs): a tool's result
/// carries `imageRefs` for the images it returned, and your message for the ones you attached.
function normalize(messages, chatId) {
  const items = [];
  for (const m of messages) {
    const msg = m.message || {};
    if (m.type === 'system') {
      const t = msg.content || msg.subtype || '';
      // A compaction stays a "system" note for apps that don't know `compact`; newer ones draw it as a divider.
      if (m.compact) items.push({ kind: 'system', uuid: m.uuid, text: 'Conversation compacted', compact: m.compact });
      else if (typeof t === 'string' && t && !/^\s*$/.test(t)) items.push({ kind: 'system', uuid: m.uuid, text: clip(cleanUserText(t), 600) });
      continue;
    }
    if (m.parent_tool_use_id) continue; // subagent internals
    const content = typeof msg.content === 'string' ? [{ type: 'text', text: msg.content }] : (msg.content || []);
    if (m.type === 'user') {
      const texts = [];
      let images = 0;
      const pics = chatId && m.uuid ? claudeImages(m) : [];
      const refs = (owner) => (pics.length ? imageRefs(pics, chatId, m.uuid, (p) => p.owner === owner) : []);
      for (const c of content) {
        if (c.type === 'text') { const t = cleanUserText(c.text); if (t) texts.push(t); }
        else if (c.type === 'image') images++;
        else if (c.type === 'tool_result') {
          const r = refs(c.tool_use_id);
          items.push({ kind: 'tool_result', uuid: m.uuid, toolUseId: c.tool_use_id, isError: !!c.is_error, text: clip(resultText(c.content), 3000), ...(r.length ? { imageRefs: r } : {}) });
        }
      }
      const mine = images ? refs('user') : [];
      if (texts.length || images) items.push({ kind: 'user', uuid: m.uuid, text: texts.join('\n\n'), images, ...(mine.length ? { imageRefs: mine } : {}) });
    } else if (m.type === 'assistant') {
      for (const c of content) {
        if (c.type === 'text' && c.text?.trim()) items.push({ kind: 'assistant', uuid: m.uuid, text: c.text });
        else if (c.type === 'tool_use') items.push({ kind: AGENT_TOOLS.has(c.name) ? 'agent' : 'tool', uuid: m.uuid, id: c.id, name: c.name, summary: clip(toolSummary(c.name, c.input), 1500) });
      }
    }
  }
  return items;
}

// Incremental JSONL reader: only new bytes are parsed after the first read. Lines are picked out of the raw
// bytes, so lines no chat item comes from are never decoded; lines holding pictures are remembered by where they
// sit in the file, so a picture is read back from there instead of being kept in memory.
const tcache = new Map(); // id -> { file, offset, rest: Buffer, items, pictures: Map(message uuid -> [position, length]), agents: AgentTracker }
const LINE_KEYS = ['"type":"user"', '"type":"assistant"', 'compact_boundary', '"queued_command"'].map((k) => Buffer.from(k));
const IMAGE_KEY = Buffer.from('"type":"image"');
const QUEUE_KEY = Buffer.from('{"type":"queue-operation"');   // notifications and hand-backs, for the sub-agent rows
function entryToMessage(d, sidechain = false) {
  if (!d || (d.isSidechain && !sidechain) || d.isMeta || d.isCompactSummary) return null;
  // Slash commands run on the chat (e.g. a model switch from the phone) show as a small note, not as your message.
  if (d.type === 'user' && typeof d.message?.content === 'string') {
    const c = d.message.content.trim();
    if (c.startsWith('<command-name>') || c.startsWith('<local-command-caveat>')) return null;
    // A command's output, or its error (a /compact that failed says why), is a note too.
    const m = c.match(/^<local-command-(?:stdout|stderr)>([\s\S]*)<\/local-command-(?:stdout|stderr)>$/);
    if (m) return m[1].trim() ? { type: 'system', uuid: d.uuid, message: { content: m[1].replace(/`/g, '').trim() }, parent_tool_use_id: null } : null;
  }
  if (d.type === 'user' || d.type === 'assistant') return { type: d.type, uuid: d.uuid, message: d.message, parent_tool_use_id: null };
  // A message you sent while Claude was working, taken in mid-turn: Claude Code keeps it as a queued command,
  // not as a user message, so without this it vanished from the chat once you left and came back.
  if (d.type === 'attachment' && d.attachment?.type === 'queued_command' && d.attachment.commandMode === 'prompt') {
    const p = d.attachment.prompt;
    if (typeof p !== 'string' && !Array.isArray(p)) return null;
    if (!sidechain && typeof p === 'string' && p.trimStart().startsWith('<agent-message')) return null;   // a sub-agent's report, shown on its row
    return { type: 'user', uuid: d.uuid, message: { role: 'user', content: p }, parent_tool_use_id: null };
  }
  if (d.type === 'system' && d.subtype === 'compact_boundary') return { type: 'system', uuid: d.uuid, message: { content: 'Conversation compacted' }, compact: compactInfo(d), parent_tool_use_id: null };
  return null;
}
/**
 * A transcript line as a chat message, minding compaction (providers/compact.mjs): the summary after a
 * boundary goes on its divider, and what compaction leaves behind ("No response requested.", /compact's own
 * "Compacted" note) is left out. `c` is the transcript's cache entry (its trail and items); `msgs` this read's.
 */
function transcriptMessage(c, d, msgs, sidechain = false) {
  const role = c.trail.add(d);
  if (role === 'filler' || role === 'leftover') return null;
  if (role === 'summary') { attachSummary(c, msgs, cleanSummary(d.message?.content)); return null; }
  return entryToMessage(d, sidechain);
}
function attachSummary(c, msgs, summary) {
  if (!summary) return;
  for (let i = msgs.length - 1; i >= Math.max(0, msgs.length - 30); i--) {
    if (msgs[i].compact) { msgs[i].compact.summary ||= summary; return; }
  }
  // The boundary came in an earlier read: change its divider and have the watcher send it again.
  for (let i = c.items.length - 1; i >= Math.max(0, c.items.length - 30); i--) {
    const it = c.items[i];
    if (!it.compact) continue;
    if (!it.compact.summary) { c.items[i] = { ...it, compact: { ...it.compact, summary } }; c.changedFrom = Math.min(c.changedFrom ?? i, i); }
    return;
  }
}
function readTranscriptSync(id) {
  let c = tcache.get(id);
  if (!c || !c.file) {
    const file = transcriptFile(id);
    if (!file) return [];
    c = { file, offset: 0, rest: Buffer.alloc(0), items: [], pictures: new Map(), agents: new AgentTracker(), trail: new CompactTrail() };
    tcache.set(id, c);
    if (tcache.size > 40) tcache.delete(tcache.keys().next().value);
  }
  let st; try { st = fs.statSync(c.file); } catch { return c.items; }
  if (st.size < c.offset) { c.offset = 0; c.rest = Buffer.alloc(0); c.items = []; c.pictures = new Map(); c.agents = new AgentTracker(); c.trail = new CompactTrail(); c.changedFrom = 0; }
  if (st.size > c.offset) {
    const buf = Buffer.alloc(st.size - c.offset);
    const fd = fs.openSync(c.file, 'r');
    try { fs.readSync(fd, buf, 0, buf.length, c.offset); } finally { fs.closeSync(fd); }
    const base = c.offset - c.rest.length;   // where `all` starts in the file
    c.offset = st.size;
    const all = c.rest.length ? Buffer.concat([c.rest, buf]) : buf;
    const lastNL = all.lastIndexOf(10);
    if (lastNL === -1) { c.rest = all; return c.items; }
    c.rest = all.subarray(lastNL + 1);
    const msgs = [];
    for (let start = 0; start < lastNL;) {
      let nl = all.indexOf(10, start);
      if (nl === -1 || nl > lastNL) nl = lastNL;
      const line = all.subarray(start, nl);
      const queued = line.subarray(0, QUEUE_KEY.length).equals(QUEUE_KEY);
      if (line.length && (queued || LINE_KEYS.some((k) => line.includes(k)))) {
        try {
          const d = JSON.parse(line.toString('utf8'));
          c.agents.add(d);
          const m = queued ? (c.trail.add(d), null) : transcriptMessage(c, d, msgs);
          if (m) {
            msgs.push(m);
            if (m.uuid && line.includes(IMAGE_KEY)) c.pictures.set(m.uuid, [base + start, nl - start]);
          }
        } catch {}
      }
      start = nl + 1;
    }
    if (msgs.length) c.items.push(...normalize(msgs, id));
  }
  return c.items;
}
/// Picture `n` of a transcript message (its place in claudeImages), read back from the transcript.
async function claudeImage(id, uuid, n) {
  readTranscriptSync(id);
  const c = tcache.get(id);
  const at = c?.pictures?.get(uuid);
  if (!at) return null;
  const buf = Buffer.alloc(at[1]);
  const fh = await fsp.open(c.file, 'r');
  try { await fh.read(buf, 0, at[1], at[0]); } finally { await fh.close(); }
  let m = null;
  try { m = entryToMessage(JSON.parse(buf.toString('utf8'))); } catch { return null; }
  return m?.uuid === uuid ? claudeImages(m)[n] || null : null;
}
async function readTranscript(id) { return readTranscriptSync(id); }

// Watch a session's JSONL for changes while someone is viewing it.
const watchers = new Map(); // id -> {count, timer, mtime, len}
function transcriptFile(id) {
  const acct = accountOf(id);
  if (!acct) return null;
  const proj = acct.projectsDir, raw = rawId(id);
  try {
    for (const d of fs.readdirSync(proj)) {
      const f = path.join(proj, d, raw + '.jsonl');
      if (fs.existsSync(f)) return f;
    }
  } catch {}
  return null;
}
function watchSession(id) {
  let w = watchers.get(id);
  if (w) { w.count++; return; }
  w = { count: 1, size: -1, len: -1 };
  watchers.set(id, w);
  const tick = () => {
    const c = tcache.get(id);
    const file = c?.file || transcriptFile(id);
    if (!file) return;
    let st; try { st = fs.statSync(file); } catch { return; }
    if (st.size === w.size) return;
    w.size = st.size;
    const items = readTranscriptSync(id);
    const c2 = tcache.get(id);
    // A /compact started or finished in the Claude app: the chat's row says so.
    if (c2 && c2.trail.compacting !== !!w.compacting) { w.compacting = c2.trail.compacting; indexCache.at = 0; scheduleSessionsEvent(); }
    if (w.len === -1) { w.len = items.length; if (c2) c2.changedFrom = null; emit('transcript', { id, from: items.length, items: [], total: items.length }, id); return; }
    // An earlier item changed (a divider got its summary): send from there.
    const changed = c2?.changedFrom ?? null;
    if (c2) c2.changedFrom = null;
    if (items.length !== w.len || changed != null) {
      const from = Math.min(w.len, items.length, changed ?? Infinity);
      emit('transcript', { id, from, items: items.slice(from), total: items.length }, id);
      w.len = items.length;
    }
  };
  w.timer = setInterval(tick, 400);
  w.agentTimer = setInterval(() => pulseAgents(id, w), 1000);
  tick();
}
function unwatchSession(id) {
  const w = watchers.get(id);
  if (!w) return;
  if (--w.count <= 0) { clearInterval(w.timer); clearInterval(w.agentTimer); watchers.delete(id); }
}

// ---------- sub-agents ----------
// A Claude chat's sub-agents come from its transcript (providers/subagents.mjs). Each one's own transcript is
// <chat folder>/<chat id>/subagents/agent-<agent id>.jsonl, and it runs only inside the chat's Claude Code process.

/** Whether a Claude Code process has this chat open (Omni's own, the Mac app's or a terminal's), and since when. */
let procCache = { at: 0, map: new Map() };
function chatProc(id) {
  if (Date.now() - procCache.at > 2000) {
    const map = new Map();
    for (const acct of CLAUDE_ACCOUNTS) {
      let files = [];
      try { files = fs.readdirSync(acct.liveDir).filter((f) => /^\d+\.json$/.test(f)); } catch {}
      for (const f of files) {
        const rec = loadJSON(path.join(acct.liveDir, f), null);
        if (!rec?.sessionId || !rec.pid || !pidAlive(rec.pid)) continue;
        // Two processes can have one chat open (Omni's and the Mac app's): agents from the older one still run.
        const key = acct.prefix + rec.sessionId, since = rec.startedAt || 0;
        map.set(key, map.has(key) ? Math.min(map.get(key), since) : since);
      }
    }
    procCache = { at: Date.now(), map };
  }
  if (procCache.map.has(id)) return { alive: true, since: procCache.map.get(id) };
  const r = runners.get(id);
  return r && !r.closed ? { alive: true, since: r.startedAt } : { alive: false, since: 0 };
}

const subagentFile = (mainFile, agentId) => path.join(mainFile.replace(/\.jsonl$/, ''), 'subagents', `agent-${agentId}.jsonl`);

/** Reads the new part of a JSONL file: the complete lines since the last read. `c` = { file, offset, rest }. */
function newLines(c) {
  let st; try { st = fs.statSync(c.file); } catch { return []; }
  if (st.size < c.offset) { c.offset = 0; c.rest = Buffer.alloc(0); c.reset = true; }
  if (st.size <= c.offset) return [];
  const buf = Buffer.alloc(st.size - c.offset);
  const fd = fs.openSync(c.file, 'r');
  try { fs.readSync(fd, buf, 0, buf.length, c.offset); } finally { fs.closeSync(fd); }
  c.offset = st.size;
  const all = c.rest.length ? Buffer.concat([c.rest, buf]) : buf;
  const nl = all.lastIndexOf(10);
  if (nl === -1) { c.rest = all; return []; }
  c.rest = all.subarray(nl + 1);
  return all.subarray(0, nl).toString('utf8').split('\n');
}

/** How far a running agent has got: how many tools it has used and the latest one. */
const progress = new Map(); // agent file -> { file, offset, rest, toolUses, last }
function agentProgress(mainFile, agentId) {
  const file = subagentFile(mainFile, agentId);
  let p = progress.get(file);
  if (!p) {
    p = { file, offset: 0, rest: Buffer.alloc(0), toolUses: 0, last: null };
    progress.set(file, p);
    if (progress.size > 100) progress.delete(progress.keys().next().value);
  }
  for (const line of newLines(p)) {
    if (!line.includes('"tool_use"') || !line.includes('"type":"assistant"')) continue;
    try { for (const c of JSON.parse(line).message?.content || []) if (c?.type === 'tool_use') { p.toolUses++; p.last = c.name; } } catch {}
  }
  return { toolUses: p.toolUses, last: p.last };
}

/** A chat's sub-agents as the phone shows them, and what still runs in the background. */
function chatAgents(id) {
  const c = tcache.get(id);
  if (!c?.agents) return { agents: [], activity: null };
  const proc = chatProc(id);
  const agents = c.agents.list(proc);
  for (const a of agents) if (a.state === 'running' && a.agentId) Object.assign(a, agentProgress(c.file, a.agentId));
  return { agents, activity: c.agents.activity(proc) };
}

/** While a chat is open: its agents' rows follow along (started, working, done), and so does its state in the list. */
function pulseAgents(id, w) {
  const c = tcache.get(id);
  if (!c?.agents?.agents.size && !c?.agents?.tasks.size) return;
  const { agents, activity } = chatAgents(id);
  const key = JSON.stringify([agents.map((a) => [a.state, a.agentId, a.summary, a.toolUses, a.last]), activity]);
  if (key === w.agentsKey) return;
  const first = w.agentsKey === undefined;
  w.agentsKey = key;
  emit('agents', { id, agents, activity }, id);
  // The chat list shows only what still runs, so an agent's next step doesn't send every phone to fetch it again.
  const listKey = JSON.stringify([agents.map((a) => a.state), activity]);
  if (listKey === w.agentsListKey) return;
  w.agentsListKey = listKey;
  if (!first) { indexCache.at = 0; scheduleSessionsEvent(); }
}

/** A sub-agent's own transcript as chat items, read the same way as a chat's (only new lines after the first read). */
const acache = new Map(); // "<chat>/agents/<agent>" -> { file, offset, rest, items, agents }
function readAgentTranscriptSync(id, agentId) {
  const key = `${id}/agents/${agentId}`;
  let c = acache.get(key);
  if (!c) {
    const main = tcache.get(id)?.file || transcriptFile(id);
    const file = main && subagentFile(main, agentId);
    if (!file || !fs.existsSync(file)) return null;
    c = { file, offset: 0, rest: Buffer.alloc(0), items: [], agents: new AgentTracker({ sidechain: true }), trail: new CompactTrail({ sidechain: true }) };
    acache.set(key, c);
    if (acache.size > 20) acache.delete(acache.keys().next().value);
  }
  const lines = newLines(c);
  if (c.reset) { c.reset = false; c.items = []; c.agents = new AgentTracker({ sidechain: true }); c.trail = new CompactTrail({ sidechain: true }); }
  const msgs = [];
  for (const line of lines) {
    if (!line) continue;
    try { const d = JSON.parse(line); c.agents.add(d); const m = transcriptMessage(c, d, msgs, true); if (m) msgs.push(m); } catch {}
  }
  if (msgs.length) c.items.push(...normalize(msgs));
  return c;
}

/** What the phone shows about one agent: from the chat's list, or (an agent's own agent) from its meta file. */
function agentInfo(id, agentId, file) {
  const tr = tcache.get(id)?.agents;
  const proc = chatProc(id);
  const a = tr?.list(proc).find((x) => x.agentId === agentId);
  if (a) return { ...a, report: tr.agent(agentId)?.report || null };
  const meta = loadJSON(file.replace(/\.jsonl$/, '.meta.json'), {});
  return { id: meta.toolUseId || agentId, agentId, description: meta.description || 'Agent', type: meta.agentType || 'general-purpose',
    background: meta.requestShape === 'background', state: meta.finished ? 'done' : proc.alive ? 'running' : 'stopped',
    startedAt: null, endedAt: null, summary: null, toolUses: null, report: null };
}

/** Follows a sub-agent's transcript while its page is open; events go out under its own id. */
const agentWatchers = new Map(); // key -> { count, timer, size, len, ver }
function watchAgent(id, agentId) {
  const key = `${id}/agents/${agentId}`;
  let w = agentWatchers.get(key);
  if (w) { w.count++; return key; }
  w = { count: 1, len: -1, ver: -1 };
  agentWatchers.set(key, w);
  const tick = () => {
    const c = readAgentTranscriptSync(id, agentId);
    if (!c) return;
    if (w.len !== -1 && c.items.length !== w.len) {
      const from = Math.min(w.len, c.items.length);
      emit('transcript', { id: key, from, items: c.items.slice(from), total: c.items.length }, key);
    }
    w.len = c.items.length;
    if (c.agents.version !== w.ver) {
      w.ver = c.agents.version;
      if (c.agents.agents.size) emit('agents', { id: key, agents: c.agents.list(chatProc(id)), activity: null }, key);
    }
  };
  w.timer = setInterval(tick, 500);
  tick();
  return key;
}
function unwatchAgent(key) {
  const w = agentWatchers.get(key);
  if (w && --w.count <= 0) { clearInterval(w.timer); agentWatchers.delete(key); }
}

/** The last `bytes` of a file as whole lines. */
function tailLines(file, bytes) {
  let fd;
  try {
    fd = fs.openSync(file, 'r');
    const size = fs.fstatSync(fd).size, start = Math.max(0, size - bytes);
    const buf = Buffer.alloc(size - start);
    fs.readSync(fd, buf, 0, buf.length, start);
    const lines = buf.toString('utf8').split('\n');
    if (start > 0) lines.shift();
    return lines;
  } catch { return []; } finally { if (fd != null) try { fs.closeSync(fd); } catch {} }
}

/**
 * A chat working in the Mac app or a terminal that's only waiting on its background agents says so. Claude Code
 * keeps such a chat "busy" until they finish, or (in the Claude app) calls it "idle". Read from the chat's transcript if a phone has it open, else from its
 * last lines (has the main agent finished its turn?) and its agents' own files (which haven't finished yet).
 */
const macBgCache = new Map(); // chat id -> { key, act }
function macActivity(id, lp, cwd) {
  const proc = { alive: true, since: lp.startedAt || 0 };
  if (tcache.get(id)?.agents) { readTranscriptSync(id); const c = tcache.get(id); return { ...c.agents.activity(proc), compacting: c.trail.compacting }; }
  const acct = accountOf(id);
  const guess = acct && cwd ? path.join(acct.projectsDir, cwd.replace(/[^a-zA-Z0-9]/g, '-'), rawId(id) + '.jsonl') : null;
  const file = guess && fs.existsSync(guess) ? guess : transcriptFile(id);
  let st; try { st = fs.statSync(file); } catch { return null; }
  const key = `${st.size}:${st.mtimeMs}:${proc.since}`;
  const hit = macBgCache.get(id);
  if (hit?.key === key) return hit.act;
  const t = new AgentTracker(), trail = new CompactTrail();
  for (const line of tailLines(file, 512 * 1024)) {
    if (line.startsWith('{"type":"queue-operation"') || line.includes('"type":"user"') || line.includes('"type":"assistant"') || line.includes('"queued_command"') || line.includes('"compact_boundary"')) {
      try { const d = JSON.parse(line); t.add(d); trail.add(d); } catch {}
    }
  }
  const act = t.activity(proc);
  act.compacting = trail.compacting;
  if (t.mainIdle) {
    // Agents started earlier than these lines: running until their meta file says finished (or a notification
    // here ended them), and only if this process ran them.
    const dir = path.join(file.replace(/\.jsonl$/, ''), 'subagents');
    let n = 0;
    try {
      for (const f of fs.readdirSync(dir)) {
        const m = f.match(/^agent-([\w-]+)\.meta\.json$/);
        if (!m || t.ended.has(m[1])) continue;
        if (loadJSON(path.join(dir, f), {}).finished) continue;
        try { if (fs.statSync(path.join(dir, `agent-${m[1]}.jsonl`)).mtimeMs >= proc.since - 5000) n++; } catch {}
      }
    } catch {}
    act.agents = Math.max(act.agents, n);
  }
  macBgCache.set(id, { key, act });
  if (macBgCache.size > 50) macBgCache.delete(macBgCache.keys().next().value);
  return act;
}
function honestLive(live, id, lp, cwd) {
  const act = macActivity(id, lp, cwd);
  // A /compact typed in the Claude app is still going: compacting, not thinking (nor waiting on agents).
  if (act?.compacting && lp.status === 'busy') { live.compacting = true; return; }
  const st = honestStatus(live.status, act);
  if (st !== live.status) { live.status = st; live.background = { agents: act.agents, tasks: act.tasks }; }
}

// ---------- runners (sessions this server is driving) ----------
const runners = new Map();
const starting = new Map(); // chat id -> promise while a resume is being set up
const seenClientIds = new Map();
let approvalSeq = 0;
const approvals = new Map(); // id -> { payload, answer(body) }

// Every app's approvals (Claude tool use, Codex and Forge commands, questions, plans, a tool's forms) share
// one list, so the phone shows them the same way (providers/decisions.mjs). `answer` gets the phone's reply.
// `push: false` leaves the push to the caller (prompts from the Mac are pushed once nobody's at the Mac).
function addApproval(payload, answer, { push: pushNow = true } = {}) {
  const id = String(++approvalSeq);
  payload.id = id;
  payload.provider = payload.provider || 'claude';
  payload.kind = payload.kind || kindOf(payload.tool);
  payload.at = Date.now();
  approvals.set(id, { payload, answer });
  emit('approval', payload);
  if (pushNow) pushApproval(payload).catch(() => {});
  return id;
}
// The phone hears about every approval, even with Omni closed. Plain permissions get Approve/Deny on the
// notification itself; questions and plans open the chat instead.
async function pushApproval(a) {
  if (!push.canReach) return;
  const chat = (await sessionIndex().catch(() => [])).find((x) => x.id === a.sessionId);
  const app = appLabel(a.provider);
  const question = a.kind === 'question', plan = a.kind === 'plan', form = a.kind === 'form';
  if (!approvals.has(a.id)) return;   // answered while we looked the chat up
  await push.notify({
    title: chat?.title || (a.fromMac ? `${app} on your Mac` : 'A chat'),
    subtitle: question ? `${app} has a question` : plan ? `${app} has a plan for your OK` : form ? a.title || `${app} needs your answer` : a.title || `${app} wants to use ${a.tool}`,
    body: question ? String(a.input?.questions?.[0]?.question || 'Tap to answer.') : plan ? 'Tap to read it.'
      : form ? clip(String(a.input?.message || ''), 300) || 'Tap to answer.' : clip(String(a.summary || ''), 300) || 'Long-press to approve or deny.',
    chatId: a.sessionId, kind: 'needs', approval: { id: a.id, buttons: !question && !plan && !form },
  });
}
function finishApproval(id) {
  const a = approvals.get(id);
  if (!a) return false;
  approvals.delete(id);
  emit('approval_done', { id, sessionId: a.payload.sessionId });
  return true;
}
function pendingApprovals(sessionId) {
  let n = 0;
  for (const a of approvals.values()) if (a.payload.sessionId === sessionId) n++;
  return n;
}

const CLAUDE_INFO = {
  id: 'claude', name: 'Claude', available: true,
  models: [{ id: '', label: 'Default' }, { id: 'claude-opus-5-5', label: 'Opus 5.5' }, { id: 'claude-sonnet-5-5', label: 'Sonnet 5.5' }, { id: 'claude-haiku-5-5', label: 'Haiku 5.5' }, { id: 'claude-fable-5-2', label: 'Fable 5.2' }],
  modes: [{ id: 'default', label: 'Ask before acting' }, { id: 'acceptEdits', label: 'Auto-accept edits' }, { id: 'plan', label: 'Plan only' }, { id: 'auto', label: 'Auto' }, { id: 'bypassPermissions', label: 'Bypass all (careful)' }],
  defaultMode: 'default',
  // Claude Code's effort levels, the same for each of these models. `defaultEffort` is what it uses when none is picked.
  efforts: CLAUDE_EFFORTS, defaultEffort: 'medium',
};

const claudeDefaults = new ClaudeDefaults({
  query, bin: () => cliBin(), env: (a) => claudeEnv(a),
  store: () => (remoteState.claudeDefaults ||= {}), save: () => saveState(), log: (t) => console.log(t),
});

// ---------- other agents on this Mac ----------
const providerCtx = {
  emit, addApproval, finishApproval, pendingApprovals, childEnv,
  invalidate: () => { indexCache.at = 0; scheduleSessionsEvent(); },
};
const PROVIDERS = {
  codex: config.codex === false ? null : new CodexProvider(providerCtx),
  // Forge: the local-model harness (Codex build on oMLX), driven with the same protocol as Codex.
  forge: config.forge === false ? null : new CodexProvider(providerCtx, FLAVORS.forge),
};
const PROVIDER_LIST = Object.values(PROVIDERS).filter(Boolean);
/** 'codex:<id>' -> { p: provider, raw: '<id>' }; null for Claude chats (no prefix, or a Claude account's). */
function route(id) {
  const i = id.indexOf(':');
  if (i < 0 || accountOf(id)) return null;
  const p = PROVIDERS[id.slice(0, i)];
  return p ? { p, raw: id.slice(i + 1) } : undefined;
}
let sessionsEventT = null;
function scheduleSessionsEvent() {
  if (sessionsEventT) return;
  sessionsEventT = setTimeout(() => { sessionsEventT = null; emit('sessions', {}); }, 300);
}
setInterval(pruneUploads, 6 * 3600e3);

class Runner {
  /// `id` and `resume` are Omni chat ids (with the account prefix); Claude Code gets the plain ones.
  constructor({ id, cwd, model, permissionMode, effort, ultracode, resume, fork }) {
    this.id = id;
    this.acct = accountOf(id) || CLAUDE_ACCOUNTS[0];
    this.raw = rawId(id);
    this.cwd = cwd;
    this.state = 'starting';
    this.queue = [];
    this.wake = null;
    this.closed = false;
    this.pending = new Set();
    this.dones = new Map(); // approval id -> resolver
    this.partial = '';
    this.lastActive = Date.now();
    this.startedAt = Date.now();
    this.permissionMode = permissionMode || 'default';
    this.effort = effort || null;
    this.ultracode = !!ultracode;
    // Claude Code keeps a turn open while background agents run. These tell "working" from "waiting on them".
    this.bg = new Map();      // background task id -> its task_started / background_tasks_changed entry
    this.mainDone = false;    // the main agent's last message ended its turn
    const opts = {
      cwd,
      model: model || undefined,
      effort: effort || undefined,
      ...(ultracode ? { settings: { ultracode: true } } : {}),
      permissionMode: this.permissionMode,
      allowDangerouslySkipPermissions: true,
      includePartialMessages: true,
      promptSuggestions: (this.suggesting = suggestOn()),
      systemPrompt: { type: 'preset', preset: 'claude_code' },
      settingSources: ['user', 'project', 'local'],
      pathToClaudeCodeExecutable: cliBin(),
      env: claudeEnv(this.acct),
      canUseTool: (tool, input, o) => this.askPermission(tool, input, o),
      // An MCP server asking for something (a form, or a page to open); without this Claude declines it.
      onElicitation: (r, o) => this.askForm(r, o),
      stderr: (d) => { this.stderrTail = (this.stderrTail || '') .slice(-4000) + d; },
    };
    if (resume) { opts.resume = rawId(resume); if (fork) { opts.forkSession = true; opts.sessionId = this.raw; } }
    else opts.sessionId = this.raw;
    this.q = query({ prompt: this.input(), options: opts });
    this.loop();
    this.idleTimer = setInterval(() => {
      if (this.state === 'idle' && !this.pending.size && Date.now() - this.lastActive > IDLE_CLOSE_MS) this.close();
    }, 30000);
  }
  async *input() {
    while (!this.closed) {
      if (this.queue.length) { yield this.queue.shift(); continue; }
      await new Promise(r => { this.wake = r; });
      this.wake = null;
    }
  }
  send(text, images = []) {
    const content = [];
    for (const img of images) content.push({ type: 'image', source: { type: 'base64', media_type: img.type, data: img.data } });
    if (text) content.push({ type: 'text', text });
    this.queue.push({ type: 'user', message: { role: 'user', content }, parent_tool_use_id: null, session_id: this.raw });
    this.lastActive = Date.now();
    this.mainDone = false;
    this.setState('running');
    this.wake?.();
  }
  /// 'background' stands in for 'running' while the main agent has finished and only background work runs.
  setState(s) {
    this.base = s;
    const bg = this.bgCounts();
    const shown = s === 'running' && this.mainDone && bg.agents + bg.tasks > 0 ? 'background' : s;
    const key = shown === 'background' ? `${bg.agents}/${bg.tasks}` : '';
    if (this.state === shown && (this.bgKey || '') === key) return;
    if ((this.state === 'running' || this.state === 'background') && shown === 'idle') noteMacBehind(this.id);
    this.state = shown;
    this.bgKey = key;
    emit('state', { id: this.id, state: shown, permissionMode: this.permissionMode, ...this.bgInfo() }, this.id);
    indexCache.at = 0;
    emit('sessions', {});
  }
  /// The reply being written, to the phones: only when it changed (the same text again is no news).
  sendPartial() {
    if (this.partial === (this.sentPartial ?? '')) return;
    this.sentPartial = this.partial;
    emit('partial', { id: this.id, text: this.partial }, this.id);
  }
  bgCounts() {
    let agents = 0, tasks = 0;
    for (const t of this.bg.values()) { if (/agent/.test(t.task_type || '') || t.subagent_type) agents++; else tasks++; }
    return { agents, tasks };
  }
  /// What the phone shows besides the state: the background work it waits on, and whether it's compacting.
  bgInfo() { return { ...(this.state === 'background' ? { background: this.bgCounts() } : {}), ...(this.compacting ? { compacting: true } : {}) }; }
  /// Claude Code compacting the conversation (automatically or for /compact): the phone shows that, not thinking.
  setCompacting(on, m) {
    if (!!this.compacting === on) return;
    this.compacting = on;
    if (!on && m?.compact_result === 'failed') emit('error', { id: this.id, message: `Couldn't compact the conversation${m.compact_error ? `: ${m.compact_error}` : '.'}` }, this.id);
    emit('state', { id: this.id, state: this.state, permissionMode: this.permissionMode, ...this.bgInfo() }, this.id);
    indexCache.at = 0;
    scheduleSessionsEvent();
  }
  noteMain(done) { if (this.mainDone !== done) { this.mainDone = done; this.setState(this.base || this.state); } }
  /// Background agents and commands, from the level message (CLIs that send it) or the start and end edges.
  noteTask(m) {
    if (m.subtype === 'background_tasks_changed') {
      this.bgLevel = true;
      this.bg = new Map((m.tasks || []).filter((t) => !t.ambient).map((t) => [t.task_id, t]));
    } else if (!this.bgLevel) {
      const end = m.subtype === 'task_notification' || (m.subtype === 'task_updated' && ['completed', 'failed', 'killed'].includes(m.patch?.status));
      if (end) this.bg.delete(m.task_id);
      else if (m.subtype === 'task_started') { (this.known ||= new Map()).set(m.task_id, m); if (m.is_backgrounded && !m.ambient) this.bg.set(m.task_id, m); }
      else if (m.subtype === 'task_updated' && m.patch?.is_backgrounded) this.bg.set(m.task_id, this.known?.get(m.task_id) || { task_id: m.task_id });
    }
    this.setState(this.base || this.state);
  }
  async loop() {
    try {
      for await (const m of this.q) {
        this.lastActive = Date.now();
        const compacting = sdkCompacting(m);
        if (compacting !== null) this.setCompacting(compacting, m);
        if (m.type === 'stream_event') {
          const ev = m.event;
          if (m.parent_tool_use_id) continue;
          if (ev?.type === 'content_block_delta' && ev.delta?.type === 'text_delta') {
            this.partial += ev.delta.text;
            if (!this.partialTimer) this.partialTimer = setTimeout(() => {
              this.partialTimer = null;
              this.sendPartial();
            }, 120);
          } else if (ev?.type === 'message_start') {
            this.partial = '';
            this.noteMain(false);
          } else if (ev?.type === 'message_delta' && ev.delta?.stop_reason) {
            this.noteMain(!['tool_use', 'pause_turn'].includes(ev.delta.stop_reason));
          }
        } else if (m.type === 'assistant') {
          // A sub-agent's steps come through here too (parent_tool_use_id set), one for each tool it calls. They
          // leave the main reply alone: clearing it for each one sent the phone an empty partial on every agent
          // step, and the phone followed each to the bottom, so a chat waiting on its agents kept jumping.
          if (!m.parent_tool_use_id) {
            this.partial = '';
            const texts = (m.message?.content || []).filter((c) => c.type === 'text' && c.text?.trim());
            if (texts.length) this.lastText = texts[texts.length - 1].text;
            this.sendPartial();
          }
          this.setState('running');
        } else if (m.type === 'prompt_suggestion') {
          // Claude Code's own guess at your next message; it comes just after the turn's result.
          if (this.lastText && suggestOn()) {
            suggestions.put(this.id, textKey(this.lastText), m.suggestion);
            if (m.suggestion?.trim()) emit('suggestion', { id: this.id, text: m.suggestion.trim() }, this.id);
          }
        } else if (m.type === 'result') {
          this.partial = '';
          this.setCompacting(false);
          this.lastResult = { isError: m.is_error, text: m.is_error ? (m.result || m.subtype) : null, cost: m.total_cost_usd };
          emit('result', { id: this.id, ...this.lastResult }, this.id);
          // A result while background agents still run isn't the end: Claude wakes again for their reports.
          if (!this.queue.length) this.setState(this.bgCounts().agents ? 'running' : 'idle');
        } else if (m.type === 'system' && m.subtype === 'init') {
          this.model = m.model;
          emit('state', { id: this.id, state: this.state, model: m.model, permissionMode: this.permissionMode, ...this.bgInfo() }, this.id);
        } else if (m.type === 'system' && ['background_tasks_changed', 'task_started', 'task_updated', 'task_notification'].includes(m.subtype)) {
          this.noteTask(m);
        } else if (m.type === 'system' && m.subtype === 'session_state_changed') {
          this.setState(m.state === 'requires_action' ? 'needs_you' : m.state);
        } else if (m.type === 'system' && m.subtype === 'status' && m.permissionMode && m.permissionMode !== this.permissionMode) {
          // Claude changed its own mode (an approved plan ends Plan mode): keep the phone's picker in step.
          this.permissionMode = m.permissionMode;
          rememberMode(this.id, m.permissionMode);
          emit('state', { id: this.id, state: this.state, permissionMode: this.permissionMode, ...this.bgInfo() }, this.id);
          indexCache.at = 0; scheduleSessionsEvent();
        }
      }
    } catch (e) {
      const msg = String(e?.message || e);
      emit('error', { id: this.id, message: msg + (this.stderrTail ? '\n' + this.stderrTail.slice(-800) : '') }, this.id);
    }
    this.close();
  }
  askPermission(tool, input, o) {
    return new Promise((resolve) => {
      const payload = {
        sessionId: this.id, provider: this.acct.id, tool, input, title: o.title || null, blockedPath: o.blockedPath || null,
        canAlways: !!(o.suggestions && o.suggestions.length), summary: clip(approvalSummary(tool, input), 4000),
      };
      let id = null;
      const done = (result) => {
        if (!finishApproval(id)) return;
        this.pending.delete(id);
        this.dones.delete(id);
        if (!this.pending.size) this.setState('running');
        resolve(result);
      };
      id = addApproval(payload, async (b) => {
        done(claudeDecision(tool, input, b, o.suggestions));
        // "Approve + Auto": this one goes ahead and the chat stops asking for the rest of the run.
        if (b.decision === 'auto') this.setMode('auto').catch(() => {});
      });
      this.pending.add(id);
      this.dones.set(id, done);
      o.signal?.addEventListener('abort', () => done({ behavior: 'deny', message: 'Cancelled' }));
      this.setState('needs_you');
    });
  }
  /// An MCP server's form (or a page it wants you to open), answered from the phone.
  askForm(r, o) {
    return new Promise((resolve) => {
      let id = null;
      const done = (result) => {
        if (!finishApproval(id)) return;
        this.pending.delete(id);
        this.dones.delete(id);
        if (!this.pending.size) this.setState('running');
        resolve(result?.action ? result : { action: 'cancel' });   // closed or stopped: the tool hears "cancel"
      };
      id = addApproval({ sessionId: this.id, provider: this.acct.id, ...claudeForm(r, this.acct.name) }, async (b) => done(formResult(b)));
      this.pending.add(id);
      this.dones.set(id, done);
      o?.signal?.addEventListener('abort', () => done({ action: 'cancel' }));
      this.setState('needs_you');
    });
  }
  async interrupt() { try { await this.q.interrupt(); } catch {} }
  async setMode(mode) { this.permissionMode = mode; rememberMode(this.id, mode); try { await this.q.setPermissionMode(mode); } catch {} emit('state', { id: this.id, state: this.state, permissionMode: mode }, this.id); }
  /// Switch this chat's model (the model button under the message box); takes effect from the next reply.
  async setModel(model) { if (!model || model === this.model) return; this.model = model; try { await this.q.setModel(model); } catch {} emit('state', { id: this.id, state: this.state, model, permissionMode: this.permissionMode }, this.id); }
  /// Switch its effort and Ultracode, from the next reply. Both go together: a new effort alone turns Ultracode off.
  async setEffort(effort, ultracode) {
    effort ||= this.effort; ultracode = !!ultracode;
    if (effort === this.effort && ultracode === this.ultracode) return;
    try { await this.q.applyFlagSettings({ ...(effort ? { effortLevel: effort } : {}), ultracode }); } catch (e) { console.log(`chat ${this.id}: effort not switched: ${e.message}`); return; }
    this.effort = effort; this.ultracode = ultracode;
    emit('state', { id: this.id, state: this.state, model: this.model, effort, permissionMode: this.permissionMode, ...this.bgInfo() }, this.id);
  }
  close() {
    if (this.closed) return;
    this.closed = true;
    clearInterval(this.idleTimer);
    for (const id of [...this.pending]) this.dones.get(id)?.({ behavior: 'deny', message: 'Session closed' });
    try { this.q.close?.(); } catch {}
    this.wake?.();
    if (runners.get(this.id) === this) runners.delete(this.id);
    this.compacting = false;
    this.state = 'closed';
    emit('state', { id: this.id, state: 'closed' }, this.id);
    indexCache.at = 0;
    emit('sessions', {});
  }
}

// ---------- messages waiting for the Mac ----------
// A message sent while the chat is working in the Claude app or a terminal on the Mac waits here (on the Mac,
// so leaving the chat on the phone doesn't lose it) and goes out as soon as that turn ends. "Send now" stops
// the Mac's turn and sends it; Cancel drops it.
// A message that couldn't be delivered leaves the queue at once, so it never holds up later sends. It stays in
// the chat's list as failed, with its text, for the person to Retry or dismiss.
const waitingMsgs = new Map(); // chat id -> [{ qid, text, images, at, model, permissionMode }], still to go
const failedMsgs = new Map();  // chat id -> [{ qid, text, images, at, model, permissionMode, error }], couldn't go
const waitingList = (id) => [
  ...(failedMsgs.get(id) || []).map(({ qid, text, images, at, error }) => ({ qid, text, images: images?.length || 0, at, error, failed: true })),
  ...(waitingMsgs.get(id) || []).map(({ qid, text, images, at }) => ({ qid, text, images: images?.length || 0, at, error: null, failed: false })),
];
function emitWaiting(id) { emit('waiting', { id, items: waitingList(id) }, id); }
const setList = (map, id, list) => { if (list.length) map.set(id, list); else map.delete(id); };
/// Puts failed messages (all of them, or the one with `qid`) back at the front of the queue, oldest first.
function requeueFailed(id, qid) {
  const failed = failedMsgs.get(id) || [];
  const back = failed.filter((q) => !qid || q.qid === qid).map(({ error, ...q }) => q);
  if (!back.length) return 0;
  setList(failedMsgs, id, failed.filter((q) => qid && q.qid !== qid));
  waitingMsgs.set(id, [...back, ...(waitingMsgs.get(id) || [])]);
  return back.length;
}
/// Drops a waiting or failed message.
function dropWaiting(id, qid) {
  setList(waitingMsgs, id, (waitingMsgs.get(id) || []).filter((q) => q.qid !== qid));
  setList(failedMsgs, id, (failedMsgs.get(id) || []).filter((q) => q.qid !== qid));
}
let waitingT = null, delivering = false;
function watchWaiting() { if (!waitingT) waitingT = setInterval(deliverWaiting, 2000); }
async function deliverWaiting() {
  if (delivering) return;
  if (!waitingMsgs.size) { clearInterval(waitingT); waitingT = null; return; }
  delivering = true;
  try {
    const live = liveProcesses();
    for (const [id, list] of [...waitingMsgs]) {
      if (!list.length) { waitingMsgs.delete(id); continue; }
      // A Codex or Forge chat: it goes once the program that has it open lets go of it.
      const rt = route(id);
      if (rt) {
        if (!(await heldElsewhere(rt))) await sendProviderWaiting(id, rt);
        continue;
      }
      // Claude Code's own status: 'busy' while it works, 'waiting' on a prompt in the Mac app.
      const st = live.get(id)?.status;
      if (st === 'busy' || st === 'waiting') continue;
      await sendWaiting(id, false);
    }
  } finally { delivering = false; }
}
/**
 * Sends a chat's waiting messages, in order. `stopMac` stops a turn still running on the Mac first. If they
 * can't go, they move to the chat's failed list (out of the queue) and the error is returned; null when sent.
 */
async function sendWaiting(id, stopMac) {
  while (starting.has(id)) await starting.get(id);
  const list = waitingMsgs.get(id) || [];
  if (!list.length) return null;
  let release; starting.set(id, new Promise((r) => { release = r; }));
  waitingMsgs.delete(id);
  try {
    let r = runners.get(id);
    let rest = list;
    if (!r || r.closed) {
      const cur = (await sessionIndex(true)).find((x) => x.id === id);
      if (!cur) throw new HttpError(404, { error: 'Unknown chat' });
      const [first] = list;
      // Taking the chat from the Mac only when the owner allows it (config.autoTakeover); otherwise a chat still
      // open there refuses, as a send would.
      await startClaudeRunner(id, cur, { text: first.text, images: first.images, model: first.model, permissionMode: first.permissionMode, takeover: takeoverAllowed(), stopMac });
      r = runners.get(id);
      rest = list.slice(1);
    }
    for (const q of rest) r.send(q.text, q.images);
    return null;
  } catch (e) {
    const message = e?.body?.message || e?.body?.error || e?.message || String(e);
    console.log(`chat ${id}: ${list.length} waiting message${list.length > 1 ? 's' : ''} couldn't be sent: ${message}`);
    failedMsgs.set(id, [...(failedMsgs.get(id) || []), ...list.map((q) => ({ ...q, error: message }))]);
    return message;
  } finally {
    starting.delete(id); release();
    emitWaiting(id);
    indexCache.at = 0; scheduleSessionsEvent();
  }
}

// Codex and Forge let only one program write a chat. One open in the Codex app (or a terminal Codex) refuses
// Omni until that program lets go of it, which Codex does about a minute after the app stops showing the chat.
// A message sent meanwhile waits in the same queue as Claude's and goes by itself then.
const isHeld = (e) => e?.status === 409 && e.body?.locked === true;

/// Whether another program on the Mac has the chat open (not Omni's own runner).
async function heldElsewhere(rt) {
  const r = rt.p.runners?.get(rt.raw);
  if (r && !r.closed) return false;
  const locks = await rt.p.lockMap?.().catch(() => null);
  return !!locks?.has(rt.raw);
}

/// Lines a Codex or Forge message up to go once the chat is free; the reply the phone gets for it.
function queueForProvider(id, b) {
  const q = { qid: crypto.randomUUID(), text: b.text || '', images: b.images || [], at: Date.now(), model: b.model, effort: b.effort, permissionMode: b.permissionMode };
  waitingMsgs.set(id, [...(waitingMsgs.get(id) || []), q]);
  emitWaiting(id);
  watchWaiting();
  return { id, waiting: true, qid: q.qid };
}

/**
 * Sends a Codex or Forge chat's waiting messages, in order. Still held by another program: they stay waiting
 * and `{ held }` says why. Another failure moves them to the failed list. null when they all went.
 */
async function sendProviderWaiting(id, rt) {
  while (starting.has(id)) await starting.get(id);
  const list = waitingMsgs.get(id) || [];
  if (!list.length) return null;
  let release; starting.set(id, new Promise((r) => { release = r; }));
  waitingMsgs.delete(id);
  let sent = 0;
  try {
    for (const q of list) {
      await rt.p.send(rt.raw, { text: q.text, images: q.images, model: q.model, effort: q.effort, permissionMode: q.permissionMode });
      sent++;
    }
    return null;
  } catch (e) {
    const rest = list.slice(sent);
    if (isHeld(e)) {
      waitingMsgs.set(id, [...rest, ...(waitingMsgs.get(id) || [])]);
      watchWaiting();
      return { held: e.body.message };
    }
    const message = e?.body?.message || e?.body?.error || e?.message || String(e);
    console.log(`chat ${id}: ${rest.length} waiting message${rest.length > 1 ? 's' : ''} couldn't be sent: ${message}`);
    failedMsgs.set(id, [...(failedMsgs.get(id) || []), ...rest.map((q) => ({ ...q, error: message }))]);
    return { error: message };
  } finally {
    starting.delete(id); release();
    emitWaiting(id);
    indexCache.at = 0; scheduleSessionsEvent();
  }
}

/// The settings /api/settings shows and changes.
const ownerSettings = () => ({ macPromptsAtMac: macPromptsAtMac(), suggestions: suggestOn() });

/// Whether Omni may take a chat from the Mac's Claude app or terminal (config.json's autoTakeover, on unless false).
const takeoverAllowed = () => config.autoTakeover !== false;

/** Opens a Claude chat here (taking it from the Mac app if it has it open) and sends the first message. */
async function startClaudeRunner(id, cur, b) {
  const live = cur.live;
  if (live && live.owner !== 'remote' && !b.fork) {
    if ((live.status === 'running' || live.status === 'needs_you') && !b.stopMac) throw new HttpError(409, { error: 'busy', message: 'This chat is working on the Mac right now. Wait for it to finish, or send as a copy.' });
    if (!b.takeover && config.autoTakeover === false) throw new HttpError(409, { error: 'open_elsewhere', owner: live.owner, message: `This chat is open in the ${live.owner === 'desktop' ? 'Claude desktop app' : 'terminal'} on the Mac.` });
    try { process.kill(live.pid, 'SIGTERM'); } catch {}
    if (!(await waitForExit(live.pid, 8000))) throw new HttpError(500, { error: 'Could not release the chat from the Mac app. Try again.' });
  }
  let newId = id;
  if (b.fork) {
    newId = accountOf(id).prefix + crypto.randomUUID();
    remoteState.sessions[newId] = { title: `${cur.title} (copy)`.slice(0, 120), cwd: cur.cwd, createdAt: Date.now(), forkedFrom: id, effort: cur.effort || null };
    saveState();
  }
  const mode = b.permissionMode || chatModes()[id] || cur.permissionMode || 'default';
  rememberMode(newId, mode);
  // The model picked for this chat (with this message, or earlier); else the one the Mac app has for it.
  const picked = b.model || chatModels()[id];
  rememberModel(newId, picked);
  // Its effort the same way.
  const effort = cleanEffort(b.effort) || chatEfforts()[id], ultracode = b.ultracode ?? !!chatUltracode()[id];
  rememberEffort(newId, { effort, ultracode });
  const r = new Runner({ id: newId, cwd: cur.cwd || HOME, model: picked || cur.model, effort: effort || cur.effort, ultracode, permissionMode: mode, resume: id, fork: !!b.fork });
  runners.set(newId, r);
  r.send(b.text || '', b.images || []);
  indexCache.at = 0; emit('sessions', {});
  return { id: newId, forked: !!b.fork };
}

function yieldToMac() {
  if (!runners.size) return;
  const live = liveProcesses();
  for (const r of [...runners.values()]) {
    if (live.has(r.id) && r.state === 'idle' && !r.pending.size) {
      console.log(`chat ${r.id} was picked up on the Mac; releasing Claude Remote's copy`);
      r.close();
    }
  }
}
setInterval(yieldToMac, 3000);

async function waitForExit(pid, ms) {
  const end = Date.now() + ms;
  while (Date.now() < end) { if (!pidAlive(pid)) return true; await new Promise(r => setTimeout(r, 200)); }
  return !pidAlive(pid);
}

// ---------- show phone turns in the Claude app ----------
// The Claude app only reads a chat's history when it starts, so after turns sent from the phone its window
// is behind until the app restarts (confirmed 12-10). Syncing = quit + reopen the app while none of its chats
// are working, and carry names changed in Omni over while it's closed (it would overwrite them otherwise).
const macSync = { running: false, at: 0, behindAt: 0, error: null };
if (remoteState.autoMacSync === undefined) remoteState.autoMacSync = true;
// Names changed in Omni before renames reached the Mac: send them over at the next sync.
setTimeout(() => {
  const recs = desktopRecords();
  for (const [id, v] of Object.entries(remoteState.sessions || {})) {
    if (v.title && !v.renamedAt && recs.has(id) && recs.get(id).title !== v.title) v.renamedAt = Date.now();
  }
}, 0);

function claudeAppPid() {
  try { return Number(execFileSync('/usr/bin/pgrep', ['-x', 'Claude'], { encoding: 'utf8', timeout: 3000 }).trim().split('\n')[0]) || null; } catch { return null; }
}
function macIdleSeconds() {
  try {
    const m = execFileSync('/usr/sbin/ioreg', ['-c', 'IOHIDSystem', '-d', '4'], { encoding: 'utf8', timeout: 3000 }).match(/"HIDIdleTime" = (\d+)/);
    return m ? Number(m[1]) / 1e9 : 0;
  } catch { return 0; }
}
const AWAY_AFTER = MAC_AWAY_AFTER;   // seconds without keyboard or mouse before prompts go to the phone
/// Someone to show a prompt from the Mac to: a phone that gets pushes, or Omni open on a phone or this Mac.
const canShowPrompts = () => push.canReach || clients.size > 0;
/// Settings › "Send Mac prompts to the phone even while I'm at the Mac" (config.json's macPromptsAtMac, off
/// unless turned on).
const macPromptsAtMac = () => config.macPromptsAtMac === true;
/// A prompt from a Claude app or Terminal chat on the Mac (the hook): a permission, a question or a plan
/// (PermissionRequest), or an MCP server's form (Elicitation). It's held for the phone only while nobody's at
/// the Mac (no keyboard or mouse for AWAY_AFTER seconds); otherwise, and as soon as someone's back, the hook
/// answers 204 and Claude asks on the Mac as usual. With macPromptsAtMac on, permissions, questions and plans
/// are held even while someone's at the Mac (pushed once they're away), counting on Claude showing its own
/// dialog beside the hook and stopping the hook when it's answered there. A form is never held while someone's
/// at the Mac: its hook runs before Claude shows the form. 204 = let the Mac ask, 202 = not this server
/// (nothing to show it on).
async function holdPermission(req, res, b) {
  // The hook names the chat by Claude Code's own id; its transcript's folder says which account it's in.
  const tp = String(b.transcript_path || '');
  const acct = CLAUDE_ACCOUNTS.find((a) => tp.startsWith(a.projectsDir + path.sep)) || CLAUDE_ACCOUNTS[0];
  const form = b.hook_event_name === 'Elicitation';
  const sid = b.session_id ? acct.prefix + String(b.session_id) : '', tool = form ? 'MCP' : String(b.tool_name || '');
  if (!canShowPrompts()) { res.writeHead(202); return res.end(); }
  const started = Date.now();
  const mine = runners.get(sid);
  const pass = () => { if (!res.writableEnded) { res.writeHead(204); res.end(); } };
  const gate = (idle) => macPromptGate({ form, idle, atMac: macPromptsAtMac() });
  // Omni's own chats already ask the phone.
  if ((mine && !mine.closed) || !sid || !gate(macIdleSeconds()).holds) return pass();
  const input = b.tool_input && typeof b.tool_input === 'object' ? b.tool_input : {};
  const suggestions = Array.isArray(b.permission_suggestions) ? b.permission_suggestions : [];
  let id = null, timer = null, pushed = false;
  const end = (out) => {
    clearInterval(timer);
    if (!finishApproval(id)) return;
    if (!out) return pass();
    send(res, 200, { hookSpecificOutput: form ? { hookEventName: 'Elicitation', ...out } : { hookEventName: 'PermissionRequest', decision: out } });
  };
  const payload = form ? { sessionId: sid, provider: acct.id, fromMac: true, ...claudeForm(b, acct.name) }
    : { sessionId: sid, provider: acct.id, tool, input, title: null, fromMac: true, canAlways: suggestions.length > 0, summary: clip(approvalSummary(tool, input), 4000) };
  id = addApproval(payload, async (a) => {
    if (form) return end(formResult(a));
    const d = claudeDecision(tool, input, a, suggestions);
    if (d.behavior === 'allow' && tool !== 'AskUserQuestion') delete d.updatedInput;   // only a question's answers change it
    end(d);
  }, { push: false });
  const pushOnce = () => { if (!pushed) { pushed = true; pushApproval(payload).catch(() => {}); } };
  if (macIdleSeconds() >= AWAY_AFTER) pushOnce();
  timer = setInterval(() => {
    const idle = macIdleSeconds();
    if (idle >= AWAY_AFTER) pushOnce();
    // Back at the Mac, it goes to Claude's own dialog; anything waits at most as long as the hook does.
    if (gate(idle).handsBack || Date.now() - started > 570_000) return end(null);
    // Answered in Claude's own dialog on the Mac: Claude goes on without the hook but doesn't stop it (tried with
    // Claude Code 2.1.346 in a terminal), so the box would stay on the phone. Claude marks the chat 'waiting'
    // while its dialog is up; when its status has moved on since the hook came in, it was answered there.
    const lp = liveProcesses().get(sid);
    if (lp && lp.status !== 'waiting' && lp.since > started) end(null);
  }, 2000);
  res.on('close', () => { if (!res.writableEnded) end(null); });   // the hook was stopped
  indexCache.at = 0; emit('sessions', {});
}
function desktopBusy() {
  return [...liveProcesses().values()].filter(p => p.entrypoint === 'claude-desktop' && p.status !== 'idle');
}
function noteMacBehind(id) {
  if (desktopRecords().has(id)) { macSync.behindAt = Date.now(); macSync.behind = true; }
}

/// Write names changed in Omni into the Claude app's chat records (only while the app is closed).
function applyTitlesToDesktop() {
  let n = 0;
  const want = Object.entries(remoteState.sessions || {}).filter(([, v]) => v.renamedAt && v.title && !(v.macTitleAt >= v.renamedAt));
  if (!want.length) return 0;
  const byId = new Map(want);
  for (const { acct, file } of desktopFiles()) {
    const r = loadJSON(file, null);
    const v = r?.cliSessionId && byId.get(acct.prefix + r.cliSessionId);
    if (!v) continue;
    if (r.title !== v.title) {
      r.title = v.title; r.titleSource = 'user';
      const tmp = file + '.omni-tmp';
      fs.writeFileSync(tmp, JSON.stringify(r), { mode: 0o600 }); fs.renameSync(tmp, file);
      n++;
    }
    v.macTitleAt = Date.now();
  }
  saveState();
  return n;
}

// With per-account desktop app folders (a profile switcher launches each account's Claude app with its own
// data), quitting "Claude" and opening it again would open the wrong account, so Omni doesn't.
const canSyncClaudeApp = !CLAUDE_ACCOUNTS.some((a) => a.ownApp);
async function syncClaudeApp({ background = false } = {}) {
  if (!canSyncClaudeApp) return { ok: false, error: 'This Mac runs a Claude app for each account, so Omni leaves reopening it to you.' };
  if (macSync.running) return { ok: false, error: 'Already updating the Claude app.' };
  const busy = desktopBusy();
  if (busy.length) return { ok: false, error: `${busy.length === 1 ? 'A chat is' : `${busy.length} chats are`} working in the Claude app on the Mac. Try again when ${busy.length === 1 ? 'it finishes' : 'they finish'}.` };
  macSync.running = true;
  try {
    const pid = claudeAppPid();
    if (pid) {
      // The app's own Quit (worked from this server 12-10); a plain quit signal if that doesn't answer.
      try { execFileSync('/usr/bin/osascript', ['-e', 'quit app "Claude"'], { timeout: 10000 }); } catch {}
      if (!await waitForExit(pid, 15000)) { try { process.kill(pid, 'SIGTERM'); } catch {} }
      if (!await waitForExit(pid, 15000)) return { ok: false, error: "The Claude app didn't close." };
    }
    const renamed = applyTitlesToDesktop();
    if (pid || !background) spawn('/usr/bin/open', background ? ['-g', '-a', 'Claude'] : ['-a', 'Claude'], { stdio: 'ignore', detached: true }).unref();
    macSync.at = Date.now(); macSync.behind = false; macSync.error = null;
    console.log(`Claude app synced (${background ? 'automatic' : 'from the phone'}${renamed ? `, ${renamed} renamed` : ''})`);
    return { ok: true, renamed };
  } catch (e) {
    macSync.error = e.message;
    return { ok: false, error: e.message };
  } finally { macSync.running = false; }
}

/// Automatic sync: a minute after the last phone turn on a chat the Claude app has, once nobody has
/// touched the Mac for 2 minutes (so it never closes the app under someone using it) and nothing is running.
setInterval(() => {
  if (!canSyncClaudeApp || !remoteState.autoMacSync || !macSync.behind || macSync.running) return;
  if (Date.now() - macSync.behindAt < 60_000) return;
  if ([...runners.values()].some(r => r.state === 'running' || r.pending.size)) return;
  if (macIdleSeconds() < 120 || desktopBusy().length) return;
  syncClaudeApp({ background: true }).catch(() => {});
}, 15_000);

function macSyncStatus() {
  return { available: canSyncClaudeApp, auto: canSyncClaudeApp && !!remoteState.autoMacSync, behind: canSyncClaudeApp && !!macSync.behind, lastAt: macSync.at || null, running: macSync.running, error: macSync.error };
}

// ---------- auth (Claude Code login for this Mac) ----------
let loginProc = null;
let loginState = { running: false, url: null, output: '' };
function authStatus(acct = CLAUDE_ACCOUNTS[0]) {
  try {
    const out = execFileSync(cliBin(), ['auth', 'status'], { env: claudeEnv(acct), timeout: 15000 }).toString();
    const j = JSON.parse(out);
    return { loggedIn: !!j.loggedIn, method: j.authMethod, expiresAt: j.loginExpiresAt };
  } catch (e) {
    try { const j = JSON.parse(e.stdout?.toString() || ''); return { loggedIn: !!j.loggedIn, method: j.authMethod }; } catch {}
    return { loggedIn: false, error: String(e.message || e).slice(0, 300) };
  }
}
function startLogin() {
  if (loginProc) return loginState;
  const urlFile = path.join(DATA_DIR, 'login-url.txt');
  try { fs.unlinkSync(urlFile); } catch {}
  const browserScript = path.join(DATA_DIR, 'capture-browser.sh');
  fs.writeFileSync(browserScript, `#!/bin/sh\nprintf '%s' "$1" > '${urlFile}'\n`, { mode: 0o700 });
  loginState = { running: true, url: null, output: '' };
  loginProc = spawn(cliBin(), ['auth', 'login', '--claudeai'], { env: { ...claudeEnv(CLAUDE_ACCOUNTS[0]), BROWSER: browserScript }, stdio: ['pipe', 'pipe', 'pipe'] });
  const onData = (d) => {
    loginState.output = (loginState.output + d.toString()).slice(-6000);
    // Prefer the printed manual-code link: it works from a phone (the browser link redirects to localhost on this Mac).
    const m = loginState.output.match(/visit:\s*(https:\/\/\S+)/) || loginState.output.match(/(https:\/\/\S+)/);
    if (m) loginState.url = m[1];
  };
  loginProc.stdout.on('data', onData);
  loginProc.stderr.on('data', onData);
  const poll = setInterval(() => { try { const u = fs.readFileSync(urlFile, 'utf8').trim(); if (u && !loginState.url) loginState.url = u; } catch {} }, 500);
  loginProc.on('exit', (code) => { clearInterval(poll); loginState.running = false; loginState.exitCode = code; loginProc = null; });
  return loginState;
}

// ---------- HTTP ----------
function send(res, code, body, type = 'application/json') {
  res.writeHead(code, { 'content-type': type, 'cache-control': 'no-store' });
  res.end(type === 'application/json' ? JSON.stringify(body) : body);
}
/// A picture's bytes. One kept in a chat's history never changes, so it's cached for good; one read from a file
/// (an image Codex looked at, which may be written again) is kept a few minutes, then checked by its size and date.
function sendImage(req, res, img) {
  const headers = { 'content-type': img.type, 'content-length': img.buf.length, 'x-content-type-options': 'nosniff' };
  if (img.file) {
    const etag = `"${img.file.size.toString(36)}-${Math.floor(img.file.mtimeMs).toString(36)}"`;
    Object.assign(headers, { etag, 'cache-control': 'private, max-age=300' });
    if (req.headers['if-none-match'] === etag) { res.writeHead(304, { etag, 'cache-control': headers['cache-control'] }); return res.end(); }
  } else headers['cache-control'] = 'private, max-age=31536000, immutable';
  res.writeHead(200, headers);
  res.end(img.buf);
}
async function body(req, limit = 40 * 1024 * 1024) {
  const chunks = []; let n = 0;
  for await (const c of req) { n += c.length; if (n > limit) throw new Error('too large'); chunks.push(c); }
  const s = Buffer.concat(chunks).toString();
  return s ? JSON.parse(s) : {};
}
function tokenOk(t) {
  if (!t) return false;
  const a = Buffer.from(String(t)); const b = Buffer.from(config.token);
  if (a.length === b.length && crypto.timingSafeEqual(a, b)) return true;
  return !!accounts.check(String(t));   // a phone signed in with the password or a pairing code
}
const isLocal = (req) => ['127.0.0.1', '::1', '::ffff:127.0.0.1'].includes(req.socket.remoteAddress || '');
let computerName = null;
function macName() {
  if (config.displayName) return config.displayName;
  if (computerName === null) { try { computerName = execFileSync('/usr/sbin/scutil', ['--get', 'ComputerName'], { timeout: 3000 }).toString().trim(); } catch { computerName = ''; } }
  return computerName || os.hostname().replace(/\.(local|lan)$/, '');
}
// The address this request reached the server at (the phone uses http://<tailscale ip>:<port>).
function requestOrigin(req) {
  const h = String(req.headers.host || '');
  if (!/^(\[[0-9a-f:.]+\]|[\w.-]+)(:\d{1,5})?$/i.test(h)) return null;
  return `${req.headers['x-forwarded-proto'] === 'https' ? 'https' : 'http'}://${h}`;
}
function cookieToken(req) {
  const m = String(req.headers.cookie || '').match(/(?:^|;\s*)cr_token=([\w-]+)/);
  return m ? m[1] : '';
}
// Header/query key wins when given; otherwise the login cookie. The cookie matters on iPhone:
// a Home Screen app has its own storage, but iOS copies Safari's cookies into it when it's added.
function authed(req, url) {
  const t = req.headers['x-token'] || url.searchParams.get('token') || '';
  return t ? tokenOk(t) : tokenOk(cookieToken(req));
}
const AUTH_COOKIE = () => `cr_token=${config.token}; Path=/; Max-Age=31536000; HttpOnly; SameSite=Lax`;
const STATIC = { '/': 'index.html', '/index.html': 'index.html', '/app.js': 'app.js', '/style.css': 'style.css', '/manifest.json': 'manifest.json', '/icon.svg': 'icon.svg', '/icon-192.png': 'icon-192.png', '/icon-512.png': 'icon-512.png', '/sw.js': 'sw.js',
  // xterm.js for the page's terminal (MIT, see public/vendor/xterm/LICENSE), loaded only when a terminal opens.
  '/vendor/xterm/xterm.mjs': 'vendor/xterm/xterm.mjs', '/vendor/xterm/addon-fit.mjs': 'vendor/xterm/addon-fit.mjs', '/vendor/xterm/xterm.css': 'vendor/xterm/xterm.css' };
const TYPES = { html: 'text/html; charset=utf-8', js: 'text/javascript', mjs: 'text/javascript', css: 'text/css', json: 'application/json', svg: 'image/svg+xml', png: 'image/png' };

/// The request's address, or null when it can't be read (an absolute URL with a bad port, say).
function requestURL(req) {
  try { return new URL(req.url, 'http://x'); } catch { return null; }
}

async function handle(req, res) {
  const url = requestURL(req);
  if (!url) return send(res, 400, { error: 'bad request' });
  const p = url.pathname;
  if (p === '/manifest.json' && req.method === 'GET') {
    // When the page is already signed in, launch the Home Screen app with the key, so it starts paired.
    const man = JSON.parse(await fsp.readFile(path.join(HERE, 'public', 'manifest.json'), 'utf8'));
    if (tokenOk(cookieToken(req))) man.start_url = `/#token=${config.token}`;
    res.writeHead(200, { 'content-type': 'application/manifest+json', 'cache-control': 'no-store' });
    return res.end(JSON.stringify(man));
  }
  if (STATIC[p] && req.method === 'GET') {
    const f = path.join(HERE, 'public', STATIC[p]);
    try { const buf = await fsp.readFile(f); res.writeHead(200, { 'content-type': TYPES[f.split('.').pop()], 'cache-control': 'no-cache' }); return res.end(buf); }
    catch { return send(res, 404, { error: 'not found' }); }
  }
  if (p === '/pair' && req.method === 'GET') {
    // Only shown on the Mac itself.
    const ra = req.socket.remoteAddress || '';
    if (!(ra === '127.0.0.1' || ra === '::1' || ra === '::ffff:127.0.0.1')) return send(res, 403, 'Open this page on the Mac itself.', 'text/plain');
    const links = pairLinks();
    const base = links[0].url.split('/#')[0];
    links.unshift({ label: 'iPhone app (scan with Camera)', url: `clauderemote://pair?u=${encodeURIComponent(base)}&k=${config.token}` });
    const qrs = await Promise.all(links.map(l => QRCode.toString(l.url, { type: 'svg', margin: 1 })));
    return send(res, 200, `<!DOCTYPE html><meta name="viewport" content="width=device-width"><title>Pair a device</title>
<style>body{font:15px -apple-system,system-ui;background:#1a1915;color:#ecebe6;display:grid;place-items:center;min-height:100vh;margin:0}
.c{display:flex;gap:40px;flex-wrap:wrap;justify-content:center;text-align:center}.q{background:#fff;padding:12px;border-radius:14px;width:260px}
code{word-break:break-all;font-size:12px;color:#a29f94;display:block;max-width:300px;margin-top:8px}h1{color:#d97757}</style>
<div><h1 style="text-align:center">Pair your phone or laptop</h1><p style="text-align:center;color:#a29f94">Scan with the device's camera (it must be on your Tailscale network), then Add to Home Screen.</p>
<div class="c">${links.map((l, i) => `<div><div class="q">${qrs[i]}</div><b>${l.label}</b><code>${l.url.replace(/token=.*/, 'token=…')}</code></div>`).join('')}</div></div>`, 'text/html; charset=utf-8');
  }
  if (p.startsWith('/ota/') && req.method === 'GET') {
    // iPhone app install files. No key: iOS's installer can't send one. Reachable on the tailnet only.
    const name = p.slice(5) || 'index.html';
    if (!/^[\w.-]+$/.test(name)) return send(res, 404, { error: 'not found' });
    try {
      const buf = await fsp.readFile(path.join(DATA_DIR, 'ota', name));
      const ct = { html: 'text/html; charset=utf-8', plist: 'text/xml', png: 'image/png' }[name.split('.').pop()] || 'application/octet-stream';
      console.log(`ota ${name} ${req.headers['user-agent'] || ''}`);
      res.writeHead(200, { 'content-type': ct, 'content-length': buf.length, 'cache-control': 'no-store' });
      return res.end(buf);
    } catch { return send(res, 404, { error: 'not found' }); }
  }
  if ((p === '/apps' || p.startsWith('/apps/')) && req.method === 'GET') {
    // The app hub's install pages, manifests, icons and builds. No key, like /ota/: tailnet only.
    if (await hub.serve(req, res, p) !== false) return;
  }
  if (!p.startsWith('/api/')) return send(res, 404, { error: 'not found' });

  // ----- signing in (no key yet) -----
  if (p === '/api/hello' && req.method === 'GET') {
    return send(res, 200, { app: 'omni', name: macName(), version: '2.0', login: accounts.hasPassword, edition: EDITION });
  }
  if ((p === '/api/login' || p === '/api/pair') && req.method === 'POST') {
    const addr = req.socket.remoteAddress || '';
    if (accounts.limited(addr)) return send(res, 429, { error: 'Too many tries. Wait a few minutes and try again.' });
    const b = await body(req, 64 * 1024);
    const ok = p === '/api/login' ? accounts.checkPassword(String(b.password || '')) : accounts.useCode(b.code);
    if (!ok) {
      accounts.failed(addr);
      return send(res, 401, { error: p === '/api/login' ? (accounts.hasPassword ? "That password isn't right." : 'Set a password in Omni Connect on the Mac first.') : 'That code is wrong or has expired. Show a new one on the Mac.' });
    }
    const { token } = accounts.issue(b.device, p === '/api/login' ? 'password' : 'code');
    console.log(`signed in: ${String(b.device || 'a phone').slice(0, 60)} (${p === '/api/login' ? 'password' : 'code'})`);
    return send(res, 200, { token, name: macName() });
  }

  // ----- Omni Connect (the Mac app) talks to its server here: this Mac only, with the main key -----
  if (p.startsWith('/api/admin/')) {
    const t = req.headers['x-token'] || '';
    const a = Buffer.from(String(t)), m = Buffer.from(config.token);
    if (!isLocal(req) || a.length !== m.length || !crypto.timingSafeEqual(a, m)) return send(res, 403, { error: 'Mac only' });
    if (p === '/api/admin/status' && req.method === 'GET') {
      const ip = tailscaleIP(), dns = tailscaleDNS();
      let bin = null;
      try { bin = cliBin(); } catch {}
      const found = !!bin?.startsWith('/');
      const claudes = CLAUDE_ACCOUNTS.map((a) => ({ a, st: found ? authStatus(a) : { loggedIn: false } }));
      const claude = found ? { path: bin, found: true, ...claudes[0].st } : { path: null, found: false, loggedIn: false };
      // What the window shows under "AI tools": exactly what the server will run.
      const tools = [
        ...claudes.map(({ a, st }) => ({ id: a.id, name: CLAUDE_ACCOUNTS.length > 1 ? a.name : 'Claude Code', found, path: found ? bin : null, ready: !!st.loggedIn,
          note: !found ? 'Not installed. Get it at claude.com/claude-code, then run claude in Terminal and type /login.'
            : st.loggedIn ? `Signed in${st.method ? ' (' + st.method + ')' : ''}` : `Installed but not signed in. In Terminal, run ${a.custom ? `CLAUDE_CONFIG_DIR="${a.dir}" claude` : 'claude'} and type /login.` })),
        ...PROVIDER_LIST.map((x) => {
          const bin = x.bin || x.cli || null;
          return { id: x.id, name: x.name || x.id, found: !!bin, path: bin, ready: !!bin,
            note: bin ? 'Ready' : x.id === 'codex' ? 'Not installed. Run: npm i -g @openai/codex, then codex login.' : x.id === 'forge' ? 'Not installed. Set up Forge from github.com/drewddudney/local-AI-tools (scripts/install-engine.sh).' : 'Not installed.' };
        }),
      ];
      return send(res, 200, {
        name: macName(), edition: EDITION, port: config.port, tailscale: { ip, dns }, hasPassword: accounts.hasPassword, password: accounts.shownPassword,
        address: dns ? `${dns.split('.')[0]}` : ip, url: ip ? `http://${ip}:${config.port}` : null, dnsUrl: dns ? `http://${dns}:${config.port}` : null,
        devices: accounts.list(), push: push.status(), claude, tools, terminal: { on: terminalAllowed(), open: terminals.count },
        providers: [...CLAUDE_ACCOUNTS.map((a) => a.id), ...PROVIDER_LIST.map((x) => x.id)], localModels: (await assistants.summary().catch(() => [])).filter?.(a => a.kind === 'chat') ?? [],
      });
    }
    if (p === '/api/admin/password' && req.method === 'POST') { const r = accounts.setPassword((await body(req)).password); return send(res, r.ok ? 200 : 400, r); }
    // Separate Claude accounts (Settings › AI tools in Omni Connect). Saved now, used from the next start.
    if (p === '/api/admin/claude-accounts' && req.method === 'GET') return send(res, 200, claudeAccountsSetting());
    if (p === '/api/admin/claude-accounts' && req.method === 'POST') { saveClaudeAccounts(await body(req, 64 * 1024)); return send(res, 200, claudeAccountsSetting()); }
    // "Allow Terminal from paired devices" (Settings › Phone in Omni Connect). Off closes every open terminal.
    if (p === '/api/admin/terminal' && req.method === 'GET') return send(res, 200, { on: terminalAllowed(), open: terminals.count });
    if (p === '/api/admin/terminal' && req.method === 'POST') {
      const b = await body(req, 4096);
      if (typeof b.on !== 'boolean') return send(res, 400, { error: 'Say whether Terminal is on.' });
      config.terminal = b.on;
      saveJSON(CONFIG_FILE, config);
      if (!b.on) terminals.closeAll('turned off');
      console.log(`terminal: ${b.on ? 'allowed' : 'turned off'} from Omni Connect`);
      return send(res, 200, { on: terminalAllowed(), open: terminals.count });
    }
    if (p === '/api/admin/name' && req.method === 'POST') { config.displayName = String((await body(req)).name || '').slice(0, 60) || undefined; saveJSON(CONFIG_FILE, config); return send(res, 200, { name: macName() }); }
    if (p === '/api/admin/pair-code' && req.method === 'POST') {
      const { code, expiresAt } = accounts.newCode();
      const ip = tailscaleIP(), dns = tailscaleDNS();
      const u = dns ? `http://${dns}:${config.port}` : ip ? `http://${ip}:${config.port}` : `http://127.0.0.1:${config.port}`;
      const link = `clauderemote://pair?u=${encodeURIComponent(u)}&c=${code}`;
      return send(res, 200, { code, expiresAt, url: u, link, qr: await QRCode.toString(link, { type: 'svg', margin: 1 }) });
    }
    const dm = p.match(/^\/api\/admin\/devices\/([a-f0-9]+)\/revoke$/);
    if (dm && req.method === 'POST') return send(res, 200, { ok: accounts.revoke(dm[1]), devices: accounts.list() });
    if (p === '/api/admin/push-key' && req.method === 'POST') {
      const b = await body(req);
      const r = await push.adopt(b.pem, b.keyId, b.teamId);
      return send(res, r.ok ? 200 : 400, { ...r, push: push.status() });
    }
    return send(res, 404, { error: 'not found' });
  }

  // ----- Claude Code's permission hook (this Mac only, with the hook's own secret) -----
  if (p === '/api/hook/permission' && req.method === 'POST') {
    if (!isLocal(req) || !permHook.checks(req.headers['x-omni-hook'])) return send(res, 403, { error: 'Mac only' });
    return holdPermission(req, res, await body(req, 2 * 1024 * 1024));
  }

  if (!authed(req, url)) return send(res, 401, { error: 'bad token' });

  // A video (or any file) from the phone, saved as-is for Claude to open. Uploads are cleared after a week.
  if (p === '/api/upload' && req.method === 'POST') {
    const ext = String(url.searchParams.get('ext') || 'bin').toLowerCase().replace(/[^a-z0-9]/g, '').slice(0, 8) || 'bin';
    fs.mkdirSync(UPLOAD_DIR, { recursive: true });
    const file = path.join(UPLOAD_DIR, `${Date.now()}-${crypto.randomBytes(4).toString('hex')}.${ext}`);
    const LIMIT = 1024 * 1024 * 1024;
    let size = 0, tooBig = false;
    const out = fs.createWriteStream(file, { mode: 0o600 });
    await new Promise((resolve, reject) => {
      req.on('data', (c) => { size += c.length; if (size > LIMIT && !tooBig) { tooBig = true; req.unpipe(out); out.destroy(); } });
      req.on('error', reject);
      out.on('error', reject);
      out.on('finish', resolve); out.on('close', resolve);
      req.pipe(out);
    });
    if (tooBig || !size) { fs.rmSync(file, { force: true }); return send(res, tooBig ? 413 : 400, { error: tooBig ? 'That file is over 1 GB.' : 'Empty file' }); }
    return send(res, 200, { path: file, size });
  }

  // Settings the phone can change, saved in config.json. Off unless turned on:
  //   macPromptsAtMac  prompts from the Mac's Claude app and Terminal go to the phone even while someone's at the Mac
//   suggestions      Claude Code guesses your next message after each turn (from the next turn on)
  if (p === '/api/settings' && req.method === 'GET') return send(res, 200, ownerSettings());
  if (p === '/api/settings' && req.method === 'POST') {
    const b = await body(req, 64 * 1024);
    for (const k of Object.keys(ownerSettings())) if (typeof b[k] === 'boolean') config[k] = b[k];
    suggestions.enabled = suggestOn();
    saveJSON(CONFIG_FILE, config);
    return send(res, 200, ownerSettings());
  }
  // Settings › Notifications › "Approve from notifications": installs or removes the Claude Code hook.
  if (p === '/api/push/approvals' && req.method === 'GET') return send(res, 200, { enabled: permHook.installed() });
  if (p === '/api/push/approvals' && req.method === 'POST') {
    const b = await body(req);
    try { return send(res, 200, { enabled: permHook.setEnabled(b.enabled !== false) }); }
    catch (e) { return send(res, 500, { error: `Couldn't update Claude's settings: ${e.message}` }); }
  }
  if (cookieToken(req) !== config.token && p !== '/api/forget') res.setHeader('set-cookie', AUTH_COOKIE());

  // SSE
  if (p === '/api/events') {
    const session = url.searchParams.get('session') || null;
    res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-store', connection: 'keep-alive', 'x-accel-buffering': 'no' });
    res.write('retry: 2000\n\n');
    const c = { res, session };
    clients.add(c);
    const rt = session ? route(session) : null;
    if (session && rt) rt.p.watch(rt.raw);
    else if (session && rt === null) watchSession(session);
    // A sub-agent's page (opened from its row) follows its own transcript too, under its own id.
    const agent = url.searchParams.get('agent');
    if (session && agent && /^[\w-]{1,80}$/.test(agent)) {
      if (rt) { c.stream = rt.p.prefix + agent; rt.p.watch(agent); }
      else if (rt === null) c.stream = watchAgent(session, agent);
    }
    for (const a of approvals.values()) res.write(`event: approval\ndata: ${JSON.stringify(a.payload)}\n\n`);
    if (session && rt) {
      for (const [ev, d] of rt.p.hello(rt.raw)) res.write(`event: ${ev}\ndata: ${JSON.stringify(d)}\n\n`);
    } else if (session && runners.has(session)) {
      const r = runners.get(session);
      res.write(`event: state\ndata: ${JSON.stringify({ id: session, state: r.state, model: r.model, permissionMode: r.permissionMode, ...r.bgInfo() })}\n\n`);
      if (r.partial) res.write(`event: partial\ndata: ${JSON.stringify({ id: session, text: r.partial })}\n\n`);
    }
    req.on('close', () => {
      clients.delete(c);
      if (session && rt) rt.p.unwatch(rt.raw); else if (session && rt === null) unwatchSession(session);
      if (c.stream) { if (rt) rt.p.unwatch(agent); else unwatchAgent(c.stream); }
    });
    return;
  }

  // The Omni app says which build it is, so the app hub knows exactly what's installed.
  const cb = req.headers['x-client-bundle'], cbuild = req.headers['x-client-build'];
  if (cb && cbuild && /^[\w.-]+$/.test(cb)) hub.noteInstall(String(cb), String(cbuild), String(req.headers['x-client-version'] || ''), 'app');

  if (p === '/api/apps' && req.method === 'GET') {
    if (url.searchParams.has('phone')) await hub.recheckPhone();
    return send(res, 200, await hub.list({ fresh: url.searchParams.has('fresh'), chats: await sessionIndex(), deletedChats: hiddenChats(), origin: requestOrigin(req) }));
  }
  const dm = p.match(/^\/api\/apps\/([\w.-]+)\/archive$/);
  if (dm && req.method === 'POST') {
    // Moves an app to the Archived list (the build stays on the Mac); { restore: true } brings it back.
    const b = await body(req);
    hub.setHidden(dm[1], !b.restore);
    return send(res, 200, { ok: true });
  }
  const im = p.match(/^\/api\/apps\/([\w.-]+)\/installed$/);
  if (im && req.method === 'POST') {
    // "I have this one": marked by hand from the phone.
    const a = await hub.find(im[1]);
    if (!a) return send(res, 404, { error: 'no such app' });
    const b = await body(req);
    if (b.installed === false) hub.forgetInstall(a.bundleId);
    else hub.noteInstall(a.bundleId, a.build, a.version, 'marked');
    return send(res, 200, { ok: true });
  }

  // Assistants: Codex Dots, Claude Duet, local models and anything else with a chat endpoint.
  if (p === '/api/assistants' && req.method === 'GET') return send(res, 200, { assistants: await assistants.summary() });
  if (p === '/api/assistants' && req.method === 'POST') {
    try { return send(res, 200, { id: assistants.upsert(await body(req)) }); }
    catch (e) { return send(res, 400, { error: 'bad_request', message: e.message }); }
  }
  if (p === '/api/assistants/order' && req.method === 'POST') { assistants.reorder((await body(req)).ids); return send(res, 200, { ok: true }); }
  const am = p.match(/^\/api\/assistants\/([\w-]+)\/(history|chat|reset|delete|weblog|stop)$/);
  if (am) {
    const [, aid, what] = am;
    if (!assistants.get(aid)) return send(res, 404, { error: 'not_found', message: 'No such assistant' });
    if (what === 'history') {
      try { return send(res, 200, { messages: await assistants.history(aid), answering: assistants.answering(aid) }); }
      catch (e) { return send(res, 502, { error: 'unreachable', message: e.message }); }
    }
    if (what === 'stop' && req.method === 'POST') return send(res, 200, { stopped: await assistants.stop(aid) });
    if (what === 'weblog' && req.method === 'POST') {
      // What a web assistant's page did on the phone (address, title, errors), for fixing blank pages.
      const b = await body(req);
      try { fs.appendFileSync(path.join(DATA_DIR, 'assistants', 'weblog.txt'), `${new Date().toISOString()} ${aid} ${String(b.line || '').slice(0, 500).replace(/\n/g, ' ')}\n`); } catch {}
      return send(res, 200, { ok: true });
    }
    if (what === 'reset' && req.method === 'POST') { assistants.reset(aid); return send(res, 200, { ok: true }); }
    if (what === 'delete' && req.method === 'POST') { assistants.remove(aid); return send(res, 200, { ok: true }); }
    if (what === 'chat' && req.method === 'POST') {
      const b = await body(req);
      if (!String(b.text || '').trim()) return send(res, 400, { error: 'bad_request', message: 'Empty message' });
      try { return await assistants.chat(aid, String(b.text), res); }
      catch (e) { if (!res.headersSent) return send(res, 400, { error: 'bad_request', message: e.message }); res.end(); return; }
    }
  }

  // A picture in a chat (providers/images.mjs): /api/sessions/<chat>/image/<item>/<n>.
  const pm = p.match(/^\/api\/sessions\/([^/]+)\/image\/([^/]+)\/(\d{1,4})$/);
  if (pm && req.method === 'GET') {
    let id, item;
    try { id = decodeURIComponent(pm[1]); item = decodeURIComponent(pm[2]); } catch { return send(res, 400, { error: 'bad address' }); }
    // Chat ids as the other routes take them: a Claude chat's uuid (with its account), or a Codex or Forge thread.
    if (!/^(?:(?:claude-[\w-]+:)?[0-9a-f-]{36}|(?:codex|forge):[\w.-]+)$/i.test(id) || !/^[\w.:-]{1,200}$/.test(item)) return send(res, 404, { error: 'not found' });
    const rt = route(id);
    if (rt === undefined || (rt === null && !accountOf(id))) return send(res, 404, { error: 'not found' });
    const src = rt ? await rt.p.image(rt.raw, item, Number(pm[3])) : await claudeImage(id, item, Number(pm[3]));
    const img = await readImage(src);
    if (!img) return send(res, 404, { error: 'No such picture' });
    return sendImage(req, res, img);
  }

  if (p === '/api/sessions' && req.method === 'GET') {
    // Chats deleted from Omni stay on the Mac; ?deleted=1 lists them so they can be restored.
    const all = await sessionIndex(url.searchParams.has('fresh'));
    const want = url.searchParams.has('deleted');
    return send(res, 200, { sessions: all.filter(s => !!hiddenChats()[s.id] === want) });
  }
  if (p === '/api/sessions/delete' && req.method === 'POST') {
    const b = await body(req);
    const id = String(b.id || '');
    if (!id) return send(res, 400, { error: 'no id' });
    if (b.restore) delete hiddenChats()[id]; else hiddenChats()[id] = Date.now();
    saveState(); indexCache.at = 0; emit('sessions', {});
    return send(res, 200, { ok: true });
  }

  // Phone notifications.
  if (p === '/api/mac/claude-sync' && req.method === 'GET') return send(res, 200, macSyncStatus());
  if (p === '/api/mac/claude-sync' && req.method === 'POST') {
    const b = await body(req);
    if (typeof b.auto === 'boolean') { remoteState.autoMacSync = b.auto; saveState(); return send(res, 200, macSyncStatus()); }
    const r = await syncClaudeApp();
    return send(res, r.ok ? 200 : 409, { ...macSyncStatus(), ...r });
  }
  if (p === '/api/usage' && req.method === 'GET') {
    const u = await usage.get(url.searchParams.get('fresh') === '1');
    // Claude's numbers come from Claude Code itself, so every edition can show them.
    return send(res, 200, u);
  }
  if (p === '/api/push' && req.method === 'GET') { await push.findKey(); return send(res, 200, push.status()); }
  if (p === '/api/push/register' && req.method === 'POST') {
    const b = await body(req);
    if (b.enabled === false) push.unregister(String(b.token || ''));
    else if (!push.register(String(b.token || ''), b.env === 'production' ? 'production' : 'development', b.topic || req.headers['x-client-bundle'])) return send(res, 400, { error: 'bad token' });
    return send(res, 200, push.status());
  }
  if (p === '/api/push/key' && req.method === 'POST') {
    const b = await body(req);
    const r = await push.adopt(b.pem, b.keyId, b.teamId);
    if (!r.ok) return send(res, 400, { error: r.error });
    return send(res, 200, push.status());
  }
  if (p === '/api/push/test' && req.method === 'POST') {
    if (!push.ready) return send(res, 409, { error: 'No push key on the Mac yet' });
    await push.notify({ title: 'Omni', subtitle: 'Test', body: 'Notifications are working.', chatId: '', kind: 'test' });
    return send(res, 200, push.status());
  }


  if (p === '/api/providers' && req.method === 'GET') {
    const [others, voice] = await Promise.all([
      Promise.all(PROVIDER_LIST.map((pv) => withTimeout(pv.info().catch((e) => ({ id: pv.id, name: pv.name, available: false, error: e.message, models: [], modes: [] })), 8000,
        { id: pv.id, name: pv.name, available: false, error: 'Not responding', models: [], modes: [] }))),
      PROVIDERS.forge ? forgeVoice.available() : false,
    ]);
    // `voice`: Forge's voice line answers, so Forge chats offer a call to Aster.
    if (voice) for (const x of others) if (x.id === 'forge' && x.available) x.voice = true;
    // Each Claude account is its own app. `kind` says which apps are Claude, and `short` is a tab's name.
    // `defaultModel` and `effort`: what a chat uses when nothing is picked for it.
    const claudes = CLAUDE_ACCOUNTS.map((a) => {
      const d = claudeDefaults.get(a);
      return { ...CLAUDE_INFO, id: a.id, name: a.name, short: a.short || undefined, kind: 'claude', ultracode: d.ultracode, ...(d.model ? { defaultModel: d.model } : {}), ...(d.effort ? { effort: d.effort } : {}) };
    });
    return send(res, 200, { providers: [...claudes, ...others] });
  }

  // Terminal (its own key check is the one above; the switch is checked in there).
  if (await terminals.handle(req, res, url, { send, body })) return;

  if (p === '/api/folders' && req.method === 'GET') {
    const list = await sessionIndex();
    const counts = new Map();
    for (const s of list) if (s.cwd) counts.set(s.cwd, (counts.get(s.cwd) || 0) + 1);
    const folders = [...counts.entries()].sort((a, b) => b[1] - a[1]).map(([f]) => f).filter(f => fs.existsSync(f));
    return send(res, 200, { folders, home: HOME });
  }

  if (p === '/api/browse' && req.method === 'GET') {
    const dir = url.searchParams.get('dir') || HOME;
    try {
      const ents = await fsp.readdir(dir, { withFileTypes: true });
      const dirs = ents.filter(e => e.isDirectory() && !e.name.startsWith('.')).map(e => e.name).sort((a, b) => a.localeCompare(b));
      return send(res, 200, { dir, parent: path.dirname(dir), dirs });
    } catch (e) { return send(res, 400, { error: String(e.message) }); }
  }

  if (p === '/api/auth' && req.method === 'GET') return send(res, 200, { ...authStatus(), login: loginState });
  // Signing in to Claude from the phone relays the Claude sign-in, so only the owner's own copy offers it.
  if ((p === '/api/auth/login' || p === '/api/auth/code') && !OWNER) return send(res, 403, { error: 'Sign in to Claude Code on the Mac itself: open Terminal, run claude, then type /login.' });
  if (p === '/api/auth/login' && req.method === 'POST') { startLogin(); await new Promise(r => setTimeout(r, 2500)); return send(res, 200, loginState); }
  if (p === '/api/auth/code' && req.method === 'POST') {
    const { code } = await body(req);
    if (!loginProc) return send(res, 400, { error: 'No sign-in in progress' });
    loginProc.stdin.write(String(code).trim() + '\n');
    await new Promise(r => setTimeout(r, 4000));
    return send(res, 200, { ...authStatus(), login: loginState });
  }

  if (p === '/api/sessions/new' && req.method === 'POST') {
    const b = await body(req);
    const cwd = b.cwd || HOME;
    if (!fs.existsSync(cwd)) return send(res, 400, { error: `Folder not found: ${cwd}` });
    if (b.provider && !isClaudeApp(b.provider)) {
      const pv = PROVIDERS[b.provider];
      if (!pv) return send(res, 400, { error: `Unknown app: ${b.provider}` });
      const r = await pv.create({ ...b, cwd });
      rememberModel(r.id, b.model);
      rememberEffort(r.id, { effort: b.effort });
      indexCache.at = 0; emit('sessions', {});
      return send(res, 200, r);
    }
    const id = (CLAUDE_BY_ID.get(b.provider) || CLAUDE_ACCOUNTS[0]).prefix + crypto.randomUUID();
    const title = (b.title || b.text || 'New chat').replace(/\s+/g, ' ').slice(0, 80);
    // The effort picked for the chat stays with it: a chat opened again later runs at the same effort.
    const effort = CLAUDE_INFO.efforts.some((e) => e.id === b.effort) ? b.effort : null, ultracode = b.ultracode === true;
    remoteState.sessions[id] = { title, cwd, createdAt: Date.now(), model: b.model || null, effort };
    saveState();
    rememberMode(id, b.permissionMode);
    rememberModel(id, b.model);
    rememberEffort(id, { effort, ultracode });
    const r = new Runner({ id, cwd, model: b.model, permissionMode: b.permissionMode, effort, ultracode });
    runners.set(id, r);
    r.send(b.text || '', b.images || []);
    indexCache.at = 0; emit('sessions', {});
    return send(res, 200, { id });
  }

  // A sub-agent's own transcript (read only), with what its row shows and the agents it started in turn.
  let m = p.match(/^\/api\/sessions\/([^/]+)\/agents\/([\w-]{1,80})$/);
  if (m && req.method === 'GET') {
    const id = decodeURIComponent(m[1]), agentId = m[2], limit = Number(url.searchParams.get('limit')) || 0;
    const rt = route(id);
    if (rt) return send(res, 200, await rt.p.readAgent(rt.raw, agentId, limit));
    if (rt === undefined || !accountOf(id) || !/^(claude-[\w-]+:)?[0-9a-f-]{36}$/.test(id)) return send(res, 404, { error: 'Unknown chat' });
    readTranscriptSync(id);
    const c = readAgentTranscriptSync(id, agentId);
    if (!c) return send(res, 404, { error: 'No such agent' });
    const offset = limit && c.items.length > limit ? c.items.length - limit : 0;
    return send(res, 200, { agent: agentInfo(id, agentId, c.file), items: c.items.slice(offset), total: c.items.length, offset,
      stream: `${id}/agents/${agentId}`, agents: c.agents.list(chatProc(id)) });
  }

  m = p.match(/^\/api\/sessions\/((?:codex|forge)(?::|%3A)[\w.%-]+)(?:\/(\w+))?$/i);
  if (m) {
    const id = decodeURIComponent(m[1]);
    const action = m[2];
    const rt = route(id);
    if (!rt) return send(res, 404, { error: 'That app isn\'t connected' });
    const { p: pv, raw } = rt;
    if (!action && req.method === 'GET') {
      const out = await pv.read(raw, Number(url.searchParams.get('limit')) || 0);
      return send(res, 200, { ...out, session: out.session && { ...out.session, ...picks(id) }, waiting: waitingList(id) });
    }
    if (action === 'waiting' && req.method === 'POST') {
      // { qid, do: 'cancel' } (or 'dismiss') drops one. 'now' and 'retry' try to send at once; while the Codex
      // app still has the chat open they keep waiting (409 says why), as nothing here can take it from the app.
      const b = await body(req);
      if (b.do === 'cancel' || b.do === 'dismiss') {
        dropWaiting(id, b.qid);
        emitWaiting(id);
        return send(res, 200, { ok: true });
      }
      if (b.do === 'now' || b.do === 'retry') {
        if (b.do === 'retry' && !requeueFailed(id, b.qid)) return send(res, 404, { error: 'That message is gone.' });
        if (b.do === 'now') requeueFailed(id);
        const out = await sendProviderWaiting(id, rt);
        if (out?.held) return send(res, 409, { error: 'busy', locked: true, message: `${out.held.split(' on your Mac has this chat open')[0]} still has this chat open on your Mac. Your message goes by itself about a minute after you close it there.` });
        return out?.error ? send(res, 500, { error: out.error }) : send(res, 200, { ok: true });
      }
      return send(res, 400, { error: 'Unknown action' });
    }
    if (action === 'send' && req.method === 'POST') {
      const b = await body(req);
      if (b.clientId && seenClientIds.has(b.clientId)) return send(res, 200, { id: seenClientIds.get(b.clientId), duplicate: true });
      while (starting.has(id)) await starting.get(id);
      if (b.clientId && seenClientIds.has(b.clientId)) return send(res, 200, { id: seenClientIds.get(b.clientId), duplicate: true });
      // The model picked for this chat goes with every message (Codex sets it on each turn).
      if (!b.fork) { rememberModel(id, b.model); rememberEffort(id, { effort: b.effort }); b.model ||= chatModels()[id]; }
      b.effort = cleanEffort(b.effort) || chatEfforts()[id];
      const queue = !b.fork && b.wait !== false;
      const remember = (sid) => { if (b.clientId) { seenClientIds.set(b.clientId, sid); if (seenClientIds.size > 500) seenClientIds.delete(seenClientIds.keys().next().value); } };
      // Earlier messages still waiting for this chat: this one lines up behind them.
      if (queue && waitingMsgs.get(id)?.length) { remember(id); return send(res, 200, queueForProvider(id, b)); }
      let release; starting.set(id, new Promise((r) => { release = r; }));
      try {
        let r;
        try { r = await pv.send(raw, b); } catch (e) {
          // Open in the Codex app or a terminal Codex: it waits here and goes once that lets go of the chat,
          // instead of an error asking to close it there.
          if (queue && isHeld(e)) { remember(id); return send(res, 200, queueForProvider(id, b)); }
          throw e;
        }
        if (b.fork) rememberEffort(r.id, { effort: b.effort });
        if (b.clientId) { seenClientIds.set(b.clientId, r.id); if (seenClientIds.size > 500) seenClientIds.delete(seenClientIds.keys().next().value); }
        indexCache.at = 0; emit('sessions', {});
        return send(res, 200, r);
      } finally { starting.delete(id); release(); }
    }
    if (action === 'interrupt' && req.method === 'POST') { await pv.interrupt(raw); return send(res, 200, { ok: true }); }
    if (action === 'mode' && req.method === 'POST') { const b = await body(req); await pv.setMode(raw, b.permissionMode); return send(res, 200, { ok: true }); }
    if (action === 'model' && req.method === 'POST') {
      // Picked under the message box: the next turn uses it, and so does every one after.
      const b = await body(req);
      const model = String(b.model || '').trim();
      if (!model || model.startsWith('profile:')) return send(res, 400, { error: 'Pick a model' });
      rememberModel(id, model);
      await pv.setModel(raw, model);
      return send(res, 200, { ok: true, model });
    }
    if (action === 'effort' && req.method === 'POST') {
      const effort = cleanEffort((await body(req)).effort);
      if (!effort) return send(res, 400, { error: 'Pick an effort' });
      rememberEffort(id, { effort });
      await pv.setEffort(raw, effort);
      return send(res, 200, { ok: true, effort });
    }
    if (action === 'release' && req.method === 'POST') { await pv.release(raw); return send(res, 200, { ok: true }); }
    if (action === 'rename' && req.method === 'POST') {
      const b = await body(req);
      await pv.rename(raw, String(b.title || '').slice(0, 120));
      indexCache.at = 0; emit('sessions', {});
      return send(res, 200, { ok: true });
    }
    return send(res, 404, { error: 'not found' });
  }

  m = p.match(/^\/api\/sessions\/((?:claude-[\w-]+(?::|%3[Aa]))?[0-9a-f-]{36})(?:\/(\w+))?$/);
  if (m && accountOf(decodeURIComponent(m[1]))) {
    const id = decodeURIComponent(m[1]), action = m[2];
    const list = await sessionIndex();
    const s = list.find(x => x.id === id);
    if (!action && req.method === 'GET') {
      const all = await readTranscript(id);
      const limit = Number(url.searchParams.get('limit')) || 0;
      const offset = limit && all.length > limit ? all.length - limit : 0;
      const items = offset ? all.slice(offset) : all;
      const r = runners.get(id);
      return send(res, 200, { session: { ...(s || { id }), ...picks(id) }, items, total: all.length, offset, runner: r ? { state: r.state, permissionMode: r.permissionMode, model: r.model, effort: r.effort || undefined, partial: r.partial, ...r.bgInfo() } : null, waiting: waitingList(id), ...chatAgents(id) });
    }
    if (action === 'waiting' && req.method === 'POST') {
      // { qid, do: 'cancel' } (or 'dismiss') drops a waiting or failed message. { do: 'now' } stops the Mac's
      // turn and sends them all, failed ones too. { qid, do: 'retry' } tries a failed one again: it waits for
      // the Mac's turn to end if one's still going, else it goes now.
      const b = await body(req);
      if (b.do === 'cancel' || b.do === 'dismiss') {
        dropWaiting(id, b.qid);
        emitWaiting(id);
        return send(res, 200, { ok: true });
      }
      if (b.do === 'now' || b.do === 'retry') {
        if (!takeoverAllowed()) return send(res, 409, { error: 'open_elsewhere', message: 'Taking chats over from the Mac is turned off, so this message can only go once the chat is free there.' });
        if (b.do === 'retry' && !requeueFailed(id, b.qid)) return send(res, 404, { error: 'That message is gone.' });
        if (b.do === 'now') requeueFailed(id);
        const st = liveProcesses().get(id)?.status;
        if (b.do === 'retry' && (st === 'busy' || st === 'waiting')) { emitWaiting(id); watchWaiting(); return send(res, 200, { ok: true, waiting: true }); }
        const failed = await sendWaiting(id, b.do === 'now');
        return failed ? send(res, 500, { error: failed }) : send(res, 200, { ok: true });
      }
      return send(res, 400, { error: 'Unknown action' });
    }
    if (action === 'suggestion' && req.method === 'GET') {
      const r = runners.get(id);
      if (r && r.state !== 'idle') return send(res, 200, { text: null });
      // Claude Code sends its guess about half a second after the reply; if it's later, the phone gets it as an event.
      const text = await suggestions.get(id, await readTranscript(id), { waitMs: r ? 1500 : 0 });
      return send(res, 200, { text });
    }
    if (action === 'send' && req.method === 'POST') {
      const b = await body(req);
      // Drop exact repeats of one message (double taps, retries on a flaky connection).
      if (b.clientId) {
        if (seenClientIds.has(b.clientId)) return send(res, 200, { id: seenClientIds.get(b.clientId), duplicate: true });
      }
      const remember = (sid) => {
        if (!b.clientId) return;
        seenClientIds.set(b.clientId, sid);
        if (seenClientIds.size > 500) seenClientIds.delete(seenClientIds.keys().next().value);
      };
      if (!b.fork) { rememberModel(id, b.model); rememberEffort(id, b); }
      // A second tap while the first is still starting the chat waits for it instead of starting a twin.
      while (starting.has(id)) await starting.get(id);
      yieldToMac();
      let r = runners.get(id);
      if (!r || r.closed) {
        let release; starting.set(id, new Promise(res => { release = res; }));
        try {
        const fresh = await sessionIndex(true);
        const cur = fresh.find(x => x.id === id) || s;
        if (!cur) return send(res, 404, { error: 'Unknown chat' });
        // Working on the Mac: the message waits on the Mac and goes out when that turn ends (or earlier messages
        // are still waiting, so this one lines up behind them; failed ones aren't waiting and don't count). Only
        // while the chat may be taken from the Mac: with takeover off it's a 409, as it always was.
        if (!b.fork && b.wait !== false && takeoverAllowed() && ((cur.live && cur.live.owner !== 'remote' && (cur.live.status === 'running' || cur.live.status === 'needs_you')) || waitingMsgs.get(id)?.length)) {
          const q = { qid: crypto.randomUUID(), text: b.text || '', images: b.images || [], at: Date.now(), model: b.model, permissionMode: b.permissionMode };
          waitingMsgs.set(id, [...(waitingMsgs.get(id) || []), q]);
          remember(id);
          emitWaiting(id);
          watchWaiting();
          return send(res, 200, { id, waiting: true, qid: q.qid });
        }
        const out = await startClaudeRunner(id, cur, b);
        remember(out.id);
        return send(res, 200, out);
        } finally { starting.delete(id); release(); }
      }
      if (b.clientId && seenClientIds.has(b.clientId)) return send(res, 200, { id: seenClientIds.get(b.clientId), duplicate: true });
      // "Suggest my next message" changed since this chat was opened here: it's an option of the Claude Code run,
      // so an idle chat starts a fresh run (resuming it) for this turn.
      if (r.suggesting !== suggestOn() && r.state === 'idle' && !r.pending.size) {
        r.close();
        let release; starting.set(id, new Promise((res) => { release = res; }));
        try {
          const cur = (await sessionIndex(true)).find((x) => x.id === id) || s;
          const out = await startClaudeRunner(id, cur, { ...b, fork: false });
          remember(out.id);
          return send(res, 200, out);
        } finally { starting.delete(id); release(); }
      }
      // The model picked for this chat, from this message or an earlier pick, answers from here on.
      const picked = b.model || chatModels()[id];
      if (picked) await r.setModel(picked);
      await r.setEffort(chatEfforts()[id], chatUltracode()[id]);
      r.send(b.text || '', b.images || []);
      remember(id);
      return send(res, 200, { id });
    }
    if (action === 'interrupt' && req.method === 'POST') { await runners.get(id)?.interrupt(); return send(res, 200, { ok: true }); }
    if (action === 'model' && req.method === 'POST') {
      // Picked under the message box. It's kept for the chat and goes with the next message; a chat sitting
      // ready here switches now, and one mid-reply switches when the next message goes (not part-way through).
      const b = await body(req);
      const model = String(b.model || '').trim();
      if (!model) return send(res, 400, { error: 'Pick a model' });
      rememberModel(id, model);
      const r = runners.get(id);
      if (r && !r.closed && r.state === 'idle') await r.setModel(model);
      return send(res, 200, { ok: true, model });
    }
    if (action === 'effort' && req.method === 'POST') {
      // { effort, ultracode }, either or both. Kept and applied as the model is.
      const b = await body(req);
      if (b.effort != null && !CLAUDE_INFO.efforts.some((e) => e.id === b.effort)) return send(res, 400, { error: 'Pick an effort' });
      rememberEffort(id, b);
      const r = runners.get(id);
      if (r && !r.closed && r.state === 'idle') await r.setEffort(chatEfforts()[id], chatUltracode()[id]);
      return send(res, 200, { ok: true, effort: chatEfforts()[id] || null, ultracode: !!chatUltracode()[id] });
    }
    if (action === 'mode' && req.method === 'POST') {
      const b = await body(req);
      rememberMode(id, String(b.permissionMode || ''));
      await runners.get(id)?.setMode(b.permissionMode);
      indexCache.at = 0; emit('sessions', {});
      return send(res, 200, { ok: true });
    }
    if (action === 'release' && req.method === 'POST') { runners.get(id)?.close(); return send(res, 200, { ok: true }); }
    if (action === 'rename' && req.method === 'POST') {
      const b = await body(req);
      remoteState.sessions[id] = { ...(remoteState.sessions[id] || { cwd: s?.cwd, createdAt: Date.now() }), title: String(b.title || '').slice(0, 120), renamedAt: Date.now() };
      if (desktopRecords().has(id)) { macSync.behind = true; macSync.behindAt = Date.now(); }
      saveState(); indexCache.at = 0; emit('sessions', {});
      return send(res, 200, { ok: true });
    }
  }

  // Everything waiting on an answer right now, so a phone coming back drops boxes answered elsewhere.
  if (p === '/api/approvals' && req.method === 'GET') return send(res, 200, { approvals: [...approvals.values()].map((a) => a.payload) });
  m = p.match(/^\/api\/approvals\/(\d+)$/);
  if (m && req.method === 'POST') {
    const a = approvals.get(m[1]);
    if (!a) return send(res, 404, { error: 'Already answered' });
    const b = await body(req);
    // Answers from a notification name their chat, so one from another Mac's Omni can't land on the wrong prompt.
    if (b.sessionId && b.sessionId !== a.payload.sessionId) return send(res, 404, { error: 'Already answered' });
    await a.answer(b);
    return send(res, 200, { ok: true });
  }

  if (p === '/api/forget' && req.method === 'POST') { res.setHeader('set-cookie', 'cr_token=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax'); return send(res, 200, { ok: true }); }
  if (p === '/api/info' && req.method === 'GET') return send(res, 200, { host: macName(), version: '2.0', edition: EDITION, owner: OWNER, terminal: terminalAllowed(), providers: [...CLAUDE_ACCOUNTS.map((a) => a.id), ...PROVIDER_LIST.map((x) => x.id)] });
  return send(res, 404, { error: 'not found' });
}

const server = http.createServer((req, res) => {
  handle(req, res).catch((e) => {
    try {
      if (e instanceof HttpError) send(res, e.status, e.body);
      else { console.error('request failed', req.url, e); send(res, 500, { error: String(e?.message || e) }); }
    } catch {}
  });
});
server.requestTimeout = 0;
server.headersTimeout = 30000;

// WebSockets: a terminal, or a call to Forge's voice line. Both take the same key as every other route.
// It runs before any key check, outside the HTTP handler's catch, and nothing catches what it throws: so
// nothing in it may throw. A request whose address can't be read (`GET http://a:99999/x`) gets a 400.
function upgrade(req, socket, head) {
  socket.on('error', () => {});
  try {
    const url = requestURL(req);
    if (!url) return refuseUpgrade(socket, 400, 'bad request');
    // Every refusal is logged, so a call that never got through can be looked up here.
    const from = req.socket.remoteAddress || 'a phone';
    if (url.pathname.startsWith('/api/terminals/')) {
      if (!authed(req, url)) { console.log(`terminal: refused a connection from ${from}: its key wasn't accepted`); return refuseUpgrade(socket, 401, 'bad token'); }
      return terminals.upgrade(req, socket, head, url);
    }
    if (url.pathname !== '/api/voice/forge') { console.log(`voice: no WebSocket at ${url.pathname} for ${from}`); return refuseUpgrade(socket, 404, 'not found'); }
    if (!authed(req, url)) { console.log(`voice: refused a call from ${from}: its key wasn't accepted`); return refuseUpgrade(socket, 401, 'bad token'); }
    forgeVoice.relay(req, socket, head).catch(() => refuseUpgrade(socket, 502, "Couldn't reach Forge's voice line on this Mac."));
  } catch (e) {
    console.error('upgrade failed', e);
    refuseUpgrade(socket, 400, 'bad request');
  }
}

function tailscaleIP() {
  // Tailscale hands out 100.64.0.0/10 addresses on a utun interface.
  for (const [name, addrs] of Object.entries(os.networkInterfaces())) {
    for (const a of addrs || []) {
      if (a.family !== 'IPv4') continue;
      const [x, y] = a.address.split('.').map(Number);
      if (x === 100 && y >= 64 && y <= 127 && name.startsWith('utun')) return a.address;
    }
  }
  for (const bin of ['/usr/local/bin/tailscale', '/opt/homebrew/bin/tailscale', '/Applications/Tailscale.app/Contents/MacOS/Tailscale']) {
    try {
      const out = execFileSync(bin, ['ip', '-4'], { timeout: 5000, stdio: ['ignore', 'pipe', 'ignore'] }).toString().trim();
      if (/^100\.\d+\.\d+\.\d+$/.test(out.split('\n')[0])) return out.split('\n')[0];
    } catch {}
  }
  return null;
}
function tailscaleDNS() {
  for (const bin of ['/usr/local/bin/tailscale', '/opt/homebrew/bin/tailscale', '/Applications/Tailscale.app/Contents/MacOS/Tailscale']) {
    try {
      const j = JSON.parse(execFileSync(bin, ['status', '--json'], { timeout: 5000, stdio: ['ignore', 'pipe', 'ignore'] }).toString());
      const n = j?.Self?.DNSName; if (n) return n.replace(/\.$/, '');
    } catch {}
  }
  return tsDNSFallback;
}

// The Tailscale CLI inside the App Store app won't run from a background service ("GUI failed to start"),
// so the name is also learned from Tailscale's own DNS (MagicDNS answers reverse lookups for tailnet IPs).
let tsDNSFallback = null;
async function learnTailscaleDNS() {
  const ip = tailscaleIP(); if (!ip) return;
  try {
    const r = new dnsPromises.Resolver({ timeout: 2000, tries: 1 });
    r.setServers(['100.100.100.100']);
    const [n] = await r.reverse(ip);
    if (n) tsDNSFallback = n.replace(/\.$/, '');
  } catch {}
}
learnTailscaleDNS();
setInterval(learnTailscaleDNS, 10 * 60_000).unref();

// Listen on localhost + the Tailscale address only (never the open LAN).
const BIND = process.env.CR_BIND || '';
const hosts = BIND ? BIND.split(',') : ['127.0.0.1'];
const ts = BIND ? null : tailscaleIP();
if (ts) hosts.push(ts);
for (const h of hosts) {
  const srv = h === hosts[0] ? server : http.createServer(server.listeners('request')[0]);
  srv.requestTimeout = 0;
  srv.on('upgrade', upgrade);
  // A restart can begin before the old server has let go of the port. Keep
  // retrying for a minute, then quit so the host restarts us — never sit
  // running without a port (the phone would just say it can't connect).
  let tries = 0;
  srv.on('error', (e) => {
    console.error(`listen ${h}:${config.port} failed:`, e.message);
    if (e.code === 'EADDRINUSE' && ++tries <= 30) return setTimeout(() => srv.listen(config.port, h), 2000);
    if (e.code === 'EADDRINUSE') process.exit(1);
  });
  srv.listen(config.port, h, () => console.log(`Claude Remote listening on http://${h}:${config.port}`));
}
if (!BIND && !ts) {
  // Tailscale not up yet (e.g. at login). Keep trying, then attach.
  const t = setInterval(() => {
    const ip = tailscaleIP();
    if (!ip) return;
    clearInterval(t);
    const srv = http.createServer(server.listeners('request')[0]);
    srv.requestTimeout = 0;
    srv.on('upgrade', upgrade);
    srv.listen(config.port, ip, () => console.log(`Claude Remote listening on http://${ip}:${config.port}`));
  }, 15000);
}
function pairLinks() {
  const out = [];
  if (config.httpsUrl) out.push({ label: 'Secure (HTTPS) — best', url: `${config.httpsUrl.replace(/\/$/, '')}/#token=${config.token}` });
  const ip = tailscaleIP();
  if (ip) out.push({ label: 'Tailscale', url: `http://${ip}:${config.port}/#token=${config.token}` });
  if (!out.length) out.push({ label: 'This Mac only', url: `http://127.0.0.1:${config.port}/#token=${config.token}` });
  return out;
}
console.log(`Pair a device: open http://127.0.0.1:${config.port}/pair on this Mac`);
fs.writeFileSync(path.join(DATA_DIR, 'pair-link.txt'), pairLinks().map(l => l.url).join('\n') + '\n', { mode: 0o600 });

let shuttingDown = false;
async function shutdown() {
  // Let running turns finish first (up to 10 min), so a restart never cuts Claude off mid-reply.
  if (shuttingDown) return; shuttingDown = true;
  try { loginProc?.kill(); } catch {}
  // Terminals' shells don't outlive the server (nothing could reach them after it).
  terminals.closeAll('restart');
  const end = Date.now() + 10 * 60 * 1000;
  const busy = () => [...runners.values()].some(r => r.state === 'running' || r.state === 'starting' || r.state === 'background' || r.pending.size) || PROVIDERS.codex?.busyCount() > 0;
  while (Date.now() < end && busy()) await new Promise(r => setTimeout(r, 1000));
  for (const r of runners.values()) r.close();
  PROVIDERS.codex?.closeAll();
  setTimeout(() => process.exit(0), 300);
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);

// Notify the phone when a chat finishes or needs you; look for a downloaded push key now and then.
new ChatWatcher({ push, list: async () => (await sessionIndex()).filter(s => !hiddenChats()[s.id]), hasApproval: (id) => pendingApprovals(id) > 0 }).start();
setInterval(() => { push.findKey().catch(() => {}); }, 60_000);
push.findKey().catch(() => {});
