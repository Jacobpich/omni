// Assistants: one place for every assistant the user has, kept on the Mac in ~/.claude-remote/assistants.json.
//  - "link" assistants live in someone else's app or site (Codex Dots on chatgpt.com, Claude Duet on claude.ai):
//    Omni opens them.
//  - "chat" assistants have an OpenAI-compatible endpoint (the Mac's local Qwen, a friend's local-AI harness…):
//    Omni chats with them through the Mac, so endpoints that only listen on the Mac or the tailnet work too.
//  - "aster" is Forge's assistant (Forge's voice line, forge-voice): one ongoing conversation kept on the Mac,
//    reached on its settings port (8795) with Forge's pairing token, wherever the voice line listens (see
//    ForgeVoiceLine in voice.mjs). It's added by itself on a Mac with Forge, and can be called from the phone.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { ForgeVoiceLine } from './voice.mjs';
const ASTER = { id: 'aster', name: 'Aster', by: 'Forge · on your Mac', kind: 'aster', icon: 'aster' };

const DEFAULTS = [
  { id: 'dots', name: 'Dots', by: 'Codex · ChatGPT', kind: 'link', url: 'https://chatgpt.com/dots', icon: 'codex',
    note: 'Opens inside Omni.' },
  { id: 'duet', name: 'Claude Duet', by: 'Claude', kind: 'link', url: 'https://claude.ai/duet', icon: 'claude',
    note: 'Opens inside Omni.' },
  { id: 'muse', name: 'Muse', by: 'Meta', kind: 'link', url: 'https://muse.ai' },
  // Local models are added per Mac (Omni Connect › AI tools › Local models): each Mac runs its own.
];

export class Assistants {
  /// `voiceLine`: finds Forge's voice line, shared with calls (server.mjs makes one for both).
  constructor({ dataDir, voiceLine }) {
    this.voice = voiceLine || new ForgeVoiceLine();
    this.file = path.join(dataDir, 'assistants.json');
    this.histDir = path.join(dataDir, 'assistants');
    fs.mkdirSync(this.histDir, { recursive: true });
    const saved = readJSON(this.file, null);
    this.list = saved?.list || DEFAULTS.map(a => ({ ...a }));
    this.dropped = saved?.dropped || [];   // built-in assistants the user removed, so they aren't added back
    // Aster joins the list by herself on a Mac with Forge (unless she was removed).
    if (!this.list.some(a => a.kind === 'aster') && !this.dropped.includes('aster') && this.voice.token()) this.list.unshift({ ...ASTER });
    if (!saved || !saved.list?.some(a => a.kind === 'aster')) this.save();
    this.health = new Map();   // id -> { ok, at, error }
    this.answers = new Map();  // id -> the reply being written: { ctl, reply, drop }
  }

  save() { writeJSON(this.file, { list: this.list, ...(this.dropped.length ? { dropped: this.dropped } : {}) }); }
  get(id) { return this.list.find(a => a.id === id) || null; }

  /// The list the phone shows; keys never leave the Mac.
  async summary() {
    const live = (a) => a.kind === 'chat' || a.kind === 'aster';
    await Promise.all(this.list.filter(live).map(a => this.check(a)));
    return this.list.map(a => {
      const { key, ...rest } = a;
      const h = this.health.get(a.id);
      return {
        ...rest, hasKey: !!key, status: live(a) ? (h?.ok ? 'ready' : 'offline') : null, error: h?.ok ? null : h?.error || null, models: h?.models || undefined,
        // Aster can be called (through /api/voice/forge) while her voice line answers.
        voice: a.kind === 'aster' && h?.ok ? true : undefined,
      };
    });
  }

