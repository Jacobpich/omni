// A chat's time in the list, and its place: its last message, tool or agent step (providers/activity.mjs), not
// when its files were last written, and for a chat with sub-chats, the newest of theirs too.
// Transcript lines are shaped like Claude Code's (2.1.34x) and Codex's rollouts, as seen in real ones,
// bookkeeping included: the lines that moved chats up in the list without anything being said in them.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { lastActivity, claudeEntryTime, codexEntryTime, claudeChatActivity, addFamilyActivity } from '../providers/activity.mjs';
import { CodexProvider } from '../providers/codex.mjs';
import { startServer } from './server-helper.mjs';

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-activity-'));
test.after(() => fs.rmSync(dir, { recursive: true, force: true }));

const T0 = Date.parse('2026-12-11T16:00:00.000Z');
const at = (min) => new Date(T0 + min * 60000).toISOString();
const ms = (min) => T0 + min * 60000;
const line = (o) => JSON.stringify(o) + '\n';
let n = 0;
const uid = () => `00000000-0000-4000-8000-${String(++n).padStart(12, '0')}`;

// ---------- Claude Code transcripts ----------
const user = (min, content, extra = {}) => line({ type: 'user', uuid: uid(), isSidechain: false, userType: 'external', timestamp: at(min), message: { role: 'user', content }, ...extra });
const reply = (min, text) => line({ type: 'assistant', uuid: uid(), isSidechain: false, timestamp: at(min), message: { role: 'assistant', model: 'claude-opus-5-5', content: [{ type: 'text', text }], stop_reason: 'end_turn' } });
const toolUse = (min) => line({ type: 'assistant', uuid: uid(), isSidechain: false, timestamp: at(min), message: { role: 'assistant', content: [{ type: 'tool_use', id: 'toolu_1', name: 'Bash', input: { command: 'ls' } }] } });
const toolResult = (min, out = 'a b c') => user(min, [{ type: 'tool_result', tool_use_id: 'toolu_1', content: out }]);
/** What Claude Code (and the Claude app) append when a chat is resumed, closed, retitled or synced. */
const bookkeeping = (min) => [
  line({ type: 'last-prompt', lastPrompt: 'hello', sessionId: 'x' }),
  line({ type: 'custom-title', customTitle: 'A title', sessionId: 'x' }),
  line({ type: 'ai-title', aiTitle: 'Another title', sessionId: 'x' }),
  line({ type: 'agent-name', agentName: 'x', sessionId: 'x' }),
  line({ type: 'mode', mode: 'normal', sessionId: 'x' }),
  line({ type: 'bridge-session', sessionId: 'x', bridgeSessionId: 'cse_1', lastSequenceNum: 5 }),
  line({ type: 'api-request-route', provider: 'anthropic', credential: 'login', sessionId: 'x' }),
  line({ type: 'artifact-autoreact-ledger', v: '1', sessionId: 'x', artifacts: '{}' }),
  line({ type: 'cost-state', sessionId: 'x', totalCostUSD: 1.5 }),
  line({ type: 'file-history-snapshot', messageId: uid(), snapshot: { timestamp: at(min) } }),
  line({ type: 'queue-operation', operation: 'enqueue', timestamp: at(min), sessionId: 'x', content: '<task-notification><status>killed</status></task-notification>' }),
  line({ type: 'queue-operation', operation: 'dequeue', timestamp: at(min), sessionId: 'x' }),
  line({ type: 'attachment', uuid: uid(), timestamp: at(min), attachment: { type: 'todo_reminder' } }),
  line({ type: 'system', subtype: 'away_summary', uuid: uid(), timestamp: at(min), content: 'While you were away…' }),
  line({ type: 'system', subtype: 'compact_boundary', uuid: uid(), timestamp: at(min), content: 'Conversation compacted' }),
  user(min, 'This session is being continued from a previous conversation…', { isCompactSummary: true, isVisibleInTranscriptOnly: true }),
  user(min, '<local-command-caveat>Caveat: …</local-command-caveat>', { isMeta: true }),
];
const write = (name, ...parts) => { const f = path.join(dir, name); fs.mkdirSync(path.dirname(f), { recursive: true }); fs.writeFileSync(f, parts.flat().join('')); return f; };
const touch = (f, when = new Date()) => fs.utimesSync(f, when, when);

