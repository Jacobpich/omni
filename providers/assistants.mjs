// Assistants: one place for every assistant the user has, kept on the Mac in ~/.claude-remote/assistants.json.
//  - "link" assistants live in someone else's app or site (Codex Dots on chatgpt.com, Claude Duet on claude.ai):
//    Omni opens them.
//  - "chat" assistants have an OpenAI-compatible endpoint (the Mac's local Qwen, a friend's local-AI harness…):
//    Omni chats with them through the Mac, so endpoints that only listen on the Mac or the tailnet work too.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const DEFAULTS = [
  { id: 'dots', name: 'Dots', by: 'Codex · ChatGPT', kind: 'link', url: 'https://chatgpt.com/dots', icon: 'codex',
    note: 'Opens inside Omni.' },
  { id: 'duet', name: 'Claude Duet', by: 'Claude', kind: 'link', url: 'https://claude.ai/duet', icon: 'claude',
    note: 'Opens inside Omni.' },
  { id: 'muse', name: 'Muse', by: 'Meta', kind: 'link', url: 'https://muse.ai' },
  // Local models are added per Mac (Omni Connect › AI tools › Local models): each Mac runs its own.
];

export class Assistants {
  constructor({ dataDir }) {
    this.file = path.join(dataDir, 'assistants.json');
    this.histDir = path.join(dataDir, 'assistants');
    fs.mkdirSync(this.histDir, { recursive: true });
    const saved = readJSON(this.file, null);
    this.list = saved?.list || DEFAULTS.map(a => ({ ...a }));
    if (!saved) this.save();
    this.health = new Map();   // id -> { ok, at, error }
  }

  save() { writeJSON(this.file, { list: this.list }); }
  get(id) { return this.list.find(a => a.id === id) || null; }

  /// The list the phone shows; keys never leave the Mac.
  async summary() {
    await Promise.all(this.list.filter(a => a.kind === 'chat').map(a => this.check(a)));
    return this.list.map(a => {
      const { key, ...rest } = a;
      const h = this.health.get(a.id);
      return { ...rest, hasKey: !!key, status: a.kind === 'chat' ? (h?.ok ? 'ready' : 'offline') : null, error: h?.ok ? null : h?.error || null, models: h?.models || undefined };
    });
  }

  /// Is a chat endpoint answering? Cached for 30 s.
  async check(a) {
    const h = this.health.get(a.id);
    if (h && Date.now() - h.at < 30_000) return h;
    let r;
    try {
      const res = await fetch(trim(a.base) + '/models', { headers: auth(a), signal: AbortSignal.timeout(2500) });
      let models = [];
      if (res.ok) { try { models = ((await res.json())?.data || []).map(m => m.id).filter(Boolean).slice(0, 50); } catch {} }
      r = { ok: res.ok, at: Date.now(), error: res.ok ? null : `Answered ${res.status}`, models };
    } catch (e) { r = { ok: false, at: Date.now(), error: "Can't reach it from the Mac" }; }
    this.health.set(a.id, r);
    return r;
  }

