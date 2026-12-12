// App hub links: only HTTPS addresses that really reach this server are handed out, and the install page
// still opens (from the address the phone used) when there's none. Run with `npm test`.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import { AppHub, servedBases, serveCommand } from '../providers/apps.mjs';

const APP = { bundleId: 'com.example.demo', name: 'Demo', version: '1.0', build: '7', mtime: 1, installable: true, icon: null, file: '/nowhere/Demo.ipa', kind: 'ipa' };

function makeHub(opts) {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-apps-test-'));
  const hub = new AppHub({ dataDir, served: async () => [], ...opts });
  hub.scan = async () => [APP];
  hub.find = async (id) => (id === APP.bundleId ? APP : null);
  hub.phoneApps = async () => ({ apps: {}, device: null });
  hub.links.list = async () => [];
  return hub;
}

/// A stand-in for Tailscale Serve: forwards /sub/apps/... to the hub's /apps/..., answers 404 for everything else.
async function forwarder(hub) {
  const srv = http.createServer(async (req, res) => {
    const p = new URL(req.url, 'http://x').pathname;
    if (p.startsWith('/sub/apps/') && await hub.serve(req, res, p.slice(4)) !== false) return;
    res.writeHead(404); res.end('404 page not found');
  });
  await new Promise((r) => srv.listen(0, '127.0.0.1', r));
  return { srv, origin: `http://127.0.0.1:${srv.address().port}` };
}

test('a guessed address Serve does not forward is never handed out', async () => {
  const quiet = console.log; console.log = () => {};
  const hub = makeHub({ port: 8798 });
  const { srv, origin } = await forwarder(hub);
  try {
    hub.guesses = () => [`${origin}/clauderemote`];
    assert.equal(await hub.httpsBase(true), null);
    const { apps } = await hub.list({ origin: 'http://100.64.0.1:8798' });
    assert.equal(apps[0].install, null);
    // The page still opens, straight from the server, and says how to set up installs.
    assert.equal(apps[0].page, 'http://100.64.0.1:8798/apps/com.example.demo/');
    const res = await fetch(`${origin}/sub/apps/com.example.demo/`);
    const body = await res.text();
    assert.equal(res.status, 200);
    assert.match(body, /tailscale serve --bg --set-path \/clauderemote\/apps http:\/\/127\.0\.0\.1:8798\/apps/);
    assert.doesNotMatch(body, /itms-services/);
    assert.match(body, /src="\/apps\/com\.example\.demo\/icon\.png"|class="i"/);
    // No manifest without an HTTPS address: it would point at nothing.
    assert.equal((await fetch(`${origin}/sub/apps/com.example.demo/manifest.plist`)).status, 404);
  } finally { srv.close(); console.log = quiet; }
});

test('an address that reaches this server is used for the page, install link and manifest', async () => {
  const quiet = console.log; console.log = () => {};
  const hub = makeHub({ port: 8798 });
  const { srv, origin } = await forwarder(hub);
  try {
    hub.guesses = () => [`${origin}/clauderemote`, `${origin}/sub`];
    assert.equal(await hub.httpsBase(true), `${origin}/sub/apps`);
    const { apps } = await hub.list({ origin: 'http://100.64.0.1:8798' });
    assert.equal(apps[0].page, `${origin}/sub/apps/com.example.demo/`);
    assert.equal(apps[0].install, `itms-services://?action=download-manifest&url=${origin}/sub/apps/com.example.demo/manifest.plist`);
    const man = await (await fetch(`${origin}/sub/apps/com.example.demo/manifest.plist`)).text();
    assert.match(man, new RegExp(`<string>${origin}/sub/apps/com\\.example\\.demo/7\\.ipa</string>`));
    // Another server answering hub.json (say the other Omni edition) isn't this one.
    const other = makeHub({ port: 8798 });
    other.guesses = () => [`${origin}/sub`];
    assert.equal(await other.httpsBase(true), null);
  } finally { srv.close(); console.log = quiet; }
});

test('an address set by hand is used as is', async () => {
  const hub = makeHub({ port: 8798, publicURL: () => 'https://mac.example.ts.net/omni/' });
  hub.guesses = () => { throw new Error('not checked'); };
  assert.equal(await hub.httpsBase(), 'https://mac.example.ts.net/omni/apps');
});

test('Serve handlers that forward to the server are found, others ignored', () => {
  const status = { Web: {
    'mac.example.ts.net:443': { Handlers: {
      '/headroom/': { Path: '/Users/x/Library/Application Support/Headroom/install' },
      '/homegym-aster': { Proxy: 'http://127.0.0.1:8748/homegym-aster' },
      '/clauderemote/apps': { Proxy: 'http://127.0.0.1:8798/apps' },
      '/omni': { Proxy: 'http://localhost:8798' },
      '/other': { Proxy: 'http://127.0.0.1:8799' },
    } },
    'mac.example.ts.net:8443': { Handlers: { '/': { Proxy: 'http://127.0.0.1:8798' } } },
  } };
  assert.deepEqual(servedBases(status, 8798), [
    'https://mac.example.ts.net/clauderemote/apps',
    'https://mac.example.ts.net/omni/apps',
    'https://mac.example.ts.net:8443/apps',
  ]);
  assert.deepEqual(servedBases({}, 8798), []);
  assert.equal(serveCommand(8798), 'tailscale serve --bg --set-path /clauderemote/apps http://127.0.0.1:8798/apps');
});

test('the link scan resumes at the correct byte after a split UTF-8 character and a restart', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-link-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'chat.jsonl');
  const hub = new AppHub({ dataDir: dir });
  const first = '{"text":"hello"}\n';
  const second = Buffer.from('{"text":"🗺️ https://mac.example.ts.net/apps/demo"}\n');
  const split = second.indexOf('🗺') + 2;
  fs.writeFileSync(file, first);
  fs.appendFileSync(file, second.subarray(0, split));
  const found = [];
  const onLine = entry => found.push(entry.text);
  await hub.links.readNew(file, onLine);
  assert.equal(hub.links.files[file], Buffer.byteLength(first));
  fs.writeFileSync(hub.links.file, JSON.stringify({ files: hub.links.files, hits: {} }));
  const restarted = new AppHub({ dataDir: dir });
  fs.appendFileSync(file, second.subarray(split));
  await restarted.links.readNew(file, onLine);
  await restarted.links.readNew(file, onLine);
  assert.deepEqual(found, ['🗺️ https://mac.example.ts.net/apps/demo']);
});
