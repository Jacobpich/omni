// Plan usage for Claude and ChatGPT (Codex), read with this Mac's own logins. Claude's comes from Claude Code
// itself; Codex's from ~/.codex/auth.json → chatgpt.com/backend-api/wham/usage. Read-only; nothing leaves the Mac.
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const run = (cmd, args) => new Promise((r) => execFile(cmd, args, { timeout: 6000 }, (e, out) => r(e ? null : out)));
const iso = (s) => { const d = s ? new Date(s) : null; return d && !isNaN(d) ? d.toISOString() : null; };
const pct = (v) => (typeof v === 'number' && isFinite(v) ? Math.max(0, Math.min(100, v)) : null);

// Claude: asked of Claude Code itself (the SDK's /usage request), so Omni never touches the Claude login.
// Starts Claude Code without a prompt, reads the plan windows, and closes it — no tokens are spent.
async function claude(bin, acct) {
  const { query } = await import('@anthropic-ai/claude-agent-sdk');
  let release;
  const idle = { [Symbol.asyncIterator]() { return { next: () => new Promise((r) => { release = r; }) }; } };
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), 20000);
  const env = { ...process.env };
  for (const k of Object.keys(env)) if (k === 'CLAUDECODE' || k.startsWith('CLAUDE_CODE_')) delete env[k];
  // Each Claude account has its own folder and sign-in (see claudeAccounts in server.mjs).
  if (acct?.custom) env.CLAUDE_CONFIG_DIR = acct.dir; else if (acct) delete env.CLAUDE_CONFIG_DIR;
  const q = query({ prompt: idle, options: { cwd: os.tmpdir(), persistSession: false, abortController: ac, env, ...(bin ? { pathToClaudeCodeExecutable: bin } : {}) } });
  try {
    const u = await q.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET({ skipBehaviors: true });
    const rl = u?.rate_limits_available ? u.rate_limits : null;
    if (!rl) return null;
    const w = (x) => (x ? { used: pct(x.utilization_precise ?? x.utilization), resetsAt: iso(x.resets_at) } : null);
    return { week: w(rl.seven_day), session: w(rl.five_hour), plan: u.subscription_type || null };
  } finally {
    clearTimeout(timer);
    try { q.close(); } catch {}
    release?.({ done: true, value: undefined });
  }
}

async function codex() {
  const home = process.env.CODEX_HOME || path.join(os.homedir(), '.codex');
  let t = null;
  try { t = JSON.parse(fs.readFileSync(path.join(home, 'auth.json'), 'utf8')).tokens; } catch {}
  if (!t?.access_token) return null;
  const headers = { Authorization: `Bearer ${t.access_token}`, Accept: 'application/json' };
  if (t.account_id) headers['ChatGPT-Account-Id'] = t.account_id;
  const r = await fetch('https://chatgpt.com/backend-api/wham/usage', { headers, redirect: 'error', signal: AbortSignal.timeout(15000) });
  if (!r.ok) throw new Error(`codex ${r.status}`);
  const j = await r.json();
  const wins = [j?.rate_limit?.primary_window, j?.rate_limit?.secondary_window].filter(Boolean);
  const pick = (secs) => {
    const x = wins.find((x) => x.limit_window_seconds === secs);
    return x ? { used: pct(x.used_percent), resetsAt: x.reset_at ? new Date(x.reset_at * 1000).toISOString() : null } : null;
  };
  return { week: pick(604800), session: pick(18000), plan: j?.plan_type || null };
}

export class Usage {
  /// claudeAccounts: [{ id, custom, dir }] with separate Claude accounts on; each one's numbers are under its id
  /// ("claude", "claude-work"…). Without it, there's one Claude, run with the server's own environment.
  constructor({ claudeBin, claudeAccounts, read } = {}) {
    this.read = read || { codex, claude };   // tests read from somewhere else
    this.claudeBin = claudeBin; this.accounts = claudeAccounts?.length ? claudeAccounts : [{ id: 'claude' }];
    this.last = {}; this.tried = 0; this.failed = false; this.used = false; this.busy = null;
  }

  /// A chat just finished a turn: the numbers have moved, so the next look reads them again.
  touch() { this.used = true; }

  /// What's known now. Each app's numbers say when they were read (`at`); a limit that has started over since then
  /// is left out instead of showing the old window's number.
  current(now = Date.now()) {
    const open = (w) => (w && !(w.resetsAt && Date.parse(w.resetsAt) <= now) ? w : null);
    return Object.fromEntries(Object.entries(this.last).map(([id, u]) => [id, { ...u, week: open(u.week), session: open(u.session) }]));
  }

  /// Read again when they're 2 minutes old, or 20 seconds after a chat used some or a read failed. A failed read
  /// keeps the last good numbers, with the time they're from.
  async get(fresh = false) {
    const age = Date.now() - this.tried;
    if (!fresh && age < (this.used || this.failed ? 20e3 : 120e3)) return this.current();
    if (!this.busy) {
      this.busy = (async () => {
        this.used = false;
        const bin = this.claudeBin?.();
        const [x, ...cs] = await Promise.allSettled([this.read.codex(), ...this.accounts.map((a) => this.read.claude(bin, a.dir ? a : null))]);
        const at = Date.now();
        const next = { ...this.last };
        cs.forEach((c, i) => {
          const id = this.accounts[i].id;
          if (c.status === 'fulfilled') { if (c.value) next[id] = { ...c.value, at }; else delete next[id]; }
        });
        if (x.status === 'fulfilled') { if (x.value) next.codex = { ...x.value, at }; else delete next.codex; }
        this.last = next; this.tried = at;
        this.failed = [x, ...cs].some((r) => r.status === 'rejected');
        if (this.failed) console.log(`usage: couldn't read ${[x, ...cs].map((r, i) => (r.status === 'rejected' ? `${i ? this.accounts[i - 1].id : 'codex'} (${String(r.reason?.message || r.reason).slice(0, 80)})` : null)).filter(Boolean).join(', ')}`);
        return this.current();
      })().finally(() => { this.busy = null; });
    }
    return this.busy;
  }
}