test('a Claude chat goes by its last message, whatever is written after it, and moves when something is said', () => {
  const f = write('claude-a.jsonl', user(0, 'hello'), toolUse(1), toolResult(2), reply(3, 'done'));
  assert.equal(lastActivity(f, claudeEntryTime), ms(3));
  // Hours later: Claude Code closing it, the Claude app quitting, a title, a ledger sync, a compact, a queued
  // notification for a background command that was stopped. None of it is anyone saying anything.
  fs.appendFileSync(f, bookkeeping(600).join(''));
  touch(f);
  assert.equal(lastActivity(f, claudeEntryTime), ms(3));
  // A tool step and a reply are.
  fs.appendFileSync(f, toolUse(601) + toolResult(602));
  assert.equal(lastActivity(f, claudeEntryTime), ms(602));
  fs.appendFileSync(f, bookkeeping(700).join('') + reply(703, 'all done') + bookkeeping(800).join(''));
  assert.equal(lastActivity(f, claudeEntryTime), ms(703));
  // Read fresh (a new server), the same answer.
  const copy = write('claude-a-copy.jsonl', fs.readFileSync(f, 'utf8'));
  assert.equal(lastActivity(copy, claudeEntryTime), ms(703));
});

test('a line still being written waits until it is whole; a huge last line still counts', () => {
  const f = write('claude-b.jsonl', user(0, 'hello'), reply(1, 'hi'));
  const half = reply(5, 'still writing');
  fs.appendFileSync(f, half.slice(0, 40));
  assert.equal(lastActivity(f, claudeEntryTime), ms(1));
  fs.appendFileSync(f, half.slice(40));
  assert.equal(lastActivity(f, claudeEntryTime), ms(5));
  // A tool result far bigger than one read (a long log, a picture), with bookkeeping after it.
  fs.appendFileSync(f, toolUse(9) + toolResult(10, 'x'.repeat(3 * 1024 * 1024)) + bookkeeping(900).join(''));
  assert.equal(lastActivity(f, claudeEntryTime), ms(10));
  assert.equal(lastActivity(write('claude-empty.jsonl', bookkeeping(5)), claudeEntryTime), null);
  assert.equal(lastActivity(path.join(dir, 'missing.jsonl'), claudeEntryTime), null);
});

test("a Claude chat's sub-agents working are its activity; their bookkeeping isn't", () => {
  const f = write('proj/chat-c.jsonl', user(0, 'look into it'), toolUse(1));
  const agents = path.join(dir, 'proj', 'chat-c', 'subagents');
  const agent = write('proj/chat-c/subagents/agent-a1.jsonl', user(1, 'Find the bug', { isSidechain: true }), toolUse(30));
  write('proj/chat-c/subagents/agent-a1.meta.json', '{"agentType":"general-purpose"}');
  assert.equal(claudeChatActivity([f], true), ms(30));
  fs.appendFileSync(agent, bookkeeping(90).join(''));
  touch(agent);
  assert.equal(claudeChatActivity([f], true), ms(30));
  fs.appendFileSync(agent, reply(45, 'Found it'));
  assert.equal(claudeChatActivity([f], true), ms(45));
  // A chat moved to another folder has a transcript in each: the newer one tells.
  const moved = write('proj2/chat-c.jsonl', user(0, 'look into it'), toolUse(1), reply(50, 'fixed'));
  assert.equal(claudeChatActivity([f, moved], true), ms(50));
  assert.ok(fs.existsSync(agents));
  assert.equal(claudeChatActivity([], false), null);
});

// ---------- Codex and Forge rollouts ----------
const ev = (min, type, extra = {}) => line({ timestamp: at(min), type: 'event_msg', payload: { type, ...extra } });
const item = (min, payload) => line({ timestamp: at(min), type: 'response_item', payload });
const turn = (min, text) => [
  ev(min, 'thread_settings_applied', { thread_settings: { model: 'gpt-6' } }), ev(min, 'task_started'),
  item(min, { type: 'message', role: 'developer', content: [{ type: 'input_text', text: '<permissions>' }] }),
  item(min, { type: 'additional_tools', tools: [] }),
  line({ timestamp: at(min), type: 'turn_context', payload: { cwd: '/x' } }),
  item(min, { type: 'message', role: 'user', content: [{ type: 'input_text', text }] }),
  item(min + 1, { type: 'reasoning', summary: [] }),
  item(min + 1, { type: 'function_call', name: 'exec', arguments: '{}', call_id: 'c1' }),
  item(min + 2, { type: 'function_call_output', call_id: 'c1', output: 'ok' }),
  item(min + 3, { type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'Done.' }] }),
  line({ timestamp: at(min + 3), type: 'token_usage_record', payload: {} }), ev(min + 3, 'token_count'), ev(min + 3, 'task_complete'),
];
/** What the Codex app (or anything else) writes when it opens a chat, renames it or picks its settings. */
const codexBookkeeping = (min) => [
  ev(min, 'thread_settings_applied', { thread_settings: { model: 'gpt-6' } }),
  line({ timestamp: at(min), type: 'session_meta', payload: { id: 'x' } }),
  item(min, { type: 'message', role: 'developer', content: [{ type: 'input_text', text: 'settings' }] }),
  line({ timestamp: at(min), type: 'world_state', payload: {} }),
  ev(min, 'thread_name_updated', { thread_name: 'New name' }), ev(min, 'token_count'),
];

