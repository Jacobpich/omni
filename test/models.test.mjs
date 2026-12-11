// The model button: which models a Codex or Forge chat can pick.
// Run with `npm test` (Node's own test runner; nothing to install).
import test from 'node:test';
import assert from 'node:assert/strict';
import { modelChoices } from '../providers/codex.mjs';

test('Codex: Default, then model/list, then profiles', () => {
  const listed = [
    { id: 'gpt-a', displayName: 'GPT A', isDefault: true },
    { id: 'gpt-b', displayName: 'GPT B' },
  ];
  const { models, defaultModel } = modelChoices({}, listed, [{ name: 'local', model: 'llama', provider: 'ollama' }]);
  assert.deepEqual(models.map((m) => m.id), ['', 'gpt-a', 'gpt-b', 'profile:local']);
  assert.equal(models[1].label, 'GPT A');
  assert.equal(defaultModel, 'gpt-a');
});

test("Codex: the config's model wins as the default and isn't listed twice", () => {
  const { models, defaultModel } = modelChoices({ model: 'gpt-b' }, [{ id: 'gpt-a', isDefault: true }, { id: 'gpt-b' }]);
  assert.deepEqual(models.map((m) => m.id), ['', 'gpt-a', 'gpt-b']);
  assert.equal(models[0].label, 'Default (gpt-b)');
  assert.equal(defaultModel, 'gpt-b');
});

test('Forge: its local model from config.toml', () => {
  const { models, defaultModel } = modelChoices({ model: 'Qwen-local', model_provider: 'omlx' }, []);
  assert.deepEqual(models.map((m) => m.id), ['', 'Qwen-local']);
  assert.equal(models[1].label, 'Qwen-local');
  assert.equal(defaultModel, 'Qwen-local');
});

test('nothing configured: just Default', () => {
  const { models, defaultModel } = modelChoices({}, []);
  assert.deepEqual(models, [{ id: '', label: 'Default' }]);
  assert.equal(defaultModel, null);
});
