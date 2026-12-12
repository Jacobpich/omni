// The side panel's tabs through the real server: files, git changes, local web pages. (The simulator needs one
// running, so only its list and its refusals are here.)
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import path from 'node:path';
import { startServer } from './server-helper.mjs';

const on = await startServer({ config: { terminal: true } });
const off = await startServer();
const root = fs.mkdtempSync(path.join(on.home, 'projects-'));
const repo = path.join(root, 'app');
const git = (...a) => execFileSync('/usr/bin/git', ['-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@example.com', ...a]);
fs.mkdirSync(path.join(repo, 'src'), { recursive: true });
git('init', '-q', '-b', 'main');
fs.writeFileSync(path.join(repo, 'src/a b.js'), 'one\ntwo\nthree\n');
fs.writeFileSync(path.join(repo, 'gone.txt'), 'x\n');
git('add', '.'); git('commit', '-qm', 'First');
fs.writeFileSync(path.join(repo, 'src/a b.js'), 'one\n2\nthree\nfour\n');
fs.rmSync(path.join(repo, 'gone.txt'));
fs.writeFileSync(path.join(repo, 'new.md'), '# hi\nthere');
fs.writeFileSync(path.join(repo, 'pic.png'), Buffer.from([137, 80, 78, 71, 0, 0, 1]));
const q = encodeURIComponent;

const site = http.createServer((req, res) => { res.setHeader('content-type', 'text/html'); res.end(`<title>My app</title>${req.url} ${req.headers.host}`); });
await new Promise((r) => site.listen(0, '127.0.0.1', r));
const port = site.address().port;

test.after(async () => { site.close(); await on.stop(); await off.stop(); });

test('switched off, nothing is served', async () => {
  assert.equal((await off.get('/api/panel')).body.allowed, false);
  for (const p of ['/api/files', '/api/files/read?path=/etc/hosts', '/api/changes?cwd=/', '/api/local', '/api/simulators']) assert.equal((await off.get(p)).status, 403, p);
  assert.match(await tunnel(off, port), /^HTTP\/1\.1 403/);
});

test('files: a folder, a text file, a picture, and what is missing', async () => {
  assert.deepEqual({ ...(await on.get('/api/panel')).body, simulator: null, home: null }, { allowed: true, sameMac: true, simulator: null, home: null });
  const r = (await on.get(`/api/files?path=${q(repo)}`)).body;
  assert.deepEqual(r.entries.map((e) => e.name), ['.git', 'src', 'new.md', 'pic.png']);
  assert.equal(r.parent, root);
  const t = (await on.get(`/api/files/read?path=${q(repo + '/src/a b.js')}`)).body;
  assert.equal(t.kind, 'text'); assert.equal(t.text, 'one\n2\nthree\nfour\n');
  assert.equal((await on.get(`/api/files/read?path=${q(repo + '/pic.png')}`)).body.kind, 'image');
  assert.equal((await on.get(`/api/files/raw?path=${q(repo + '/new.md')}`)).status, 415);
  assert.equal((await on.get(`/api/files/read?path=${q(repo + '/nope')}`)).status, 404);
  assert.deepEqual((await on.get(`/api/files/find?dir=${q(repo)}&q=${q('B a')}`)).body.files, ['src/a b.js']);
  // A folder that isn't in git is searched too.
  assert.deepEqual((await on.get(`/api/files/find?dir=${q(root)}&q=new`)).body.files, ['app/new.md']);
});

test('changes: counts, new and deleted files, diffs and commits', async () => {
  const { repos: [r] } = (await on.get(`/api/changes?cwd=${q(repo + '/src')}`)).body;
  assert.equal(r.branch, 'main'); assert.equal(r.name, 'app');
  const by = Object.fromEntries(r.files.map((f) => [f.path, f]));
  assert.deepEqual([by['src/a b.js'].status, by['src/a b.js'].added, by['src/a b.js'].removed], ['changed', 2, 1]);
  assert.deepEqual([by['gone.txt'].status, by['gone.txt'].removed], ['deleted', 1]);
  assert.deepEqual([by['new.md'].status, by['new.md'].added], ['new', 2]);
  assert.deepEqual([r.added, r.removed], [4, 2]);
  assert.equal(r.commits[0].title, 'First');
  const d = async (p) => (await on.get(`/api/changes/diff?root=${q(r.root)}&path=${q(p)}`)).body.diff;
  assert.match(await d('src/a b.js'), /-two\n\+2\n three\n\+four/);
  assert.match(await d('new.md'), /\+# hi\n\+there/);
  assert.match(await d('gone.txt'), /-x/);
  assert.equal((await on.get(`/api/changes/diff?root=${q(r.root)}&path=${q('../../x')}`)).status, 400);
  assert.match((await on.get(`/api/changes/diff?root=${q(r.root)}&commit=${r.commits[0].id}`)).body.diff, /\+three/);
  // A folder of projects shows the ones inside it.
  assert.deepEqual((await on.get(`/api/changes?cwd=${q(root)}`)).body.repos.map((x) => x.name), ['app']);
});

test('web pages on this Mac are listed and reachable, but never Omni itself', async () => {
  const { ports } = (await on.get('/api/local')).body;
  assert.equal(ports.find((p) => p.port === port)?.title, 'My app');
  assert.ok(!ports.some((p) => p.port === on.port));
  assert.match(await tunnel(on, port), new RegExp(`^HTTP/1\\.1 101[\\s\\S]*<title>My app</title>/x localhost:${port}`));
  assert.match(await tunnel(on, on.port), /^HTTP\/1\.1 403/);
  assert.match(await tunnel(on, 22), /^HTTP\/1\.1 403/);
  assert.match(await tunnel({ ...on, token: 'wrong' }, port), /^HTTP\/1\.1 401/);
  assert.match(await tunnel(on, port, 'Origin: http://evil.example\r\n'), /^HTTP\/1\.1 403/);
});

test('a simulator that does not exist is refused', async () => {
  assert.equal((await on.post('/api/simulators/nope/start')).status, 404);
});

/// Opens the plain connection to a port and asks for /x through it; returns everything that came back.
function tunnel(srv, to, extra = '') {
  return new Promise((resolve) => {
    let out = '', asked = false;
    const s = net.connect(srv.port, '127.0.0.1', () => s.write(`GET /api/local/${to} HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: omni-tcp\r\nx-token: ${srv.token}\r\n${extra}\r\n`));
    s.on('data', (d) => { out += d; if (!asked && out.startsWith('HTTP/1.1 101')) { asked = true; s.write(`GET /x HTTP/1.1\r\nHost: localhost:${to}\r\nConnection: close\r\n\r\n`); } });
    s.on('close', () => resolve(out)); s.on('error', () => resolve(out));
    setTimeout(() => s.destroy(), 3000);
  });
}