  /// Is a chat endpoint answering? Cached for 30 s (Aster's voice line keeps its own, shorter when it's down).
  async check(a) {
    let r;
    if (a.kind === 'aster') {
      const e = await this.voice.find();
      r = { ok: !!e, at: Date.now(), error: e ? null : this.voice.problemText() };
      this.health.set(a.id, r);
      return r;
    }
    const h = this.health.get(a.id);
    if (h && Date.now() - h.at < 30_000) return h;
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
    const mine = b.id ? this.get(String(b.id)) : null;
    if (mine?.kind === 'aster') {
      // Aster's address and token come from Forge; only her name and subtitle can change.
      if (!name) throw new Error('Give it a name');
      mine.name = name;
      mine.by = String(b.by || '').trim().slice(0, 60) || undefined;
      if (mine.by === undefined) delete mine.by;
      this.save();
      return mine.id;
    }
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
      icon: (/^(codex|claude|forge|local)$/.test(String(b.icon || '')) ? b.icon : a.icon) || (kind === 'chat' ? 'local' : undefined),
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
    const now = this.answers.get(id);
    if (now) { now.drop = true; now.ctl.abort(); }
    if (this.get(id)?.kind === 'aster' && !this.dropped.includes('aster')) this.dropped.push('aster');
    this.list = this.list.filter(a => a.id !== id);
    this.save();
    try { fs.unlinkSync(this.histPath(id)); } catch {}
  }

  histPath(id) { return path.join(this.histDir, id.replace(/[^\w-]/g, '_') + '.json'); }
  async history(id) {
    if (this.get(id)?.kind === 'aster') return this.asterHistory();
    return readJSON(this.histPath(id), { messages: [] }).messages;
  }
  /// Aster keeps one conversation (texts, calls and jobs) on the Mac; Omni shows it as it is, so the phone,
  /// the Mac's Forge app and Forge's iPhone app all agree. "New conversation" doesn't apply to her.
  reset(id) {
    if (this.get(id)?.kind === 'aster') return;
    const now = this.answers.get(id);
    if (now) { now.drop = true; now.ctl.abort(); }
    writeJSON(this.histPath(id), { messages: [] });
  }
  /// What a chat assistant has written so far of the reply it's on ('' before its first word), or null.
  answering(id) { return this.answers.get(id)?.reply ?? null; }
  /// Stops the reply being written; what's there so far is kept.
  stop(id) {
    if (this.get(id)?.kind === 'aster') return this.asterStop();
    const now = this.answers.get(id);
    now?.ctl.abort();
    return !!now;
  }

  /// Aster's voice line, or an error saying why she can't be reached.
  async aster() {
    const e = await this.voice.find();
    if (!e) throw new Error(this.voice.problemText());
    return e;
  }

  async asterHistory() {
    const e = await this.aster();
    let r;
    try { r = await fetch(e.base + '/conversation?limit=80', { headers: { authorization: `Bearer ${e.token}` }, signal: AbortSignal.timeout(8000) }); }
    catch { this.voice.lost(); throw new Error("Aster's voice line isn't running on the Mac"); }
    if (!r.ok) { if (r.status === 401) this.voice.lost(); throw new Error(`Aster answered ${r.status}`); }
    const page = await r.json();
    return (page.messages || []).map(asterToMessage).filter(m => m.content);
  }

