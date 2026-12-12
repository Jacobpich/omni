import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { TurnWatch } from '../providers/turns.mjs';

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-turns-'));
const event = (type) => JSON.stringify({ timestamp: '2026-12-11T22:44:15.212Z', type: 'event_msg', payload: { type } }) + '\n';
const item = (text) => JSON.stringify({ type: 'response_item', payload: { type: 'custom_tool_call_output', output: text } }) + '\n';

function file(name, ...lines) {
  const f = path.join(dir, name);
  fs.writeFileSync(f, lines.join(''));
  return f;
}

test('a turn is going from task_started until task_complete', () => {
  const w = new TurnWatch();
  const f = file('a.jsonl', event('session_meta'), event('task_started'), item('ls'));
  assert.equal(w.open(f), true);
  // Quiet for a long time (thinking, a long command): still going, however old the last write is.
  const old = new Date(Date.now() - 10 * 60 * 1000);
  fs.utimesSync(f, old, old);
  assert.equal(w.open(f), true);
  fs.appendFileSync(f, item('done') + event('token_count') + event('task_complete'));
  assert.equal(w.open(f), false);
  fs.appendFileSync(f, event('token_count'));
  assert.equal(w.open(f), false, 'lines after the end of a turn leave it finished');
  fs.appendFileSync(f, event('task_started'));
  assert.equal(w.open(f), true, 'the next turn');
});

test('a stopped turn ends it too', () => {
  const w = new TurnWatch();
  const f = file('b.jsonl', event('task_started'), item('x'), event('turn_aborted'));
  assert.equal(w.open(f), false);
});

test('growth without a marker keeps the last answer', () => {
  const w = new TurnWatch();
  const f = file('c.jsonl', event('task_started'));
  assert.equal(w.open(f), true);
  fs.appendFileSync(f, item('a'.repeat(5000)));
  assert.equal(w.open(f), true);
});

test('a marker written in two pieces is seen once it is whole', () => {
  const w = new TurnWatch();
  const f = file('d.jsonl', event('task_started'), item('working'));
  assert.equal(w.open(f), true);
  const end = event('task_complete');
  fs.appendFileSync(f, end.slice(0, 40));
  assert.equal(w.open(f), true);
  fs.appendFileSync(f, end.slice(40));
  assert.equal(w.open(f), false);
});

test('marker text quoted inside a tool output does not count', () => {
  const w = new TurnWatch();
  const quoted = '{"type":"event_msg","payload":{"type":"task_complete"}}';
  const f = file('e.jsonl', event('task_started'), item(`grep found ${quoted}`));
  assert.equal(w.open(f), true);
});

test("a file that never says, or isn't there, is unknown", () => {
  const w = new TurnWatch();
  assert.equal(w.open(file('f.jsonl', event('session_meta'), item('hi'))), null);
  assert.equal(w.open(path.join(dir, 'missing.jsonl')), null);
  assert.equal(w.open(null), null);
});

test('a file that was rewritten shorter is read again', () => {
  const w = new TurnWatch();
  const f = file('g.jsonl', event('task_started'), item('a'.repeat(2000)));
  assert.equal(w.open(f), true);
  fs.writeFileSync(f, event('task_complete'));
  assert.equal(w.open(f), false);
});

test('keep forgets files no longer asked about', () => {
  const w = new TurnWatch();
  const a = file('h.jsonl', event('task_started'));
  const b = file('i.jsonl', event('task_complete'));
  w.open(a); w.open(b);
  w.keep(new Set([a]));
  assert.deepEqual([...w.files.keys()], [a]);
});
