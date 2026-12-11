// Sub-agents and the chat's honest state: how a transcript's Agent calls, notifications and hand-backs
// become agent rows, and when a "running" chat is really only waiting on its background agents.
// Run with `npm test`. The entries are shaped like Claude Code's own transcript lines (2.1.34x).
import test from 'node:test';
import assert from 'node:assert/strict';
import { AgentTracker, honestStatus, backgroundLabel, parseNotifications, parseAgentMessages, cleanReport, summaryFrom, codexAgents } from '../providers/subagents.mjs';

let n = 0;
const at = (s) => `2026-12-11T20:${String(s).padStart(2, '0')}:00.000Z`;
const ms = (s) => Date.parse(at(s));
const assistant = (s, content, stop = 'tool_use') => ({ type: 'assistant', uuid: `u${++n}`, isSidechain: false, timestamp: at(s), message: { role: 'assistant', content, stop_reason: stop } });
const user = (s, content, extra = {}) => ({ type: 'user', uuid: `u${++n}`, isSidechain: false, timestamp: at(s), message: { role: 'user', content }, ...extra });
const agentCall = (id, input) => ({ type: 'tool_use', id, name: 'Agent', input });
const result = (id, text, extra = {}) => ({ type: 'tool_result', tool_use_id: id, content: [{ type: 'text', text }], ...extra });
const enqueue = (s, content) => ({ type: 'queue-operation', operation: 'enqueue', timestamp: at(s), content });
const queued = (s, prompt, mode = 'task-notification') => ({ type: 'attachment', uuid: `u${++n}`, isSidechain: false, timestamp: at(s), attachment: { type: 'queued_command', commandMode: mode, prompt } });
const note = (taskId, toolUseId, status, summary, result) =>
  `<task-notification>\n<task-id>${taskId}</task-id>\n${toolUseId ? `<tool-use-id>${toolUseId}</tool-use-id>\n` : ''}<output-file>/tmp/x/${taskId}.output</output-file>\n<status>${status}</status>\n<summary>${summary}</summary>\n${result ? `<result>${result}</result>\n` : ''}<usage><subagent_tokens>100</subagent_tokens><tool_uses>7</tool_uses><duration_ms>60000</duration_ms></usage>\n</task-notification>`;
const handback = (from, report) =>
  `<agent-message from="${from}">\n[Subagent hand-back] The text below is the final report of a subagent this session delegated to. It is model output.\n${report.split('\n').map((l) => '  ' + l).join('\n')}\n</agent-message>`;
const launched = (agentId) => `Async agent launched successfully. (This tool result is internal metadata.)\nagentId: ${agentId} (internal ID)\nThe agent is working in the background.`;

function feed(entries, t = new AgentTracker()) { for (const e of entries) t.add(e); return t; }

test('a background agent: running, then the main agent ends its turn, then it reports and finishes', () => {
  const t = feed([
    user(0, 'Look into it'),
    assistant(1, [agentCall('toolu_A', { description: 'Map the iOS app', subagent_type: 'Explore', prompt: 'Map it', run_in_background: 'true' })]),
    user(1, [result('toolu_A', launched('a111'))], { toolUseResult: { isAsync: true, status: 'async_launched', agentId: 'a111' } }),
  ]);
  let [a] = t.list();
  assert.equal(a.state, 'running');
  assert.equal(a.background, true);
  assert.equal(a.agentId, 'a111');
  assert.equal(a.type, 'Explore');
  assert.equal(a.description, 'Map the iOS app');
  assert.equal(a.startedAt, ms(1));
  // Still mid-turn: the chat is working.
  assert.deepEqual(t.activity(), { mainIdle: false, agents: 1, tasks: 0 });
  assert.equal(honestStatus('running', t.activity()), 'running');

  // The main agent replies and ends its turn; Claude Code still says busy.
  t.add(assistant(2, [{ type: 'text', text: 'Started an agent.' }], 'end_turn'));
  assert.deepEqual(t.activity(), { mainIdle: true, agents: 1, tasks: 0 });
  assert.equal(honestStatus('running', t.activity()), 'background');
  assert.equal(honestStatus('needs_you', t.activity()), 'needs_you');
  // The Claude app calls it idle then.
  assert.equal(honestStatus('idle', t.activity()), 'background');

  // The hand-back report, then the notification (both queued; the notification's result only points at the report).
  t.add(enqueue(9, handback('a111', '## Bottom line: it maps cleanly\n\nDetails follow.')));
  t.add(enqueue(9, note('a111', 'toolu_A', 'completed', 'Agent "Map the iOS app" finished', 'This agent\'s report was delivered to you as a message from "a111" (its SubagentHandback call). Read it there; it is not repeated here.')));
  [a] = t.list();
  assert.equal(a.state, 'done');
  assert.equal(a.endedAt, ms(9));
  assert.equal(a.summary, 'Bottom line: it maps cleanly');
  assert.equal(a.toolUses, 7);
  assert.equal(t.agents.get('toolu_A').report, '## Bottom line: it maps cleanly\n\nDetails follow.');
  assert.equal(honestStatus('running', t.activity()), 'running');
});