  /// Sends a text to Aster and streams her answer in the same shape as chat() below.
  async asterChat(text, res) {
    const e = await this.aster();
    res.writeHead(200, { 'content-type': 'application/x-ndjson', 'cache-control': 'no-store', 'x-accel-buffering': 'no' });
    const send = (o) => { if (!res.writableEnded) res.write(JSON.stringify(o) + '\n'); };
    let reply = '';
    try {
      // Her answer goes on (and is kept on the Mac) even if the phone goes away, so closing doesn't stop it;
      // the Stop button does, through /stop.
      const r = await fetch(e.base + '/conversation/messages', {
        method: 'POST',
        headers: { 'content-type': 'application/json', authorization: `Bearer ${e.token}` },
        body: JSON.stringify({ text, id: crypto.randomUUID() }),
      });
      if (!r.ok) throw new Error(r.status === 503 ? "Aster can't take texts right now" : `Aster answered ${r.status}: ${(await r.text()).slice(0, 200)}`);
      const dec = new TextDecoder();
      let buf = '';
      for await (const chunk of r.body) {
        buf += dec.decode(chunk, { stream: true });
        let i;
        while ((i = buf.indexOf('\n')) >= 0) {
          const line = buf.slice(0, i).trim(); buf = buf.slice(i + 1);
          if (!line) continue;
          let ev; try { ev = JSON.parse(line); } catch { continue; }
          if (ev.type === 'delta' && ev.text) { reply += ev.text; send({ d: ev.text }); }
          else if (ev.type === 'tool' && ev.tool) send({ step: ev.tool.title, state: ev.tool.state });
          else if (ev.type === 'done' && ev.message) {
            const final = asterToMessage(ev.message).content;
            if (final && final !== reply) { send(final.startsWith(reply) ? { d: final.slice(reply.length) } : { replace: final }); reply = final; }
          } else if (ev.type === 'failed') send({ error: ev.error || 'Aster had a problem' });
        }
      }
    } catch (err) {
      if (err.message === 'fetch failed') this.voice.lost();
      send({ error: err.message === 'fetch failed' ? "Aster's voice line isn't running on the Mac" : (err.message || "Couldn't reach Aster") });
    }
    send({ done: true });
    res.end();
  }

  async asterStop() {
    const e = await this.voice.find();
    if (!e) return false;
    try {
      const r = await fetch(e.base + '/conversation/stop', { method: 'POST', headers: { authorization: `Bearer ${e.token}` }, signal: AbortSignal.timeout(5000) });
      return !!(await r.json()).stopped;
    } catch { return false; }
  }

  /// Sends one message and streams the reply to `res` as newline-separated JSON: {"d":"text"} … {"done":true}.
  async chat(id, text, res) {
    const a = this.get(id);
    if (a?.kind === 'aster') return this.asterChat(text, res);
    if (!a || a.kind !== 'chat') throw new Error('Not a chat assistant');
    if (this.answers.has(id)) throw new Error(`${a.name} is still answering your last message`);
    const messages = await this.history(id);
    messages.push({ role: 'user', content: String(text), at: Date.now() });
    writeJSON(this.histPath(id), { messages });
    res.writeHead(200, { 'content-type': 'application/x-ndjson', 'cache-control': 'no-store', 'x-accel-buffering': 'no' });
    const send = (o) => { if (!res.destroyed && !res.writableEnded) res.write(JSON.stringify(o) + '\n'); };
    const convo = [
      ...(a.system ? [{ role: 'system', content: a.system }] : []),
      ...messages.slice(-40).map(m => ({ role: m.role, content: m.content })),
    ];
    // Leaving the page doesn't cut the reply off, as in a chat: it finishes here and is there when you come back.
    const ctl = new AbortController();
    const now = { ctl, reply: '', drop: false };
    this.answers.set(id, now);
    res.on('error', () => {});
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
            if (d) { now.reply += d; send({ d }); }
          } catch {}
        }
      }
    } catch (e) {
      if (!now.reply && !now.drop) send({ error: e.name === 'AbortError' ? 'Stopped' : (e.message || "Couldn't reach the assistant") });
    }
    this.answers.delete(id);
    if (now.reply && !now.drop) {
      messages.push({ role: 'assistant', content: now.reply, at: Date.now() });
      writeJSON(this.histPath(id), { messages });
    }
    send({ done: true });
    res.end();
  }
}

