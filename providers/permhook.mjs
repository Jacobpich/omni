// Answer from your phone: Claude Code hooks that hand prompts from the Claude app and Terminal chats to Omni.
// "PermissionRequest" (permissions, questions, plans) and "Elicitation" (an MCP server's form): Omni holds a
// prompt for the phone only while nobody's at this Mac, and hands it back to Claude's own dialog (the hook
// answers 204) as soon as someone is. With "Send Mac prompts to the phone even while I'm at the Mac" on,
// permissions, questions and plans are held either way and whichever answer comes first wins: Claude shows its
// own dialog while the hook waits, takes the hook's answer if it comes first, and goes on without it if you answer
// on the Mac (it doesn't stop the hook then; Omni sees the chat's status move on and lets go). If Omni isn't
// running, or has nowhere to show a prompt, the hooks do nothing.
//
// Files: ~/.claude/omni-hook/permission.sh (the hook) and ~/.claude/omni-hook/<rank>-<port>.secret (one per
// Omni server, so the hook can prove it's local). The hook entry lives in each Claude account's settings.json
// (~/.claude/settings.json, or with separate Claude accounts on, <CLAUDE_CONFIG_DIR>/settings.json for each one).
// ~/.claude/omni-hook/settings-files.json lists every settings.json the entry was ever written to, so turning
// the hook off takes it out of all of them, even an account that's no longer in Omni's list.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import { findClaudeFolders } from './claude-folders.mjs';

// Permissions, questions and plans; an MCP server's forms.
const HOOK_EVENTS = ['PermissionRequest', 'Elicitation'];
const isOmniHook = (m) => (m?.hooks || []).some((h) => String(h?.command || '').includes('omni-hook/permission.sh'));

// Tries each Omni server in turn (Omni Connect first). 200 = an answer from the phone, 204 = let the Mac ask,
// anything else (not running, no phone set up) = try the next one. Prints nothing unless there's an answer.
const scriptText = (DIR) => `#!/bin/zsh
# Omni: Claude Code's prompts also go to Omni on your phone.
# Made by Omni. Turn it off in Omni › Settings › Notifications.
in=$(cat)
for f in ${DIR}/*.secret(N); do
  port=\${\${f:t:r}#*-}
  out=$(/usr/bin/curl -s -m 590 -w '\\n%{http_code}' -H "x-omni-hook: $(<$f)" -H 'content-type: application/json' --data-binary "$in" "http://127.0.0.1:$port/api/hook/permission") || continue
  code=\${out##*$'\\n'}; out=\${out%$'\\n'*}
  [[ $code == 200 ]] && { print -r -- "$out"; exit 0 }
  [[ $code == 204 ]] && exit 0
done
exit 0
`;

export class PermissionHook {
  /// `settingsFiles`: the settings.json of each Claude account this server runs (default ~/.claude/settings.json).
  /// `home`: the home folder (tests use a throwaway one).
  constructor({ port, rank, settingsFiles, home = os.homedir() }) {
    this.home = home;
    this.dir = path.join(home, '.claude', 'omni-hook');
    this.script = path.join(this.dir, 'permission.sh');
    this.defaultSettings = path.join(home, '.claude', 'settings.json');
    this.record = path.join(this.dir, 'settings-files.json');
    this.settingsFiles = settingsFiles?.length ? settingsFiles : [this.defaultSettings];
    this.secretFile = path.join(this.dir, `${rank}-${port}.secret`);
    this.secret = null;
    this.found = { at: 0, files: [] };
  }

  /// Each server keeps its own secret file current, whether or not the hook is switched on.
  start() {
    try {
      fs.mkdirSync(this.dir, { recursive: true, mode: 0o700 });
      this.secret = crypto.randomBytes(24).toString('hex');
      fs.writeFileSync(this.secretFile, this.secret, { mode: 0o600 });
      if (this.installed()) this.writeScript();   // keep the script up to date after an Omni update
    } catch (e) { console.log('permission hook: ' + e.message); }
  }

