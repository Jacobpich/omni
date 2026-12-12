import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { ProjectIndex, projectFields } from '../providers/codex-projects.mjs';
import { parseToml } from '../providers/codex.mjs';

const result = (label, root = '/work/demo') => JSON.stringify({ output: JSON.stringify([{ label, path: root }]) });
const call = JSON.stringify({ name: 'list_projects' }) + '\n';

function fixture(t) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-projects-'));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  for (const dir of ['sessions', 'archived_sessions']) fs.mkdirSync(path.join(home, dir));
  fs.writeFileSync(path.join(home, 'config.toml'), '[projects."/work"]\n[projects."/work/demo"]\n');
  return { index: new ProjectIndex(home, parseToml), active: path.join(home, 'sessions', 'log.jsonl'),
    archive: path.join(home, 'archived_sessions', 'old.jsonl') };
}

test('sidebar names follow the newest log, including archiving, replacement, truncation and removal', async t => {
  const { index, active, archive } = fixture(t);
  const name = async () => projectFields('/work/demo/src', await index.refresh()).repo;
  fs.writeFileSync(archive, call + result('Older'));
  fs.utimesSync(archive, 1, 1);
  fs.writeFileSync(active, call + result('First'));
  const scan = index.list();
  assert.equal(index.list(), scan, 'overlapping requests share the scan');
  assert.deepEqual(projectFields('/work/demo/src', await scan), { project: 'First', repo: 'First', projectPath: '/work/demo' });
  assert.equal(projectFields('/work/demo2', await scan).repo, 'work');
  fs.appendFileSync(active, '\n' + result('Newer') + '\n');
  assert.equal(await name(), 'Newer');
  fs.writeFileSync(active + '.new', call + result('Other') + '\n' + result('Moved') + '\n');
  fs.renameSync(active + '.new', active);
  assert.equal(await name(), 'Moved');
  fs.writeFileSync(active, result('No matching call'));
  assert.equal(await name(), 'Older');
  fs.unlinkSync(archive);
  assert.equal(await name(), 'demo');
});

test('a split label survives a read boundary and a later append finishing a UTF-8 character', async t => {
  const { index, active } = fixture(t);
  const line = Buffer.from(call + result('Grüße', '/work/demo'));
  const split = line.indexOf('ü') + 1;
  fs.writeFileSync(active, ' '.repeat(1024 * 1024 - split));
  fs.appendFileSync(active, line.subarray(0, split));
  assert.equal((await index.list())[0].label, 'demo');
  fs.appendFileSync(active, line.subarray(split));
  assert.equal((await index.refresh())[0].label, 'Grüße');
  assert.equal((await new ProjectIndex(path.dirname(path.dirname(active)), parseToml).list())[0].label, 'Grüße');
});