/// One of Aster's messages as a chat line: texts as they are, a call as its transcript, a job as what it did.
/// `content` is that line as text, which every Omni app shows. Next to it each message says what it is, so newer
/// apps can show it as Forge's own apps do:
///  - `id`: forge-voice's id for it; `kind`: "text", "call" or "job".
///  - A call: `call` = { id, start, end, seconds, title, turns: [{ speaker: "you" | "aster", text }], tools }.
///    `start` and `end` are ms since 1970; `end` and `seconds` are null while the call is going.
///  - Her texts and jobs: `tools`, the steps she took for it, when she took any.
///  Tool steps are { id, title, detail?, state: running | done | failed | needsYes, source: aster | job }.
export function asterToMessage(m) {
  const role = m.from === 'owner' ? 'user' : 'assistant';
  const at = Date.parse(m.date) || undefined;
  const id = m.id ? String(m.id) : undefined;
  const tools = asterTools(m.tools);
  let content = String(m.text || '');
  if (m.kind === 'call' && m.call) {
    const call = asterCall(m, id, at, tools);
    const lines = call.turns.map(t => `**${t.speaker === 'you' ? 'You' : 'Aster'}:** ${t.text}`);
    content = [`📞 **${call.title}**`, ...lines].join('\n');
    return { role: 'assistant', content, at, id, kind: 'call', call };
  }
  if (m.kind === 'job' && m.job) {
    const state = { running: 'working', done: 'done', failed: "didn't finish", stopped: 'stopped' }[m.job.state] || m.job.state;
    content = `⚙️ **Job** (${state}${m.job.needsOwner ? ', waiting for your yes' : ''}): ${m.job.task}` + (m.job.progress ? `\n${m.job.progress}` : '') + (content ? `\n${content}` : '');
    return { role: 'assistant', content, at, id, kind: 'job', ...(tools.length ? { tools } : {}) };
  }
  return { role, content, at, id, kind: 'text', ...(tools.length && role === 'assistant' ? { tools } : {}) };
}

/// A call as Forge keeps it ({ ended, lines: [{ from, text }] } on a message dated when it started), as the phone shows it.
function asterCall(m, id, start, tools) {
  const end = Date.parse(m.call.ended) || null;
  const seconds = end ? Math.max(0, (end - (start || end)) / 1000) : null;
  const turns = (Array.isArray(m.call.lines) ? m.call.lines : [])
    .map(l => ({ speaker: l?.from === 'owner' ? 'you' : 'aster', text: String(l?.text ?? '').trim() }))
    .filter(t => t.text);
  return { id: id ?? null, start: start ?? null, end, seconds, title: callTitle(seconds), turns, tools };
}

/// As Forge's own apps title a call: "Call · 4 min", or "Call · now" while it's going.
function callTitle(seconds) {
  if (seconds == null) return 'Call · now';
  if (seconds < 60) return `Call · ${Math.max(1, Math.round(seconds))} sec`;
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) return `Call · ${minutes} min`;
  return `Call · ${Math.floor(minutes / 60)} hr` + (minutes % 60 ? ` ${minutes % 60} min` : '');
}

const TOOL_STATES = new Set(['running', 'done', 'failed', 'needsYes']);
/// The steps she took, in the states the phone knows; a step a newer forge-voice describes otherwise is left out.
function asterTools(list) {
  if (!Array.isArray(list)) return [];
  return list.map((t, i) => t && t.title && TOOL_STATES.has(t.state) ? {
    id: String(t.id || `step-${i}`), title: String(t.title),
    ...(t.detail ? { detail: String(t.detail) } : {}),
    state: t.state, source: t.source === 'job' ? 'job' : 'aster',
  } : null).filter(Boolean);
}

const trim = (u) => String(u || '').replace(/\/+$/, '');
const auth = (a) => (a.key ? { authorization: `Bearer ${a.key}` } : {});
function slug(name) { return (name.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '') || 'assistant') + '-' + crypto.randomBytes(2).toString('hex'); }
function readJSON(f, fb) { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return fb; } }
function writeJSON(f, v) { try { fs.writeFileSync(f + '.tmp', JSON.stringify(v, null, 1)); fs.renameSync(f + '.tmp', f); } catch {} }