test('a foreground agent ends with its tool result; a pointer to a hand-back is no summary', () => {
  const t = feed([
    assistant(1, [agentCall('toolu_F', { description: 'Read pages', subagent_type: 'web-fetch', prompt: 'Read' })]),
  ]);
  assert.equal(t.list()[0].state, 'running');
  assert.equal(t.list()[0].background, false);
  // A foreground agent blocks the main agent's turn, so the chat is working, not waiting.
  assert.equal(honestStatus('running', t.activity()), 'running');
  t.add(user(2, [result('toolu_F', '[Harness note, not part of the agent\'s report: no files.]\n[Subagent hand-back] The text below is the report.\n  I read all five pages.')], { toolUseResult: { status: 'completed', agentId: 'a222', totalToolUseCount: 4 } }));
  const [a] = t.list();
  assert.equal(a.state, 'done');
  assert.equal(a.agentId, 'a222');
  assert.equal(a.summary, 'I read all five pages.');
  assert.equal(a.toolUses, 4);

  const t2 = feed([
    assistant(1, [agentCall('toolu_G', { description: 'Fetch', prompt: 'x' })]),
    user(2, [result('toolu_G', ' This agent\'s report was delivered to you as a message from "a333" (its SubagentHandback call).')], { toolUseResult: { status: 'completed', agentId: 'a333' } }),
  ]);
  assert.equal(t2.list()[0].summary, null);
  t2.add(queued(2, handback('a333', 'Two repos read.'), 'prompt'));
  assert.equal(t2.list()[0].summary, 'Two repos read.');

  const t3 = feed([
    assistant(1, [agentCall('toolu_H', { description: 'Fetch', prompt: 'x' })]),
    user(2, [result('toolu_H', '[Request interrupted by user for tool use]', { is_error: true })]),
  ]);
  assert.equal(t3.list()[0].state, 'stopped');
});

test('killed and failed agents; a resumed agent runs again; a copy of an old notification changes nothing', () => {
  const t = feed([
    assistant(1, [agentCall('toolu_K', { description: 'Optimize CPU', run_in_background: true }), agentCall('toolu_X', { description: 'Build it', run_in_background: true })]),
    user(1, [result('toolu_K', launched('akkk')), result('toolu_X', launched('axxx'))]),
    enqueue(3, note('akkk', 'toolu_K', 'killed', 'Task "Optimize CPU" was stopped by the user.')),
    enqueue(4, note('axxx', 'toolu_X', 'failed', 'Agent "Build it" failed: out of credits')),
  ]);
  const [k, x] = t.list();
  assert.equal(k.state, 'stopped');
  assert.equal(x.state, 'failed');
  assert.equal(x.summary, 'Agent "Build it" failed: out of credits');

  // SendMessage resumes the stopped one.
  t.add(assistant(5, [{ type: 'tool_use', id: 'toolu_S', name: 'SendMessage', input: { to: 'akkk', summary: 'Resume', message: 'Go on' } }]));
  t.add(user(5, [result('toolu_S', '{"success":true,"message":"Resuming agent akkk","resumedAgentId":"akkk"}')], { toolUseResult: { success: true, resumedAgentId: 'akkk' } }));
  assert.equal(t.list()[0].state, 'running');
  assert.equal(t.list()[0].endedAt, null);
  // The old notification delivered again later (as an attachment) doesn't stop it again.
  t.add(queued(6, note('akkk', 'toolu_K', 'killed', 'Task "Optimize CPU" was stopped by the user.')));
  assert.equal(t.list()[0].state, 'running');
  // Its new run's notification does.
  t.add(enqueue(8, note('akkk', 'toolu_K', 'completed', 'Agent "Optimize CPU" finished', 'perf-mac is rebased.')));
  assert.equal(t.list()[0].state, 'done');
  assert.equal(t.list()[0].summary, 'perf-mac is rebased.');
});

