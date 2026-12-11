// Answer from your phone: Claude Code hooks that hand prompts from the Claude app and Terminal chats to Omni.
// "PermissionRequest" (permissions, questions, plans) runs beside Claude's own dialog: the prompt shows in
// Omni at once, is pushed to the phone once nobody's at this Mac, and whichever answer comes first wins
// (Claude stops the hook when you answer on the Mac). "Elicitation" (an MCP server's form) runs before
// Claude shows the form, so Omni holds it only while nobody's at the Mac. If Omni isn't running, or has
// nowhere to show a prompt, the hooks do nothing.
//
// Files: ~/.claude/omni-hook/permission.sh (the hook) and ~/.claude/omni-hook/<rank>-<port>.secret (one per
// Omni server, so the hook can prove it's local). The hook entry lives in each Claude account's settings.json
// (~/.claude/settings.json, or with separate Claude accounts on, <CLAUDE_CONFIG_DIR>/settings.json for each one).
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';

const DIR = path.join(os.homedir(), '.claude', 'omni-hook');
const SCRIPT = path.join(DIR, 'permission.sh');
const SETTINGS = path.join(os.homedir(), '.claude', 'settings.json');
// Permissions, questions and plans; an MCP server's forms.
const HOOK_EVENTS = ['PermissionRequest', 'Elicitation'];

// Tries each Omni server in turn (Omni Connect first). 200 = an answer from the phone, 204 = let the Mac ask,
// anything else (not running, no phone set up) = try the next one. Prints nothing unless there's an answer.
const SCRIPT_TEXT = `#!/bin/zsh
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
  constructor({ port, rank, settingsFiles }) {
    this.settingsFiles = settingsFiles?.length ? settingsFiles : [SETTINGS];
    this.secretFile = path.join(DIR, `${rank}-${port}.secret`);
    this.secret = null;
  }

  /// Each server keeps its own secret file current, whether or not the hook is switched on.
  start() {
    try {
      fs.mkdirSync(DIR, { recursive: true, mode: 0o700 });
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
    fs.mkdirSync(DIR, { recursive: true, mode: 0o700 });
    fs.writeFileSync(SCRIPT, SCRIPT_TEXT, { mode: 0o755 });
  }

  readSettings(file) {
    try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch (e) { if (e.code === 'ENOENT') return {}; throw e; }
  }

  installed() {
    return this.settingsFiles.some((file) => {
      try {
        const s = this.readSettings(file);
        return (s.hooks?.PermissionRequest || []).some((m) => (m.hooks || []).some((h) => String(h.command || '').includes('omni-hook/permission.sh')));
      } catch { return false; }
    });
  }

  /// Turns the hook on or off in every Claude account. Reads them all first, so one unreadable file changes none.
  setEnabled(on) {
    const all = this.settingsFiles.map((file) => [file, this.readSettings(file)]);   // throws on a file we can't read
    if (on) this.writeScript();
    for (const [file, s] of all) this.apply(file, s, on);
    return this.installed();
  }

  apply(SETTINGS, s, on) {
    s.hooks = s.hooks || {};
    for (const event of HOOK_EVENTS) {
      const keep = (s.hooks[event] || []).filter((m) => !(m.hooks || []).some((h) => String(h.command || '').includes('omni-hook/permission.sh')));
      if (on) keep.push({ matcher: '*', hooks: [{ type: 'command', command: SCRIPT, timeout: 600 }] });
      if (keep.length) s.hooks[event] = keep; else delete s.hooks[event];
    }
    if (!Object.keys(s.hooks).length) delete s.hooks;
    if (fs.existsSync(SETTINGS) && !fs.existsSync(SETTINGS + '.before-omni')) fs.copyFileSync(SETTINGS, SETTINGS + '.before-omni');
    fs.mkdirSync(path.dirname(SETTINGS), { recursive: true });
    fs.writeFileSync(SETTINGS + '.tmp', JSON.stringify(s, null, 2) + '\n');
    fs.renameSync(SETTINGS + '.tmp', SETTINGS);
  }
}
