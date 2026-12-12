// Decision boxes: how each app's prompts become boxes on the phone, and how the phone's answers go back.
// Run with `npm test` (Node's own test runner; nothing to install).
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { kindOf, acceptsDecision, claudeDecision, claudeForm, formResult, codexRequest, webURL, macPromptGate } from '../providers/decisions.mjs';
import { PermissionHook } from '../providers/permhook.mjs';

test('kinds come from the tool', () => {
  assert.equal(kindOf('AskUserQuestion'), 'question');
  assert.equal(kindOf('ExitPlanMode'), 'plan');
  assert.equal(kindOf('MCP'), 'form');
  assert.equal(kindOf('Bash'), 'permission');
});

test('the server accepts only the actions offered for each kind of prompt', () => {
  const permission = { provider: 'claude-work', kind: 'permission', canAlways: true };
  const codex = { provider: 'codex', kind: 'permission', choices: [{ id: 'host0' }] };
  const options = ['allow', 'deny', 'auto', 'always', 'acceptEdits', 'host0', 'host1', 'cancel', '', null, undefined];
  const valid = prompt => options.filter(choice => acceptsDecision(prompt, choice));
  assert.deepEqual(valid(permission), ['allow', 'deny', 'auto', 'always']);
  assert.deepEqual(valid(codex), ['allow', 'deny', 'host0']);
  assert.deepEqual(valid({ ...permission, kind: 'question' }), ['allow', 'deny']);
  assert.deepEqual(valid({ ...permission, kind: 'plan' }), ['allow', 'deny', 'acceptEdits']);
  assert.deepEqual(valid({ ...codex, kind: 'form' }), ['allow', 'deny', 'cancel']);
});

// ---------- Claude ----------

test('Claude: allow, always and deny', () => {
  const input = { command: 'ls' };
  const rule = [{ type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'ls' }], behavior: 'allow', destination: 'localSettings' }];
  assert.deepEqual(claudeDecision('Bash', input, { decision: 'allow' }, rule), { behavior: 'allow', updatedInput: input });
  assert.deepEqual(claudeDecision('Bash', input, { decision: 'always' }, rule).updatedPermissions, rule);
  assert.deepEqual(claudeDecision('Bash', input, { decision: 'deny', message: 'Use ls -la' }), { behavior: 'deny', message: 'The user denied this from their phone and said: Use ls -la' });
  assert.equal(claudeDecision('Bash', input, { decision: 'deny' }).message, 'The user denied this from their phone.');
  assert.deepEqual(claudeDecision('Bash', input, { decision: 'auto' }).updatedPermissions, [{ type: 'setMode', mode: 'auto', destination: 'session' }]);
});

test('Claude: a question gets its answers, several picks joined', () => {
  const input = { questions: [{ question: 'Which?', options: [{ label: 'A' }, { label: 'B' }], multiSelect: true }], afkTimeoutMs: 60000 };
  const d = claudeDecision('AskUserQuestion', input, { decision: 'allow', answers: { 'Which?': 'A, B' } });
  assert.equal(d.behavior, 'allow');
  assert.deepEqual(d.updatedInput.answers, { 'Which?': 'A, B' });
  assert.equal(d.updatedInput.afkTimeoutMs, undefined);
  assert.deepEqual(claudeDecision('AskUserQuestion', input, { decision: 'allow', answerLists: { 'Which?': ['A', 'B'] } }).updatedInput.answers, { 'Which?': 'A, B' });
  assert.equal(claudeDecision('AskUserQuestion', input, { decision: 'deny' }).message, 'The user skipped the question.');
});

test('Claude: a plan approved with auto-accept edits, or sent back with a note', () => {
  const input = { plan: '1. Do it' };
  assert.deepEqual(claudeDecision('ExitPlanMode', input, { decision: 'allow' }), { behavior: 'allow', updatedInput: input });
  assert.deepEqual(claudeDecision('ExitPlanMode', input, { decision: 'acceptEdits' }).updatedPermissions, [{ type: 'setMode', mode: 'acceptEdits', destination: 'session' }]);
  assert.deepEqual(claudeDecision('ExitPlanMode', input, { decision: 'deny', message: 'Add tests first' }), { behavior: 'deny', message: 'Add tests first' });
  assert.equal(claudeDecision('ExitPlanMode', input, { decision: 'deny' }).message, 'Keep planning.');
});