test('a Codex chat goes by its last turn, not the settings an app writes when it opens it', () => {
  const f = write('codex-a.jsonl', line({ timestamp: at(0), type: 'session_meta', payload: { id: 'x' } }), turn(0, 'hello'));
  assert.equal(lastActivity(f, codexEntryTime), ms(3));
  fs.appendFileSync(f, codexBookkeeping(420).join(''));
  touch(f);
  assert.equal(lastActivity(f, codexEntryTime), ms(3));
  fs.appendFileSync(f, turn(500, 'keep going').join(''));
  assert.equal(lastActivity(f, codexEntryTime), ms(503));
  // A turn that's still going: its newest step.
  fs.appendFileSync(f, [ev(600, 'task_started'), item(600, { type: 'message', role: 'user', content: [] }), item(604, { type: 'custom_tool_call', name: 'apply_patch', input: '' })].join(''));
  assert.equal(lastActivity(f, codexEntryTime), ms(604));
});

test("a Codex chat's time counts its sub-agents' work; a chat with nothing said goes by when it was made", () => {
  const home = path.join(dir, 'codex-home');
  fs.mkdirSync(home, { recursive: true });
  const flavor = { id: 'codex', name: 'Codex', home, homeEnv: 'CODEX_HOME', findBin: () => null, appRe: /^$/, missing: '' };
  const p = new CodexProvider({ childEnv: () => ({}) }, flavor);
  const main = write('codex-home/main.jsonl', line({ timestamp: at(0), type: 'session_meta', payload: { id: 'main' } }), turn(0, 'start agents'), codexBookkeeping(300));
  const agent = write('codex-home/agent.jsonl', line({ timestamp: at(1), type: 'session_meta', payload: { id: 'agent' } }), turn(1, 'look'), turn(40, 'more'), codexBookkeeping(400));
  const fresh = write('codex-home/fresh.jsonl', line({ timestamp: at(100), type: 'session_meta', payload: { id: 'fresh' } }), codexBookkeeping(200));
  const sec = (min) => ms(min) / 1000;
  const thread = (id, file, extra = {}) => ({ id, path: file, cwd: '/Users/test/codex', createdAt: sec(0), updatedAt: sec(400), source: 'vscode', ...extra });
  p.threads = new Map([['main', thread('main', main)], ['fresh', thread('fresh', fresh, { createdAt: sec(100), updatedAt: sec(200) })]]);
  p.agentThreads = new Map([['main', [thread('agent', agent, { parentThreadId: 'main' })]]]);
  const list = p.summaries(new Map());
  const by = Object.fromEntries(list.map((s) => [s.id, s]));
  assert.equal(by['codex:main'].lastActivity, ms(43), "the sub-agent's last step, not either file's settings");
  assert.equal(by['codex:fresh'].lastActivity, ms(100));
  assert.equal(list.length, 2, 'sub-agents stay out of the list');
});

// ---------- sub-chats ----------

test('a chat with sub-chats goes by the newest activity in its family; sub-chats listed apart don\'t count', () => {
  const list = [
    { id: 'a', lastActivity: ms(10) },
    { id: 'a1', parentId: 'a', lastActivity: ms(50) },
    { id: 'a11', parentId: 'a1', lastActivity: ms(90) },
    { id: 'a2', parentId: 'a', lastActivity: ms(20), archived: true },
    { id: 'b', lastActivity: ms(70) },
    { id: 'b1', parentId: 'b', lastActivity: ms(5) },
    { id: 'gone', parentId: 'missing', lastActivity: ms(1) },
    { id: 'x', parentId: 'y', lastActivity: ms(3) }, { id: 'y', parentId: 'x', lastActivity: ms(4) },   // never expected
  ];
  addFamilyActivity(list, (p, k) => !!p.archived === !!k.archived);
  const fam = Object.fromEntries(list.map((s) => [s.id, s.familyActivity]));
  assert.equal(fam.a, ms(90), 'a sub-chat of a sub-chat brings it up too');
  assert.equal(fam.a1, ms(90));
  assert.equal(fam.a11, ms(90));
  assert.equal(fam.a2, ms(20));
  assert.equal(fam.b, ms(70), 'older sub-chats leave it where it is');
  assert.equal(fam.gone, ms(1));
  assert.ok(fam.x >= ms(3) && fam.y >= ms(4));
  assert.equal(list[0].lastActivity, ms(10), 'its own time stays its own');
  // The order the phone and the web page give the top level: the time each row shows, newest first.
  const top = list.filter((s) => !s.parentId).sort((p, q) => q.familyActivity - p.familyActivity).map((s) => s.id);
  assert.deepEqual(top, ['a', 'b']);
});

