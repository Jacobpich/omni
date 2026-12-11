// Pictures in chats: what's found in Claude, Codex and Forge histories, and the references items carry.
// Run with `npm test`.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { imageInfo, imageUrl, imageRefs, claudeImages, codexImages, readImage, splitDataUrl } from '../providers/images.mjs';
import { normalizeTurn } from '../providers/codex.mjs';

// A real 1x1 PNG.
const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';

/** The start of a JPEG: an EXIF block with this orientation, then a frame header of this size. */
function jpegHead(width, height, orientation = 1) {
  const tiff = Buffer.alloc(26);
  tiff.write('MM', 0, 'latin1'); tiff.writeUInt16BE(42, 2); tiff.writeUInt32BE(8, 4);
  tiff.writeUInt16BE(1, 8);                                     // one entry
  tiff.writeUInt16BE(0x0112, 10); tiff.writeUInt16BE(3, 12); tiff.writeUInt32BE(1, 14); tiff.writeUInt16BE(orientation, 18);
  const exif = Buffer.concat([Buffer.from('Exif\0\0', 'latin1'), tiff]);
  const app1 = Buffer.concat([Buffer.from([0xff, 0xe1]), u16(exif.length + 2), exif]);
  const sof = Buffer.from([0xff, 0xc0, 0x00, 0x11, 0x08, height >> 8, height & 255, width >> 8, width & 255, 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1]);
  return Buffer.concat([Buffer.from([0xff, 0xd8]), app1, sof, Buffer.from([0xff, 0xda])]);
}
function u16(n) { const b = Buffer.alloc(2); b.writeUInt16BE(n); return b; }

test('image types and sizes come from the first bytes', () => {
  assert.deepEqual(imageInfo(Buffer.from(PNG, 'base64')), { type: 'image/png', width: 1, height: 1 });
  assert.deepEqual(imageInfo(jpegHead(640, 480)), { type: 'image/jpeg', width: 640, height: 480 });
  // A phone photo taken upright is stored sideways with orientation 6: it shows taller than wide.
  assert.deepEqual(imageInfo(jpegHead(4032, 3024, 6)), { type: 'image/jpeg', width: 3024, height: 4032 });
  const gif = Buffer.concat([Buffer.from('GIF89a', 'latin1'), Buffer.from([20, 0, 10, 0]), Buffer.alloc(4)]);
  assert.deepEqual(imageInfo(gif), { type: 'image/gif', width: 20, height: 10 });
  const webp = Buffer.alloc(30);
  webp.write('RIFF', 0, 'latin1'); webp.write('WEBPVP8X', 8, 'latin1'); webp.writeUIntLE(1669, 24, 3); webp.writeUIntLE(1138, 27, 3);
  assert.deepEqual(imageInfo(webp), { type: 'image/webp', width: 1670, height: 1139 });
  assert.equal(imageInfo(Buffer.from('{"not":"an image"}')), null);
  assert.equal(imageInfo(Buffer.alloc(0)), null);
});

test('a JPEG whose size sits past a big metadata block still gets its size', () => {
  const head = jpegHead(1200, 900);
  // A 40 KB APP2 block (a colour profile, say) before the frame header.
  const app2 = Buffer.concat([Buffer.from([0xff, 0xe2]), u16(40 * 1024 + 2), Buffer.alloc(40 * 1024)]);
  const jpeg = Buffer.concat([head.subarray(0, 2), app2, head.subarray(2), Buffer.alloc(1024)]);
  assert.deepEqual(imageRefs([{ b64: jpeg.toString('base64') }], 'c', 'i'), [{ url: imageUrl('c', 'i', 0), width: 1200, height: 900 }]);
});

test('data URLs are split into type and base64', () => {
  assert.deepEqual(splitDataUrl(`data:image/png;base64,${PNG}`), { type: 'image/png', b64: PNG });
  assert.deepEqual(splitDataUrl(PNG), { type: null, b64: PNG });
});

test('Claude: pictures you attached and pictures tools returned, in order', () => {
  const img = (data = PNG) => ({ type: 'image', source: { type: 'base64', media_type: 'image/png', data } });
  const m = { type: 'user', uuid: 'u1', message: { content: [
    img(),
    { type: 'text', text: 'what is this?' },
    { type: 'tool_result', tool_use_id: 'toolu_A', content: [{ type: 'text', text: 'Screenshot taken' }, img(), img()] },
    { type: 'tool_result', tool_use_id: 'toolu_B', content: 'plain text result' },
    { type: 'image', source: { type: 'url', url: 'https://example.com/x.png' } },   // not held in the chat: skipped
  ] } };
  const pics = claudeImages(m);
  assert.deepEqual(pics.map((p) => p.owner), ['user', 'toolu_A', 'toolu_A']);
  assert.equal(pics[0].b64, PNG);
  // References are numbered by their place among all the message's pictures.
  const forA = imageRefs(pics, 'claude-work:c1', 'u1', (p) => p.owner === 'toolu_A');
  assert.deepEqual(forA, [
    { url: '/api/sessions/claude-work%3Ac1/image/u1/1', width: 1, height: 1 },
    { url: '/api/sessions/claude-work%3Ac1/image/u1/2', width: 1, height: 1 },
  ]);
  assert.deepEqual(claudeImages({ message: { content: 'just text' } }), []);
});