  checks(header) {
    if (!this.secret) return false;
    const a = Buffer.from(String(header || '')), b = Buffer.from(this.secret);
    return a.length === b.length && crypto.timingSafeEqual(a, b);
  }

  writeScript() {
    fs.mkdirSync(this.dir, { recursive: true, mode: 0o700 });
    fs.writeFileSync(this.script, scriptText(this.dir), { mode: 0o755 });
  }

  readSettings(file) {
    try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch (e) { if (e.code === 'ENOENT') return {}; throw e; }
  }

  /// The settings.json files Omni has put the hook in (settings-files.json).
  written() {
    try { const l = JSON.parse(fs.readFileSync(this.record, 'utf8')); return Array.isArray(l) ? l.filter((f) => typeof f === 'string') : []; } catch { return []; }
  }

  remember(files) {
    try {
      fs.mkdirSync(this.dir, { recursive: true, mode: 0o700 });
      fs.writeFileSync(this.record + '.tmp', JSON.stringify([...new Set(files)], null, 2) + '\n', { mode: 0o600 });
      fs.renameSync(this.record + '.tmp', this.record);
    } catch (e) { console.log('permission hook: ' + e.message); }
  }

  /// Every settings.json the hook may be in: this server's accounts, ~/.claude, every file Omni ever wrote it
  /// into, and the other Claude Code folders on this Mac (an account from an older Omni, before the list was kept).
  knownFiles() {
    if (Date.now() - this.found.at > 60_000) {
      this.found = { at: Date.now(), files: findClaudeFolders(this.home).map((f) => path.join(f.dir, 'settings.json')) };
    }
    const all = [...this.settingsFiles, this.defaultSettings, ...this.written(), ...this.found.files].map((f) => path.resolve(f));
    return [...new Set(all)];
  }

  has(file) {
    try { return HOOK_EVENTS.some((e) => (this.readSettings(file).hooks?.[e] || []).some(isOmniHook)); } catch { return false; }
  }

  /// On in any Claude account, listed or not (so it can always be turned off from Omni).
  installed() {
    return this.knownFiles().some((file) => this.has(file));
  }

  /// Turns the hook on in every Claude account this server runs, or off everywhere it is. Reads the accounts'
  /// files first, so one unreadable file changes none.
  setEnabled(on) {
    const all = this.settingsFiles.map((file) => [file, this.readSettings(file)]);   // throws on a file we can't read
    if (on) {
      this.writeScript();
      for (const [file, s] of all) this.apply(file, s, true);
      this.remember([...this.written(), ...this.settingsFiles.map((f) => path.resolve(f))]);
    } else {
      const mine = new Set(this.settingsFiles.map((f) => path.resolve(f)));
      for (const file of this.knownFiles()) {
        let s;
        try { s = mine.has(file) ? all.find(([f]) => path.resolve(f) === file)[1] : this.readSettings(file); } catch { continue; }   // another folder's unreadable file: left as it is
        // Only files that have the entry are written; nothing is made or touched otherwise.
        if (HOOK_EVENTS.some((e) => (s.hooks?.[e] || []).some(isOmniHook))) this.apply(file, s, false);
      }
      this.remember(this.written().filter((f) => this.has(f)));
    }
    return this.installed();
  }

  apply(file, s, on) {
    s.hooks = s.hooks || {};
    for (const event of HOOK_EVENTS) {
      const keep = (s.hooks[event] || []).filter((m) => !isOmniHook(m));
      if (on) keep.push({ matcher: '*', hooks: [{ type: 'command', command: this.script, timeout: 600 }] });
      if (keep.length) s.hooks[event] = keep; else delete s.hooks[event];
    }
    if (!Object.keys(s.hooks).length) delete s.hooks;
    if (fs.existsSync(file) && !fs.existsSync(file + '.before-omni')) fs.copyFileSync(file, file + '.before-omni');
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file + '.tmp', JSON.stringify(s, null, 2) + '\n');
    fs.renameSync(file + '.tmp', file);
  }
}
