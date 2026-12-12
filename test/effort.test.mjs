// The effort beside the model: which levels there are, and that a pick stays with its chat.
import test from 'node:test';
import assert from 'node:assert/strict';
import { modelChoices } from '../providers/codex.mjs';
import { cleanEffort, fitEffort } from '../providers/effort.mjs';
import { startServer } from './server-helper.mjs';

test('a pick the model has stays; one it lacks becomes the closest below', () => {
  const all = ['low', 'medium', 'high', 'xhigh', 'max', 'ultra'];
  assert.equal(fitEffort('ultra', all), 'ultra');
  assert.equal(fitEffort('ultra', all.slice(0, 5)), 'max');
  assert.equal(fitEffort('low', ['medium', 'high']), 'medium');
  assert.equal(fitEffort('ultra', undefined), 'ultra');
  assert.equal(fitEffort(null, all), null);
  assert.equal(cleanEffort('high'), 'high');
  assert.equal(cleanEffort('High; rm'), null);
  assert.equal(cleanEffort(5), null);
});

test('Codex: each model lists its own levels, and the config says which is used', () => {
  const r = modelChoices({ model: 'a', model_reasoning_effort: 'high' }, [
    { id: 'a', defaultReasoningEffort: 'low', supportedReasoningEfforts: [{ reasoningEffort: 'low', description: 'Fast' }, { reasoningEffort: 'ultra', description: 'Most' }, { reasoningEffort: 'newlevel', description: '' }] },
    { id: 'b' },
  ]);
  assert.equal(r.effort, 'high');
  assert.deepEqual(r.models[1].efforts.map((e) => e.label), ['Low', 'Ultra', 'Newlevel']);
  assert.equal(r.models[1].defaultEffort, 'low');
  assert.equal(r.models[2].efforts, undefined);
});

test('Claude: the effort and Ultracode picked for a chat are kept with it', async (t) => {
  const id = '11111111-2222-4333-8444-555555555555';
  const srv = await startServer({ sessions: { [id]: { title: 'One', cwd: '/', createdAt: Date.now() } } });
  t.after(() => srv.stop());
  const claude = (await srv.get('/api/providers')).body.providers.find((p) => p.id === 'claude');
  assert.deepEqual(claude.efforts.map((e) => e.id), ['low', 'medium', 'high', 'xhigh', 'max']);
  assert.equal(claude.defaultEffort, 'medium');
  const chat = async () => (await srv.get(`/api/sessions/${id}`)).body.session;
  assert.equal((await chat()).chosenEffort, null);
  assert.equal((await srv.post(`/api/sessions/${id}/effort`, { effort: 'max' })).status, 200);
  assert.equal((await srv.post(`/api/sessions/${id}/effort`, { ultracode: true })).status, 200);
  let s = await chat();
  assert.deepEqual([s.chosenEffort, s.ultracode], ['max', true]);
  assert.equal((await srv.post(`/api/sessions/${id}/effort`, { effort: 'ultra' })).status, 400);
  await srv.post(`/api/sessions/${id}/effort`, { ultracode: false });
  s = await chat();
  assert.deepEqual([s.chosenEffort, s.ultracode], ['max', false]);
});
