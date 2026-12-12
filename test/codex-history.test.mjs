// Exercise the real provider cache, paging and stream against a controllable app-server.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { CodexProvider, FLAVORS } from '../providers/codex.mjs';

const turn = (id, ...items) => ({ id, items: items.length ? items : [{ id, type: 'agentMessage', text: id }] });

function fixture(t, initial) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-history-'));
  const events = [];
  const provider = new CodexProvider({ emit: (type, data) => events.push({ type, data }) },
    { ...FLAVORS.forge, home, findBin: () => null });
  const source = { turns: initial };
  provider.threads.set('chat', { id: 'chat', cwd: home });
  provider.lockMap = async () => new Map();
  provider.readerRpc = async () => ({
    async call(method, { limit, cursor }) {
      assert.equal(method, 'thread/turns/list');
      const start = Number(cursor || 0), end = start + limit;
      const data = source.turns.slice().reverse().slice(start, end);
      return { data: structuredClone(data), nextCursor: end < source.turns.length ? String(end) : null };
    },
  });
  t.after(() => {
    provider.unwatch('chat');
    fs.rmSync(home, { recursive: true, force: true });
  });
  return { provider, source, home, events };
}

test('refresh after a long disconnect fills every missing turn, then handles a rollback', async t => {
  const { provider, source } = fixture(t, [turn('start'), turn('second')]);
  await provider.load('chat');
  source.turns.push(...Array.from({ length: 47 }, (_, i) => turn('new' + i)));
  const items = await provider.refreshRecent('chat');
  assert.deepEqual(items.map(i => i.text), source.turns.map(t => t.id));
  const page = await provider.read('chat', 3);
  assert.equal(page.offset, 46);
  assert.deepEqual(page.items.map(i => i.text), ['new44', 'new45', 'new46']);
  const older = await provider.read('chat', 3, page.offset);
  assert.deepEqual([older.offset, older.total], [43, 49]);
  assert.deepEqual(older.items.map(i => i.text), ['new41', 'new42', 'new43']);
  source.turns.length = 1;
  assert.deepEqual((await provider.refreshRecent('chat')).map(i => i.text), ['start']);
});

test('tool completion edits only the affected suffix and preserves earlier agent state', async t => {
  const agent = { type: 'subAgentActivity', agentThreadId: 'worker', agentPath: '/root/reviewer' };
  const tool = { id: 'tool', type: 'commandExecution', command: 'pwd', status: 'inProgress' };
  const { provider, source, events } = fixture(t, [
    turn('a', { ...agent, id: 'start', kind: 'started' }), turn('b'), turn('c'), turn('d'), turn('e'), turn('f', tool),
  ]);
  provider.watch('chat');
  const history = await provider.load('chat');
  const feed = provider.feeds.get('chat').feed;
  feed.update(history.items);
  source.turns[5] = turn('f', { ...tool, status: 'completed', aggregatedOutput: '/repo' }, { ...agent, id: 'end', kind: 'completed' });
  feed.update(await provider.refreshRecent('chat'));
  feed.update(await provider.refreshRecent('chat'));
  assert.equal(events.length, 1);
  assert.deepEqual(events[0], { type: 'transcript', data: { id: 'forge:chat', from: 6, total: 7,
    items: [{ kind: 'tool_result', uuid: 'tool', toolUseId: 'tool', text: '/repo', isError: false }] } });
  assert.equal(history.agents[0].state, 'done');
  assert.equal(history.agents[0].description, 'Reviewer');
});

test('older local picture references follow file changes outside the latest page', async t => {
  const { provider, source, home } = fixture(t, []);
  const file = path.join(home, 'picture.png');
  source.turns = [turn('a', { id: 'img', type: 'imageView', path: file }), turn('b'), turn('c'), turn('d'), turn('e')];
  await provider.load('chat');
  fs.writeFileSync(file, Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB', 'base64'));
  const items = await provider.refreshRecent('chat');
  assert.equal(items[1].imageRefs[0].width, 1);
  assert.equal((await provider.image('chat', 'img', 0)).path, file);
  fs.unlinkSync(file);
  assert.equal((await provider.refreshRecent('chat'))[1].imageRefs, undefined);
});

test('a burst during a slow refresh triggers one follow-up and cannot restore stale text', async t => {
  const { provider } = fixture(t, [turn('start')]);
  await provider.load('chat');
  let calls = 0, release;
  const blocked = new Promise(resolve => { release = resolve; });
  provider.readerRpc = async () => ({
    async call() {
      const first = ++calls === 1;
      if (first) await blocked;
      return { data: [turn(first ? 'older' : 'latest'), turn('start')] };
    },
  });
  const slow = provider.refreshRecent('chat');
  const burst = Array.from({ length: 10 }, () => provider.refreshRecent('chat'));
  release();
  await slow;
  for (const items of await Promise.all(burst)) assert.equal(items.at(-1).text, 'latest');
  assert.equal(calls, 2);
});
