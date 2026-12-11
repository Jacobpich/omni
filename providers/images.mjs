// Pictures in chats: screenshots and image files the models look at, pictures they make, and ones you attach.
// Chat items never carry the bytes (a screenshot can be megabytes). Each picture becomes a small reference,
// { url, width, height }, and the phone fetches the bytes from GET /api/sessions/<chat>/image/<item>/<n>.
//
// A picture's source is either { b64, type } (held in the chat's own history) or { path } (a file on this Mac:
// an image Codex viewed or made). `n` is the picture's place among its item's sources, so the server finds it
// again by reading the same item the same way.
import fs from 'node:fs';
import fsp from 'node:fs/promises';

/** Where a picture's bytes are served from. */
export function imageUrl(chatId, itemId, n) {
  return `/api/sessions/${encodeURIComponent(chatId)}/image/${encodeURIComponent(itemId)}/${n}`;
}

/** The image type and pixel size from a picture's first bytes; null if it isn't a picture this knows. */
export function imageInfo(buf) {
  if (!buf || buf.length < 12) return null;
  const ascii = (a, b) => buf.toString('latin1', a, b);
  if (buf[0] === 0x89 && ascii(1, 4) === 'PNG') {
    return buf.length >= 24 ? { type: 'image/png', width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) } : { type: 'image/png' };
  }
  if (buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) return { type: 'image/jpeg', ...jpegSize(buf) };
  if (ascii(0, 4) === 'GIF8') return { type: 'image/gif', width: buf.readUInt16LE(6), height: buf.readUInt16LE(8) };
  if (ascii(0, 4) === 'RIFF' && ascii(8, 12) === 'WEBP') {
    const kind = ascii(12, 16);
    if (kind === 'VP8X' && buf.length >= 30) return { type: 'image/webp', width: 1 + buf.readUIntLE(24, 3), height: 1 + buf.readUIntLE(27, 3) };
    if (kind === 'VP8 ' && buf.length >= 30) return { type: 'image/webp', width: buf.readUInt16LE(26) & 0x3fff, height: buf.readUInt16LE(28) & 0x3fff };
    if (kind === 'VP8L' && buf.length >= 25) { const b = buf.readUInt32LE(21); return { type: 'image/webp', width: (b & 0x3fff) + 1, height: ((b >>> 14) & 0x3fff) + 1 }; }
    return { type: 'image/webp' };
  }
  if (ascii(4, 8) === 'ftyp') {
    const brand = ascii(8, 12);
    if (/^(heic|heix|hevc|hevx|heim|heis|mif1|msf1)$/.test(brand)) return { type: 'image/heic' };
    if (/^avi[fs]$/.test(brand)) return { type: 'image/avif' };
    return null;
  }
  if (buf[0] === 0x42 && buf[1] === 0x4d && buf.length >= 26) return { type: 'image/bmp', width: buf.readInt32LE(18), height: Math.abs(buf.readInt32LE(22)) };
  if ((ascii(0, 4) === 'II*\0' || ascii(0, 4) === 'MM\0*')) return { type: 'image/tiff' };
  return null;
}

/** A JPEG's size, turned the way it shows (its EXIF orientation can swap width and height). */
function jpegSize(buf) {
  let i = 2, turned = false;
  while (i + 9 < buf.length) {
    if (buf[i] !== 0xff) return {};
    const marker = buf[i + 1];
    if (marker === 0xff) { i++; continue; }
    if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd8)) { i += 2; continue; }
    if (marker === 0xd9 || marker === 0xda) return {};
    const len = buf.readUInt16BE(i + 2);
    if (marker === 0xe1 && buf.toString('latin1', i + 4, i + 10) === 'Exif\0\0') turned = exifTurned(buf, i + 10, Math.min(buf.length, i + 2 + len));
    if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
      const height = buf.readUInt16BE(i + 5), width = buf.readUInt16BE(i + 7);
      return turned ? { width: height, height: width } : { width, height };
    }
    i += 2 + len;
  }
  return {};
}
/** Whether a JPEG's EXIF says to show it turned a quarter (orientations 5 to 8). */
function exifTurned(buf, tiff, end) {
  try {
    const le = buf.toString('latin1', tiff, tiff + 2) === 'II';
    const u16 = (o) => (le ? buf.readUInt16LE(o) : buf.readUInt16BE(o));
    const u32 = (o) => (le ? buf.readUInt32LE(o) : buf.readUInt32BE(o));
    const ifd = tiff + u32(tiff + 4);
    const count = u16(ifd);
    for (let k = 0; k < count; k++) {
      const e = ifd + 2 + k * 12;
      if (e + 12 > end) break;
      if (u16(e) === 0x0112) return u16(e + 8) >= 5;
    }
  } catch {}
  return false;
}

