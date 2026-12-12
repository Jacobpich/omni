import test from 'node:test';
import assert from 'node:assert/strict';
import { Usage } from '../providers/usage.mjs';

const later = () => new Date(Date.now() + 3600e3).toISOString();

test('usage is read again soon after a chat used some, and old numbers say when they are from', async () => {
  let n = 0, down = false;
  const u = new Usage({ read: {
    codex: async () => { if (down) throw new Error('401'); return { week: { used: ++n, resetsAt: later() }, session: { used: 85, resetsAt: later() } }; },
    claude: async () => ({ week: { used: 26.1, resetsAt: later() }, session: null }),
  } });
  assert.equal((await u.get()).codex.week.used, 1);
  assert.equal((await u.get()).codex.week.used, 1, 'kept for a while');
  u.tried -= 30e3;
  assert.equal((await u.get()).codex.week.used, 1, 'still kept after 30 s with nothing used');
  u.touch();
  const b = await u.get();
  assert.equal(b.codex.week.used, 2, 'read again once a turn ended');
  // Codex stops answering: its last number stays, with its own time; Claude's moves on.
  down = true; u.last.codex.at -= 60e3;
  const c = await u.get(true);
  assert.equal(c.codex.week.used, 2);
  assert.ok(c.claude.at > c.codex.at);
  down = false; u.tried -= 25e3;
  assert.equal((await u.get()).codex.week.used, 3, 'tried again soon after a failure');
});

test('a limit that has started over is not shown with the old number', async () => {
  const u = new Usage({ read: { codex: async () => ({ week: { used: 40, resetsAt: later() }, session: { used: 99, resetsAt: new Date(Date.now() - 1000).toISOString() } }), claude: async () => null } });
  const r = await u.get();
  assert.equal(r.codex.session, null);
  assert.equal(r.codex.week.used, 40);
  assert.equal(r.claude, undefined);
});