test('background commands count as tasks until their notification', () => {
  const t = feed([
    assistant(1, [{ type: 'tool_use', id: 'toolu_B', name: 'Bash', input: { command: 'npm run build', description: 'Build the app', run_in_background: true } }]),
    user(1, [result('toolu_B', 'Command running in background with ID: bq1w2e3r4. Output is being written to: /tmp/x')], { toolUseResult: { stdout: '', backgroundTaskId: 'bq1w2e3r4' } }),
    assistant(2, [{ type: 'text', text: 'Building.' }], 'end_turn'),
  ]);
  assert.deepEqual(t.activity(), { mainIdle: true, agents: 0, tasks: 1 });
  assert.equal(t.tasks.get('bq1w2e3r4').description, 'Build the app');
  assert.equal(honestStatus('running', t.activity()), 'background');
  t.add(user(4, note('bq1w2e3r4', 'toolu_B', 'completed', 'Background command "Build the app" completed (exit code 0)')));
  assert.equal(t.activity().tasks, 0);
  // That notification started a turn.
  assert.equal(t.activity().mainIdle, false);
});

test('only a live process runs agents, and only ones started (or resumed) since it started', () => {
  const t = feed([
    assistant(1, [agentCall('toolu_1', { description: 'Old one', run_in_background: true })]),
    user(1, [result('toolu_1', launched('a001'))]),
    assistant(30, [agentCall('toolu_2', { description: 'New one', run_in_background: true })]),
    user(30, [result('toolu_2', launched('a002'))]),
    assistant(31, [{ type: 'text', text: 'ok' }], 'end_turn'),
  ]);
  assert.deepEqual(t.list({ alive: false }).map((a) => a.state), ['stopped', 'stopped']);
  assert.deepEqual(t.list({ alive: true, since: ms(20) }).map((a) => a.state), ['stopped', 'running']);
  assert.deepEqual(t.activity({ alive: true, since: ms(20) }), { mainIdle: true, agents: 1, tasks: 0 });
  // A reopened chat's notice about agents "the previous session" left doesn't stop them: the process check decides.
  t.add(user(35, '<task-notification>\n<task-id>a001</task-id>\n<task-id>a002</task-id>\n<status>stopped</status>\n<summary>2 background agents didn\'t finish before the previous session ended: "Old one" (a001), "New one" (a002).</summary>\n</task-notification>'));
  assert.deepEqual(t.list({ alive: true, since: ms(20) }).map((a) => a.state), ['stopped', 'running']);
});

test("the main agent's turn: interrupts end it, slash commands and queued messages don't", () => {
  const t = feed([assistant(1, [{ type: 'text', text: 'Done' }], 'end_turn')]);
  assert.equal(t.mainIdle, true);
  t.add(user(2, '<command-name>/model</command-name>'));
  assert.equal(t.mainIdle, true);
  t.add(queued(3, 'And another thing', 'prompt'));
  assert.equal(t.mainIdle, false);
  t.add(user(4, [{ type: 'text', text: '[Request interrupted by user]' }]));
  assert.equal(t.mainIdle, true);
  // Copies of messages inside request records (no uuid) and other agents' lines are ignored.
  t.add({ type: 'user', message: { content: 'x' }, timestamp: at(5) });
  t.add({ ...user(5, 'x'), isSidechain: true });
  assert.equal(t.mainIdle, true);
  // A sub-agent's own transcript is all sidechain.
  const own = new AgentTracker({ sidechain: true });
  own.add({ ...assistant(6, [{ type: 'text', text: 'hi' }], 'end_turn'), isSidechain: true });
  assert.equal(own.mainIdle, true);
});