test('a picture that is not a picture, or a file that is gone, gets no reference', () => {
  const srcs = [{ b64: Buffer.from('hello').toString('base64') }, { path: '/nonexistent/omni-test.png' }, { b64: PNG }];
  assert.deepEqual(imageRefs(srcs, 'c', 'i'), [{ url: imageUrl('c', 'i', 2), width: 1, height: 1 }]);
});

test('Codex and Forge: what each kind of item holds', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-images-'));
  const file = path.join(dir, 'shot.png');
  fs.writeFileSync(file, Buffer.from(PNG, 'base64'));
  try {
    assert.deepEqual(codexImages({ type: 'imageView', id: 'v1', path: file }), [{ path: file }]);
    assert.deepEqual(codexImages({ type: 'userMessage', id: 'm1', content: [{ type: 'text', text: 'hi' }, { type: 'localImage', path: file }, { type: 'image', url: `data:image/png;base64,${PNG}` }] })
      .map((s) => s.path || s.type), [file, 'image/png']);
    const mcp = { type: 'mcpToolCall', id: 'c1', server: 'cua', tool: 'js', status: 'completed', result: { content: [{ type: 'text', text: 'ok' }, { type: 'image', data: PNG, mimeType: 'image/png' }] } };
    assert.equal(codexImages(mcp)[0].b64, PNG);
    // Forge's picture tool says what it made in structuredContent.
    const made = { type: 'mcpToolCall', id: 'c2', server: 'image', tool: 'generate', status: 'completed', result: { content: [{ type: 'text', text: 'Made it' }], structuredContent: { images: [{ path: file, width: 1, height: 1 }] } } };
    assert.deepEqual(codexImages(made).map((s) => s.made), [true]);
    // Codex image generation: the saved file, else the base64 the item holds.
    assert.deepEqual(codexImages({ type: 'imageGeneration', id: 'g1', status: 'completed', savedPath: file, result: PNG }), [{ path: file, made: true }]);
    assert.equal(codexImages({ type: 'imageGeneration', id: 'g2', status: 'completed', savedPath: path.join(dir, 'gone.png'), result: PNG.repeat(2) })[0].b64, PNG.repeat(2));
    assert.deepEqual(codexImages({ type: 'dynamicToolCall', id: 'd1', contentItems: [{ type: 'inputImage', imageUrl: `data:image/jpeg;base64,${PNG}` }, { type: 'inputImage', imageUrl: 'https://example.com/a.png' }] }).map((s) => s.type), ['image/jpeg']);

    const turn = { id: 't1', status: 'completed', items: [
      { type: 'userMessage', id: 'm1', content: [{ type: 'text', text: 'look' }, { type: 'localImage', path: file }] },
      { type: 'imageView', id: 'v1', path: file },
      mcp, made,
      { type: 'imageGeneration', id: 'g1', status: 'completed', savedPath: file, result: PNG },
      { type: 'imageGeneration', id: 'g3', status: 'failed', result: '' },
    ] };
    const items = normalizeTurn(turn, 'forge:th1');
    const ref = (item, n) => ({ url: `/api/sessions/forge%3Ath1/image/${item}/${n}`, width: 1, height: 1 });
    assert.deepEqual(items.find((x) => x.kind === 'user').imageRefs, [ref('m1', 0)]);
    assert.deepEqual(items.find((x) => x.kind === 'tool_result' && x.toolUseId === 'v1').imageRefs, [ref('v1', 0)]);
    assert.deepEqual(items.find((x) => x.kind === 'tool_result' && x.toolUseId === 'c1').imageRefs, [ref('c1', 0)]);
    assert.equal(items.find((x) => x.kind === 'tool_result' && x.toolUseId === 'c2').imageRefs, undefined);
    // Pictures a model made are their own items, after the tool that made them.
    assert.deepEqual(items.filter((x) => x.kind === 'image').map((x) => x.imageRefs), [[ref('c2', 0)], [ref('g1', 0)]]);
    assert.equal(items.findIndex((x) => x.kind === 'image'), items.findIndex((x) => x.kind === 'tool_result' && x.toolUseId === 'c2') + 1);
    // Without a chat id (nothing to point at), items stay as they were.
    assert.ok(normalizeTurn(turn).every((x) => !x.imageRefs && x.kind !== 'image'));
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('reading a picture back: bytes and type, files checked to be pictures', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-images-'));
  try {
    const png = path.join(dir, 'a.png'), text = path.join(dir, 'notes.png');
    fs.writeFileSync(png, Buffer.from(PNG, 'base64'));
    fs.writeFileSync(text, 'secret notes');
    const a = await readImage({ b64: PNG });
    assert.equal(a.type, 'image/png');
    assert.equal(a.buf.length, Buffer.from(PNG, 'base64').length);
    assert.equal(a.file, undefined);
    const b = await readImage({ path: png });
    assert.equal(b.type, 'image/png');
    assert.equal(b.file.size, a.buf.length);
    assert.equal(await readImage({ path: text }), null);
    assert.equal(await readImage({ path: path.join(dir, 'missing.png') }), null);
    assert.equal(await readImage(null), null);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});