  upsert(b) {
    const name = String(b.name || '').trim().slice(0, 60);
    const kind = b.kind === 'chat' ? 'chat' : 'link';
    if (!name) throw new Error('Give it a name');
    if (kind === 'link' && !/^[a-z][\w+.-]*:\/\//i.test(String(b.url || ''))) throw new Error('Enter the link it opens (https://… or an app link)');
    if (kind === 'chat' && !/^https?:\/\//i.test(String(b.base || ''))) throw new Error('Enter the endpoint address, like http://127.0.0.1:8090/v1');
    let a = b.id ? this.get(String(b.id)) : null;
    if (!a) { a = { id: slug(name) }; this.list.push(a); }
    Object.assign(a, {
      name, kind, by: String(b.by || '').trim().slice(0, 60) || undefined,
      url: kind === 'link' ? String(b.url).trim() : undefined,
      base: kind === 'chat' ? trim(String(b.base).trim()) : undefined,
      model: kind === 'chat' ? (String(b.model || '').trim() || undefined) : undefined,
      system: kind === 'chat' ? (String(b.system || '').trim() || undefined) : undefined,
      icon: (/^(codex|claude|opencode|local)$/.test(String(b.icon || '')) ? b.icon : a.icon) || (kind === 'chat' ? 'local' : undefined),
    });
    if (typeof b.key === 'string' && b.key) a.key = b.key.trim();
    if (b.key === null) delete a.key;
    for (const k of Object.keys(a)) if (a[k] === undefined) delete a[k];
    this.health.delete(a.id);
    this.save();
    return a.id;
  }

  /// The phone's order (press and hold to move); ids it doesn't mention keep their place at the end.
  reorder(ids) {
    const want = (Array.isArray(ids) ? ids : []).map(String);
    const byId = new Map(this.list.map(a => [a.id, a]));
    const next = want.map(id => byId.get(id)).filter(Boolean);
    for (const a of this.list) if (!next.includes(a)) next.push(a);
    this.list = next;
    this.save();
  }

  remove(id) {
    this.list = this.list.filter(a => a.id !== id);
    this.save();
    try { fs.unlinkSync(this.histPath(id)); } catch {}
  }

  histPath(id) { return path.join(this.histDir, id.replace(/[^\w-]/g, '_') + '.json'); }
  history(id) { return readJSON(this.histPath(id), { messages: [] }).messages; }
  reset(id) { writeJSON(this.histPath(id), { messages: [] }); }

  /// Sends one message and streams the reply to `res` as newline-separated JSON: {"d":"text"} … {"done":true}.
  async chat(id, text, res) {
    const a = this.get(id);
    if (!a || a.kind !== 'chat') throw new Error('Not a chat assistant');
    const messages = this.history(id);
    messages.push({ role: 'user', content: String(text), at: Date.now() });
    writeJSON(this.histPath(id), { messages });
    res.writeHead(200, { 'content-type': 'application/x-ndjson', 'cache-control': 'no-store', 'x-accel-buffering': 'no' });
    const send = (o) => res.write(JSON.stringify(o) + '\n');
    const convo = [
      ...(a.system ? [{ role: 'system', content: a.system }] : []),
      ...messages.slice(-40).map(m => ({ role: m.role, content: m.content })),
    ];
    let reply = '';
    const ctl = new AbortController();
    res.on('close', () => ctl.abort());
    try {
      const r = await fetch(trim(a.base) + '/chat/completions', {
        method: 'POST', signal: ctl.signal,
        headers: { 'content-type': 'application/json', ...auth(a) },
        body: JSON.stringify({ model: a.model || undefined, messages: convo, stream: true }),
      });
      if (!r.ok) throw new Error(`The assistant answered ${r.status}: ${(await r.text()).slice(0, 200)}`);
      const dec = new TextDecoder();
      let buf = '';
      for await (const chunk of r.body) {
        buf += dec.decode(chunk, { stream: true });
        let i;
        while ((i = buf.indexOf('\n')) >= 0) {
          const line = buf.slice(0, i).trim(); buf = buf.slice(i + 1);
          if (!line.startsWith('data:')) continue;
          const data = line.slice(5).trim();
          if (data === '[DONE]') continue;
          try {
            const d = JSON.parse(data).choices?.[0]?.delta?.content;
            if (d) { reply += d; send({ d }); }
          } catch {}
        }
      }
    } catch (e) {
      if (!reply) send({ error: e.name === 'AbortError' ? 'Stopped' : (e.message || "Couldn't reach the assistant") });
    }
    if (reply) {
      messages.push({ role: 'assistant', content: reply, at: Date.now() });
      writeJSON(this.histPath(id), { messages });
    }
    send({ done: true });
    res.end();
  }
}

const trim = (u) => String(u || '').replace(/\/+$/, '');
const auth = (a) => (a.key ? { authorization: `Bearer ${a.key}` } : {});
function slug(name) { return (name.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '') || 'assistant') + '-' + crypto.randomBytes(2).toString('hex'); }
function readJSON(f, fb) { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return fb; } }
function writeJSON(f, v) { try { fs.writeFileSync(f + '.tmp', JSON.stringify(v, null, 1)); fs.renameSync(f + '.tmp', f); } catch {} }