// ---------- end to end, through a real server ----------

const transcript = (home, cwd, id) => {
  const d = path.join(home, '.claude', 'projects', cwd.replace(/[^a-zA-Z0-9]/g, '-'));
  fs.mkdirSync(d, { recursive: true });
  return path.join(d, id + '.jsonl');
};
const withCwd = (cwd, id, text) => text.split('\n').filter(Boolean).map((l) => JSON.stringify({ ...JSON.parse(l), cwd, sessionId: id })).join('\n') + '\n';
const sleep = (t) => new Promise((r) => setTimeout(r, t));

test('the list: bookkeeping, opening, renaming and a message still waiting don\'t move a chat; a reply or a sub-chat\'s work does', { timeout: 60000 }, async () => {
  const cwd = '/Users/test/recent-times';
  const [a, b, sub] = [crypto.randomUUID(), crypto.randomUUID(), crypto.randomUUID()];
  const srv = await startServer();
  const mac = spawn('/bin/sh', ['-c', "trap '' TERM; while :; do sleep 1; done"], { stdio: 'ignore' });
  try {
    const fa = transcript(srv.home, cwd, a), fb = transcript(srv.home, cwd, b), fs1 = transcript(srv.home, cwd, sub);
    fs.writeFileSync(fa, withCwd(cwd, a, user(0, 'Plan the release') + reply(2, 'Planned.')));
    fs.writeFileSync(fb, withCwd(cwd, b, user(30, 'Fix the login') + reply(31, 'Fixed.')));
    // A chat `a` launched: Claude Code says so first in its transcript.
    fs.writeFileSync(fs1, line({ type: 'derived-from', sessions: [{ id: a, via: 'launch' }] }) + withCwd(cwd, sub, user(60, 'Write the notes') + toolUse(61) + toolResult(62)));
    // Then nothing is said, but the files are written: Claude Code closes `b` (and the Claude app quits), `a`
    // gets its title and ledger, both a minute ago.
    fs.appendFileSync(fb, bookkeeping(400).join(''));
    fs.appendFileSync(fa, bookkeeping(400).join(''));
    touch(fb); touch(fa);

    const list = async () => Object.fromEntries((await srv.get('/api/sessions?fresh=1')).body.sessions.map((s) => [s.id, s]));
    const order = (l) => Object.values(l).filter((s) => !s.parentId).sort((p, q) => q.familyActivity - p.familyActivity).map((s) => s.id);
    let l = await list();
    assert.equal(l[a].lastActivity, ms(2));
    assert.equal(l[b].lastActivity, ms(31));
    assert.equal(l[sub].parentId, a);
    assert.equal(l[sub].lastActivity, ms(62));
    assert.equal(l[a].familyActivity, ms(62), "its sub-chat's tool step");
    assert.equal(l[b].familyActivity, ms(31));
    assert.deepEqual(order(l), [a, b]);

    // Opening a chat, renaming it, and a message held for the Mac (where it's busy) say nothing in it yet. Drafts
    // stay on the phone or the web page and never reach the Mac at all.
    assert.equal((await srv.get(`/api/sessions/${b}`)).status, 200);
    assert.equal((await srv.post(`/api/sessions/${b}/rename`, { title: 'Login fix' })).status, 200);
    srv.macChat(b, mac.pid, 'busy');
    const sent = await srv.post(`/api/sessions/${b}/send`, { text: 'and the logout too' });
    assert.equal(sent.body.waiting, true, sent.text);
    l = await list();
    assert.equal(l[b].title, 'Login fix');
    assert.equal(l[b].lastActivity, ms(31));
    assert.equal(l[a].lastActivity, ms(2));
    assert.deepEqual(order(l), [a, b]);

    // The Mac answers in `b`: it goes to the top, and says when.
    await sleep(50);
    fs.appendFileSync(fb, withCwd(cwd, b, user(100, 'and the logout too') + reply(101, 'Both fixed.')));
    l = await list();
    assert.equal(l[b].lastActivity, ms(101));
    assert.deepEqual(order(l), [b, a]);
  } finally { mac.kill('SIGKILL'); await srv.stop(); }
});