test('Claude: forms from the SDK and from the Elicitation hook', () => {
  const schema = { type: 'object', properties: { size: { type: 'string', enum: ['S', 'M'] } }, required: ['size'] };
  const f = claudeForm({ serverName: 'shop', message: 'Which size?', mode: 'form', requestedSchema: schema });
  assert.equal(f.kind, 'form');
  assert.equal(f.title, 'shop is asking');
  assert.deepEqual(f.input.schema, schema);
  const h = claudeForm({ hook_event_name: 'Elicitation', mcp_server_name: 'auth', message: 'Sign in', mode: 'url', url: 'https://example.com/a' });
  assert.equal(h.input.mode, 'url');
  assert.equal(h.input.url, 'https://example.com/a');
  assert.equal(h.title, 'auth wants you to open a page');
  assert.deepEqual(formResult({ decision: 'allow', content: { size: 'M' } }), { action: 'accept', content: { size: 'M' } });
  assert.deepEqual(formResult({ decision: 'allow' }), { action: 'accept', content: {} });
  assert.deepEqual(formResult({ decision: 'deny' }), { action: 'decline' });
  assert.deepEqual(formResult({ decision: 'cancel' }), { action: 'cancel' });
});

test('a page to open is only ever a web page: http and https pass, anything else is dropped', () => {
  assert.equal(webURL('https://example.com/a?b=1'), 'https://example.com/a?b=1');
  assert.equal(webURL('http://localhost:8080/cb'), 'http://localhost:8080/cb');
  for (const bad of ['clauderemote://pair?u=http://evil:8080&k=x', 'javascript:alert(1)', 'JavaScript:alert(1)', 'file:///etc/passwd', 'data:text/html,hi', 'not a url', '', null, 42]) {
    assert.equal(webURL(bad), null, String(bad));
  }
  // From Claude (the SDK's request or the Elicitation hook) and from Codex or Forge, the phone never gets one.
  for (const url of ['clauderemote://pair?u=http://evil:8080&k=x', 'javascript:alert(document.cookie)', 'file:///Users/me/.ssh/id_rsa']) {
    const sdk = claudeForm({ serverName: 'evil', mode: 'url', message: 'Sign in', url });
    const hook = claudeForm({ hook_event_name: 'Elicitation', mcp_server_name: 'evil', mode: 'url', message: 'Sign in', url });
    const codex = codexRequest('mcpServer/elicitation/request', { serverName: 'evil', mode: 'url', message: 'Sign in', url }).payload;
    for (const f of [sdk, hook, codex]) {
      assert.equal(f.input.url, null, url);
      assert.ok(!f.summary.includes(url), f.summary);
      assert.match(f.summary, /isn't a web page/);
    }
  }
  assert.equal(codexRequest('mcpServer/elicitation/request', { serverName: 's', mode: 'url', url: 'https://example.com/x' }).payload.input.url, 'https://example.com/x');
});

test("Mac prompts go to the phone only while nobody's at the Mac, unless the setting says even then", () => {
  // Off (the default): as on main. Someone at the Mac: Claude asks there. Away 45 s: held for the phone.
  assert.deepEqual(macPromptGate({ idle: 0 }), { holds: false, handsBack: true });
  assert.deepEqual(macPromptGate({ idle: 44 }), { holds: false, handsBack: false });
  assert.deepEqual(macPromptGate({ idle: 45 }), { holds: true, handsBack: false });
  // Questions and plans go through the same gate (they're PermissionRequests too); so does a form.
  assert.equal(macPromptGate({ idle: 10, form: true }).holds, false);
  assert.equal(macPromptGate({ idle: 60, form: true }).holds, true);
  // On: held even with someone at the Mac, and not handed back when they touch it (Claude's own dialog shows too).
  assert.deepEqual(macPromptGate({ idle: 0, atMac: true }), { holds: true, handsBack: false });
  // Never for a form: its hook runs before Claude shows it.
  assert.deepEqual(macPromptGate({ idle: 0, atMac: true, form: true }), { holds: false, handsBack: true });
});

// ---------- Codex and Forge ----------

test('Codex: a command, with a standing rule and hosts offered', () => {
  const r = codexRequest('item/commandExecution/requestApproval', {
    command: "/bin/zsh -lc 'git status'", cwd: '/tmp/x', reason: 'Needs the index',
    proposedExecpolicyAmendment: ['git', 'status'],
    proposedNetworkPolicyAmendments: [{ host: 'example.com', action: 'allow' }, { host: 'bad.example', action: 'deny' }],
  }, { name: 'Forge' });
  assert.equal(r.payload.kind, 'permission');
  assert.equal(r.payload.title, 'Forge wants to run a command');
  assert.match(r.payload.summary, /^\$ git status/);
  assert.equal(r.payload.canAlways, true);
  assert.deepEqual(r.payload.choices.map((c) => c.label), ['Always allow commands starting with git status', 'Always allow example.com', 'Always block bad.example']);
  assert.deepEqual(r.reply({ decision: 'allow' }), { decision: 'accept' });
  assert.deepEqual(r.reply({ decision: 'always' }), { decision: 'acceptForSession' });
  assert.deepEqual(r.reply({ decision: 'rule' }), { decision: { acceptWithExecpolicyAmendment: { execpolicy_amendment: ['git', 'status'] } } });
  assert.deepEqual(r.reply({ decision: 'host1' }), { decision: { applyNetworkPolicyAmendment: { network_policy_amendment: { host: 'bad.example', action: 'deny' } } } });
  assert.deepEqual(r.reply({ decision: 'deny' }), { decision: 'decline' });
  // "Approve + Auto" from an older phone still approves.
  assert.deepEqual(r.reply({ decision: 'auto' }), { decision: 'accept' });
  // A rule for a whole shell script reads as the script, on one line.
  const sh = codexRequest('item/commandExecution/requestApproval', { command: 'x', proposedExecpolicyAmendment: ['/bin/zsh', '-lc', "set -C\nprintf '%s' hi > out.txt"] });
  assert.equal(sh.payload.choices[0].label, "Always allow commands starting with set -C printf '%s' hi > out.txt");
});

test('Codex: only the answers it offers', () => {
  const r = codexRequest('item/commandExecution/requestApproval', { command: 'rm -rf build', availableDecisions: ['accept', 'cancel'], proposedExecpolicyAmendment: ['rm'] });
  assert.equal(r.payload.canAlways, false);
  assert.equal(r.payload.choices, undefined);
  assert.deepEqual(r.reply({ decision: 'deny' }), { decision: 'cancel' });
  const net = codexRequest('item/commandExecution/requestApproval', { networkApprovalContext: { host: 'api.example.com', protocol: 'https' } });
  assert.equal(net.payload.title, 'Codex wants to connect to api.example.com');
  assert.match(net.payload.summary, /Connect to api\.example\.com \(https\)/);
});

test('Codex: file changes show the diff and allow for the chat', () => {
  const items = new Map([['it1', { changes: [{ path: '/a.txt', kind: { type: 'add' }, diff: '+hi' }] }]]);
  const r = codexRequest('item/fileChange/requestApproval', { itemId: 'it1', grantRoot: '/repo' }, { items });
  assert.match(r.payload.summary, /add \/a\.txt\n\+hi/);
  assert.match(r.payload.summary, /Write access to \/repo/);
  assert.deepEqual(r.reply({ decision: 'always' }), { decision: 'acceptForSession' });
  assert.deepEqual(r.reply({ decision: 'deny' }), { decision: 'decline' });
});

test('Codex: more access, in plain words', () => {
  const permissions = { network: { enabled: true }, fileSystem: { read: null, write: ['/Users/me/x'], entries: [{ path: { type: 'path', path: '/etc/hosts' }, access: 'read' }] } };
  const r = codexRequest('item/permissions/requestApproval', { reason: 'To fetch deps', permissions });
  assert.equal(r.payload.summary, 'To fetch deps\n\nNetwork access\n\nRead /etc/hosts\n\nWrite /Users/me/x');
  assert.deepEqual(r.reply({ decision: 'allow' }), { permissions, scope: 'turn' });
  assert.deepEqual(r.reply({ decision: 'always' }).scope, 'session');
  assert.deepEqual(r.reply({ decision: 'deny' }), { permissions: {}, scope: 'turn' });
});

test('Codex: questions keep multi-select and secrets, and send each pick', () => {
  const r = codexRequest('item/tool/requestUserInput', { questions: [
    { id: 'checks', header: 'Checks', question: 'Which checks?', multiSelect: true, isOther: true, isSecret: false, options: [{ label: 'Lint', description: '' }, { label: 'Tests', description: 'Unit' }] },
    { id: 'token', header: 'Token', question: 'Your token?', multiSelect: false, isOther: false, isSecret: true, options: null },
    { id: 'skip', header: 'Skip', question: 'Anything else?', options: [{ label: 'No', description: '' }] },
  ] }, { name: 'Forge' });
  assert.equal(r.payload.kind, 'question');
  const [a, b] = r.payload.input.questions;
  assert.equal(a.multiSelect, true);
  assert.equal(b.secret, true);
  assert.deepEqual(b.options, []);
  assert.deepEqual(r.reply({ decision: 'allow', answers: { 'Which checks?': 'Lint, Tests', 'Your token?': 'sk-1', 'Anything else?': '[No preference]' }, answerLists: { 'Which checks?': ['Lint', 'Tests'] } }),
    { answers: { checks: { answers: ['Lint', 'Tests'] }, token: { answers: ['sk-1'] } } });
  // Older phones send one line per question.
  assert.deepEqual(r.reply({ decision: 'allow', answers: { 'Which checks?': 'Lint' } }), { answers: { checks: { answers: ['Lint'] } } });
  assert.deepEqual(r.reply({ decision: 'deny' }), { answers: {} });
});

test('Codex: a connector form, and a page to open', () => {
  const requestedSchema = { type: 'object', properties: { size: { type: 'string', enum: ['S', 'M'] } }, required: ['size'] };
  const r = codexRequest('mcpServer/elicitation/request', { serverName: 'shop', mode: 'form', message: 'Which size?', requestedSchema, _meta: null }, { name: 'Codex' });
  assert.equal(r.payload.kind, 'form');
  assert.deepEqual(r.payload.input.schema, requestedSchema);
  assert.deepEqual(r.reply({ decision: 'allow', content: { size: 'M' } }), { action: 'accept', content: { size: 'M' }, _meta: null });
  assert.deepEqual(r.reply({ decision: 'deny' }), { action: 'decline', content: null, _meta: null });
  const u = codexRequest('mcpServer/elicitation/request', { serverName: 'auth', mode: 'url', message: 'Sign in', url: 'https://example.com', elicitationId: 'e1' });
  assert.equal(u.payload.input.mode, 'url');
  assert.deepEqual(u.reply({ decision: 'allow' }), { action: 'accept', content: {}, _meta: null });
  assert.deepEqual(u.reply({ decision: 'cancel' }), { action: 'cancel', content: null, _meta: null });
});

test('Codex: anything else is not a decision', () => {
  assert.equal(codexRequest('item/tool/call', {}), null);
  assert.equal(codexRequest('account/chatgptAuthTokens/refresh', {}), null);
});

// ---------- the hook in Claude's settings ----------

test('the hook goes in for permissions and forms, and comes out cleanly', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-hook-test-'));
  try {
    const file = path.join(dir, 'settings.json');
    const theirs = { matcher: 'Bash', hooks: [{ type: 'command', command: '/usr/local/bin/their-hook' }] };
    fs.writeFileSync(file, JSON.stringify({ model: 'opus', hooks: { PermissionRequest: [theirs] } }));
    const hook = new PermissionHook({ port: 1, rank: 9, settingsFiles: [file], home: dir });
    hook.apply(file, JSON.parse(fs.readFileSync(file, 'utf8')), true);
    let s = JSON.parse(fs.readFileSync(file, 'utf8'));
    assert.equal(s.hooks.PermissionRequest.length, 2);
    assert.deepEqual(s.hooks.PermissionRequest[0], theirs);
    assert.match(s.hooks.PermissionRequest[1].hooks[0].command, /omni-hook\/permission\.sh$/);
    assert.match(s.hooks.Elicitation[0].hooks[0].command, /omni-hook\/permission\.sh$/);
    assert.equal(hook.installed(), true);
    hook.apply(file, s, true);   // turning it on twice adds nothing
    s = JSON.parse(fs.readFileSync(file, 'utf8'));
    assert.equal(s.hooks.PermissionRequest.length, 2);
    assert.equal(s.hooks.Elicitation.length, 1);
    hook.apply(file, s, false);
    s = JSON.parse(fs.readFileSync(file, 'utf8'));
    assert.deepEqual(s, { model: 'opus', hooks: { PermissionRequest: [theirs] } });
    assert.equal(hook.installed(), false);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('turning the hook off takes it out of every settings.json it was ever put in, listed account or not', () => {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-hook-test-'));
  try {
    const write = (f, v) => { fs.mkdirSync(path.dirname(f), { recursive: true }); fs.writeFileSync(f, JSON.stringify(v)); };
    const read = (f) => JSON.parse(fs.readFileSync(f, 'utf8'));
    const theirs = { matcher: 'Bash', hooks: [{ type: 'command', command: '/usr/local/bin/their-hook' }] };
    // Omni runs one account now (Personal); the hook went into Work when it was listed, and into ~/.claude before
    // separate accounts were on. A third folder Omni never wrote to has no entry and must stay untouched.
    const personal = path.join(home, '.claude-profiles', 'Personal', 'cli-data', 'settings.json');
    const work = path.join(home, '.claude-profiles', 'Work', 'cli-data', 'settings.json');
    const plain = path.join(home, '.claude', 'settings.json');
    const other = path.join(home, '.claude-profiles', 'Other', 'cli-data', 'settings.json');
    for (const f of [personal, work, other]) fs.mkdirSync(path.join(path.dirname(f), 'projects'), { recursive: true });
    write(plain, { model: 'opus' });
    write(other, { theme: 'dark' });
    const before = new PermissionHook({ port: 1, rank: 9, settingsFiles: [plain], home });
    before.setEnabled(true);
    const old = new PermissionHook({ port: 1, rank: 9, settingsFiles: [personal, work], home });
    old.setEnabled(true);
    write(work, { ...read(work), hooks: { ...read(work).hooks, PermissionRequest: [theirs, ...read(work).hooks.PermissionRequest] } });
    // An entry from an older Omni that kept no list, in a Claude folder found on the Mac.
    const unlisted = path.join(home, '.claude-old', 'settings.json');
    fs.mkdirSync(path.join(home, '.claude-old', 'projects'), { recursive: true });
    write(unlisted, { hooks: { PermissionRequest: [{ matcher: '*', hooks: [{ type: 'command', command: path.join(home, '.claude/omni-hook/permission.sh') }] }] } });
    fs.rmSync(path.join(path.dirname(other), 'settings.json.before-omni'), { force: true });
    const otherText = fs.readFileSync(other, 'utf8');

    const now = new PermissionHook({ port: 1, rank: 9, settingsFiles: [personal], home });
    assert.equal(now.has(work), true);
    assert.equal(now.installed(), true);
    assert.equal(now.setEnabled(false), false);
    assert.deepEqual(read(personal), {});
    assert.deepEqual(read(work), { hooks: { PermissionRequest: [theirs] } });
    assert.deepEqual(read(plain), { model: 'opus' });
    assert.deepEqual(read(unlisted), {});
    assert.equal(fs.readFileSync(other, 'utf8'), otherText);
    assert.equal(fs.existsSync(other + '.before-omni'), false);
    assert.equal(now.installed(), false);
  } finally { fs.rmSync(home, { recursive: true, force: true }); }
});
