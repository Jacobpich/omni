// Finds the Claude Code folders on this Mac, for the "Claude accounts" setting in Omni Connect: ~/.claude,
// and folders inside dot-folders in the home folder whose names say "claude" (where a profile switcher keeps
// one folder per account). It only looks in those dot-folders, never in Desktop, Documents or other folders
// macOS guards, so it never asks for permission.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';

// Folders that never hold another account's Claude Code folder.
const SKIP = new Set(['projects', 'sessions', 'node_modules', '.git', 'shell-snapshots', 'todos', 'file-history', 'plugins',
  'statsig', 'ide', 'debug', 'logs', 'cache', 'Cache', 'Caches', 'backups', 'claude-code-sessions']);
const MAX_DEPTH = 4;

const isDir = (p) => { try { return fs.statSync(p).isDirectory(); } catch { return false; } };

/** A Claude Code folder has projects/ plus settings.json, .claude.json or sessions/. */
function looksLikeClaude(d) {
  return isDir(path.join(d, 'projects')) &&
    (fs.existsSync(path.join(d, 'settings.json')) || fs.existsSync(path.join(d, '.claude.json')) || isDir(path.join(d, 'sessions')));
}

/** The account's Claude desktop app folder: a folder next to it that holds claude-code-sessions/. */
function appDirFor(dir, home) {
  const parent = path.dirname(dir);
  if (parent === home) return null;   // the home folder's own folders aren't one account's
  let kids = [];
  try { kids = fs.readdirSync(parent, { withFileTypes: true }); } catch { return null; }
  const hit = kids.filter((k) => k.isDirectory() && path.join(parent, k.name) !== dir).map((k) => path.join(parent, k.name)).sort()
    .find((d) => isDir(path.join(d, 'claude-code-sessions')));
  return hit || null;
}

/** A name to start from: the folder's own ("~/.claude-work" → Work), or its parent's when its own says nothing ("…/Personal/cli-data" → Personal). */
function suggestName(dir, home) {
  if (dir === path.join(home, '.claude')) return { name: 'Claude', short: null };
  for (let d = dir, n = 0; n < 3 && d !== home && path.dirname(d) !== d; n++, d = path.dirname(d)) {
    const word = path.basename(d).replace(/claude/gi, ' ').split(/[-_.\s]+/)
      .filter((w) => w && !/^(cli|code|config|data|desktop|home|profiles?|settings)$/i.test(w)).join(' ');
    if (word) { const short = word[0].toUpperCase() + word.slice(1); return { name: `Claude ${short}`, short }; }
  }
  return { name: 'Claude', short: null };
}

/** [{ dir, appDir, name, short }], ~/.claude first. */
export function findClaudeFolders(home = os.homedir()) {
  const out = [];
  const add = (dir) => { if (!out.some((f) => f.dir === dir)) out.push({ dir, appDir: appDirFor(dir, home), ...suggestName(dir, home) }); };
  const main = path.join(home, '.claude');
  if (isDir(main)) add(main);
  let budget = 3000;   // folders looked at, at most
  const walk = (d, depth) => {
    if (--budget < 0) return;
    if (looksLikeClaude(d)) return add(d);
    if (depth >= MAX_DEPTH) return;
    let kids = [];
    try { kids = fs.readdirSync(d, { withFileTypes: true }); } catch { return; }
    for (const k of kids.sort((a, b) => a.name.localeCompare(b.name))) {
      if (k.isDirectory() && !SKIP.has(k.name)) walk(path.join(d, k.name), depth + 1);
    }
  };
  let top = [];
  try { top = fs.readdirSync(home, { withFileTypes: true }); } catch {}
  // Real folders only: a link could lead into a folder macOS guards.
  for (const t of top.sort((a, b) => a.name.localeCompare(b.name))) {
    if (t.isDirectory() && t.name.startsWith('.') && /claude/i.test(t.name) && t.name !== '.claude') walk(path.join(home, t.name), 0);
  }
  return out;
}