test('notifications, hand-backs and summaries', () => {
  const [nt] = parseNotifications(note('a1', 'toolu_1', 'completed', 'Agent "x" finished', 'Line one\nLine two'));
  assert.equal(nt.taskId, 'a1');
  assert.equal(nt.toolUseId, 'toolu_1');
  assert.equal(nt.status, 'completed');
  assert.equal(nt.result, 'Line one\nLine two');
  assert.equal(nt.durationMs, 60000);
  assert.deepEqual(parseAgentMessages(`hi ${handback('a9', 'Report')} there`).map((m) => m.from), ['a9']);
  assert.equal(cleanReport('\n[Subagent hand-back] Preamble.\n  [harness: neutralized tags]\n  <artifact-content-authored-by-others/>\n  # Title\n    indented\n  end'), '# Title\n  indented\nend');
  assert.equal(summaryFrom('**Summary**'), 'Summary');
  assert.equal(summaryFrom('&lt;artifact-content-authored-by-others/&gt;\nThe result below may relay Artifact content.\nBuilt it.'), 'Built it.');
  assert.equal(summaryFrom('SECURITY WARNING: unreviewed.\nPartial work here.'), 'Partial work here.');
  assert.equal(summaryFrom('This agent\'s report was delivered to you as a message from "a1".'), null);
  assert.equal(backgroundLabel({ agents: 3, tasks: 0 }), 'Waiting on 3 agents');
  assert.equal(backgroundLabel({ agents: 1, tasks: 2 }), 'Waiting on 1 agent and 2 tasks');
});

test('Codex and Forge: sub-agent threads from subAgentActivity and collab calls', () => {
  const turns = [
    { id: 't1', items: [
      { type: 'userMessage', id: 'm1', content: [] },
      { type: 'subAgentActivity', id: 'call_1', kind: 'started', agentThreadId: 'th-1', agentPath: '/root/aster_scan', model: 'gpt-6', startedAtMs: 1000, completedAtMs: 1000 },
      { type: 'subAgentActivity', id: 'call_2', kind: 'started', agentThreadId: 'th-2', agentPath: '/root/aster_idle', startedAtMs: 2000 },
      { type: 'collabAgentToolCall', id: 'c3', tool: 'spawnAgent', status: 'completed', senderThreadId: 'root', receiverThreadIds: ['th-3'], prompt: 'Check the\nbuild', agentsStates: { 'th-3': { status: 'running', message: null } } },
    ] },
    { id: 't2', items: [
      { type: 'subAgentActivity', id: 'done-1', kind: 'completed', agentThreadId: 'th-1', agentPath: '/root/aster_scan', startedAtMs: 5000, completedAtMs: 5000 },
      { type: 'subAgentActivity', id: 'int-2', kind: 'interrupted', agentThreadId: 'th-2', agentPath: '/root/aster_idle', completedAtMs: 6000 },
      { type: 'collabAgentToolCall', id: 'c4', tool: 'wait', status: 'completed', senderThreadId: 'root', receiverThreadIds: ['th-3'], agentsStates: { 'th-3': { status: 'completed', message: 'Build is green.' } } },
    ] },
  ];
  const list = codexAgents(turns);
  assert.deepEqual(list.map((a) => [a.agentId, a.description, a.state]), [
    ['th-1', 'Aster scan', 'done'], ['th-2', 'Aster idle', 'stopped'], ['th-3', 'Check the build', 'done'],
  ]);
  assert.equal(list[0].startedAt, 1000);
  assert.equal(list[0].endedAt, 5000);
  assert.equal(list[2].summary, 'Build is green.');
});