/** "data:image/png;base64,AAAA" -> { type, b64 }; plain base64 stays as it is. */
export function splitDataUrl(s) {
  const m = /^data:([\w/+.-]+)?(?:;[^,]*)?;base64,/.exec(String(s).slice(0, 200));
  return m ? { type: m[1] || null, b64: String(s).slice(m[0].length) } : { type: null, b64: String(s) };
}

/** The first bytes of a base64 picture, enough to read its size. */
function headOfBase64(b64, bytes) {
  return Buffer.from(b64.slice(0, Math.ceil(bytes / 3) * 4), 'base64');
}

const infoOfBlock = new WeakMap();    // a history's image block -> what it holds (worked out once)
const infoOfFile = new Map();         // path -> { stamp, info }
/** Type and size of a picture source, or null if it's gone or isn't a picture. Cheap to call again. */
export function sourceInfo(src) {
  if (!src) return null;
  if (src.b64 != null) {
    if (src.key && infoOfBlock.has(src.key)) return infoOfBlock.get(src.key);
    let info = imageInfo(headOfBase64(src.b64, 16 * 1024));
    // A JPEG with a big EXIF block can keep its size further in.
    if (info?.type === 'image/jpeg' && !info.width && src.b64.length > 22 * 1024) info = imageInfo(headOfBase64(src.b64, 512 * 1024)) || info;
    if (src.key) infoOfBlock.set(src.key, info);
    return info;
  }
  if (src.path) {
    let st;
    try { st = fs.statSync(src.path); } catch { return null; }
    if (!st.isFile()) return null;
    const stamp = `${st.size}:${st.mtimeMs}`;
    const hit = infoOfFile.get(src.path);
    if (hit?.stamp === stamp) return hit.info;
    let info = null;
    try {
      const fd = fs.openSync(src.path, 'r');
      const head = (bytes) => { const b = Buffer.alloc(Math.min(st.size, bytes)); return b.subarray(0, fs.readSync(fd, b, 0, b.length, 0)); };
      try {
        info = imageInfo(head(16 * 1024));
        if (info?.type === 'image/jpeg' && !info.width && st.size > 16 * 1024) info = imageInfo(head(512 * 1024)) || info;
      } finally { fs.closeSync(fd); }
    } catch {}
    infoOfFile.set(src.path, { stamp, info });
    if (infoOfFile.size > 4000) infoOfFile.delete(infoOfFile.keys().next().value);
    return info;
  }
  return null;
}

/** A picture's reference for a chat item, or null when it can't be shown (a file that's gone, say). */
export function imageRef(src, chatId, itemId, n) {
  const info = sourceInfo(src);
  if (!info) return null;
  const width = src.width || info.width, height = src.height || info.height;
  return { url: imageUrl(chatId, itemId, n), ...(width > 0 && height > 0 ? { width, height } : {}) };
}

/** References for some of an item's sources (`pick` chooses which), numbered by their place in the whole list. */
export function imageRefs(sources, chatId, itemId, pick = () => true) {
  const out = [];
  sources.forEach((s, n) => { if (pick(s)) { const r = imageRef(s, chatId, itemId, n); if (r) out.push(r); } });
  return out;
}

const MAX_FILE = 64 * 1024 * 1024;
/** A picture's bytes and type, or null if it's gone or isn't a picture. `file` says it was read from disk. */
export async function readImage(src) {
  if (!src) return null;
  if (src.b64 != null) {
    const buf = Buffer.from(src.b64, 'base64');
    const info = imageInfo(buf);
    return info ? { buf, type: info.type } : null;
  }
  if (src.path) {
    let st;
    try { st = await fsp.stat(src.path); } catch { return null; }
    if (!st.isFile() || st.size > MAX_FILE) return null;
    const buf = await fsp.readFile(src.path).catch(() => null);
    const info = buf && imageInfo(buf);
    return info ? { buf, type: info.type, file: { size: st.size, mtimeMs: st.mtimeMs } } : null;
  }
  return null;
}

// ---------- Claude Code ----------

/**
 * Every picture in a Claude transcript message, in order: the ones you attached (owner 'user') and the ones
 * a tool returned (owner = the tool use id): Read on an image file, browser and computer-use screenshots,
 * any MCP tool's images.
 */
export function claudeImages(m) {
  const out = [];
  const content = m?.message?.content;
  if (!Array.isArray(content)) return out;
  const add = (owner, block) => {
    const s = block?.source;
    if (s?.type === 'base64' && typeof s.data === 'string') out.push({ owner, b64: s.data, type: s.media_type || null, key: block });
  };
  for (const c of content) {
    if (c?.type === 'image') add('user', c);
    else if (c?.type === 'tool_result' && Array.isArray(c.content)) for (const x of c.content) if (x?.type === 'image') add(c.tool_use_id, x);
  }
  return out;
}

// ---------- Codex and Forge ----------

/**
 * Every picture in a Codex or Forge thread item, in order. `made` marks pictures a model made (shown full width
 * as part of the reply); the rest are what it looked at or what you attached.
 * - userMessage: your attached pictures (a file on this Mac, or a data URL)
 * - imageView: an image file it looked at
 * - imageGeneration: the picture it made (saved to a file; the item also holds it as base64)
 * - mcpToolCall: images in the result (MCP's { type: 'image', data, mimeType }), and Forge's picture tool,
 *   which lists what it made in structuredContent.images [{ path, width, height }]
 * - dynamicToolCall: { type: 'inputImage', imageUrl } outputs
 */
export function codexImages(it) {
  const out = [];
  if (!it) return out;
  const fromUrl = (url, key) => {
    if (typeof url !== 'string' || !url.startsWith('data:')) return;
    const d = splitDataUrl(url);
    out.push({ b64: d.b64, type: d.type, key });
  };
  switch (it.type) {
    case 'userMessage':
      for (const c of it.content || []) {
        if (c?.type === 'localImage' && c.path) out.push({ path: c.path });
        else if (c?.type === 'image') fromUrl(c.url, c);
      }
      break;
    case 'imageView':
      if (it.path) out.push({ path: it.path });
      break;
    case 'imageGeneration':
      if (it.savedPath && fs.existsSync(it.savedPath)) out.push({ path: it.savedPath, made: true });
      else if (typeof it.result === 'string' && it.result.length > 100) { const d = splitDataUrl(it.result); out.push({ b64: d.b64, type: d.type, key: it, made: true }); }
      break;
    case 'mcpToolCall':
      for (const c of it.result?.content || []) if (c?.type === 'image' && typeof c.data === 'string') out.push({ b64: c.data, type: c.mimeType || null, key: c });
      for (const p of it.result?.structuredContent?.images || []) {
        if (p && typeof p.path === 'string') out.push({ path: p.path, made: true, width: Number(p.width) || undefined, height: Number(p.height) || undefined });
      }
      break;
    case 'dynamicToolCall':
      for (const c of it.contentItems || []) if (c?.type === 'inputImage') fromUrl(c.imageUrl, c);
      break;
    default: break;
  }
  return out;
}
