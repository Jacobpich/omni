// OpenCode provider. OpenCode runs one background server per Mac ("opencode serve --service"),
// which the OpenCode app and terminal UI also use. Claude Remote talks to that same server, so
// chats are shared live: what you send from the phone shows up in the OpenCode window right away.
import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { Feed, clip, genericToolSummary, HttpError, HOME, sleep } from './common.mjs';

const SERVICE_FILE = path.join(HOME, '.local/state/opencode/service.json');
const CLI_CANDIDATES = ['/Applications/OpenCode.app/Contents/Resources/opencode-cli', path.join(HOME, '.opencode/bin/opencode'), '/opt/homebrew/bin/opencode', '/usr/local/bin/opencode'];
const PREFIX = 'opencode:';

export class OpenCodeProvider {
  constructor(ctx) {
    this.ctx = ctx;
    this.id = 'opencode';
    this.name = 'OpenCode';
    this.svc = null;
    this.available = false;
    this.error = null;
    this.sessions = new Map();   // sid -> Session.Info
    this.listAt = 0;
    this.active = new Set();     // sids executing right now
    this.cache = new Map();      // sid -> { msgs: Map, items, loaded }
    this.feeds = new Map();      // sid -> { feed, count }
    this.partials = new Map();   // sid -> { key, text, timer }
    this.refreshTimers = new Map();
    this.approvalByRequest = new Map(); // permission/form id -> approval id
    this.lastStart = 0;
    this.cli = CLI_CANDIDATES.find((p) => fs.existsSync(p)) || null;
    this.runEvents();
  }

  // ---------- connection ----------
  readService() {
    try { const s = JSON.parse(fs.readFileSync(SERVICE_FILE, 'utf8')); if (s.url && s.password) return s; } catch {}
    return null;
  }
  async ensureService() {
    this.svc = this.readService();
    if (this.svc && await this.ping()) return true;
    // Not running (the OpenCode app normally starts it). Start it ourselves, at most every 2 minutes.
    if (this.cli && Date.now() - this.lastStart > 120000) {
      this.lastStart = Date.now();
      try { spawn(this.cli, ['service', 'start'], { detached: true, stdio: 'ignore', env: this.ctx.childEnv() }).unref(); } catch {}
      for (let i = 0; i < 20; i++) {
        await sleep(500);
        this.svc = this.readService();
        if (this.svc && await this.ping()) return true;
      }
    }
    this.error = this.cli ? 'OpenCode\'s background server isn\'t running.' : 'OpenCode isn\'t installed on this Mac.';
    return false;
  }
  async ping() {
    try { const r = await fetch(this.svc.url + '/api/info', { signal: AbortSignal.timeout(3000), headers: this.headers() }); return r.ok; } catch { return false; }
  }
  headers(extra = {}) {
    return { authorization: 'Basic ' + Buffer.from('opencode:' + this.svc.password).toString('base64'), ...extra };
  }
  async req(method, p, body, { timeout = 20000 } = {}) {
    for (let attempt = 0; attempt < 2; attempt++) {
      if (!this.svc) { if (!(await this.ensureService())) throw new HttpError(503, { error: 'unavailable', message: this.error }); }
      try {
        const r = await fetch(this.svc.url + p, {
          method, headers: this.headers(body ? { 'content-type': 'application/json' } : {}),
          body: body ? JSON.stringify(body) : undefined, signal: AbortSignal.timeout(timeout),
        });
        const text = await r.text();
        let data = null; try { data = text ? JSON.parse(text) : null; } catch { data = { text }; }
        if (!r.ok) throw new HttpError(r.status >= 500 ? 502 : r.status, { error: 'opencode', message: data?.message || data?.error?.message || data?.text || `OpenCode said ${r.status}` });
        return data;
      } catch (e) {
        if (e instanceof HttpError) throw e;
        // Port or password change when the service restarts: re-read it once.
        this.svc = null;
        if (attempt === 1) throw new HttpError(503, { error: 'unavailable', message: 'Can\'t reach OpenCode on the Mac.' });
      }
    }
  }

  async runEvents() {
    let delay = 1000;
    for (;;) {
      try {
        if (!this.svc && !(await this.ensureService())) throw new Error(this.error);
        const r = await fetch(this.svc.url + '/api/event', { headers: this.headers({ accept: 'text/event-stream' }) });
        if (!r.ok) throw new Error('events ' + r.status);
        this.available = true; this.error = null; delay = 1000;
        this.resync();
        const dec = new TextDecoder();
        let buf = '';
        for await (const chunk of r.body) {
          buf += dec.decode(chunk, { stream: true });
          let i;
          while ((i = buf.indexOf('\n\n')) >= 0) {
            const raw = buf.slice(0, i); buf = buf.slice(i + 2);
            const data = raw.split('\n').filter((l) => l.startsWith('data:')).map((l) => l.slice(5).trimStart()).join('\n');
            if (!data) continue;
            try { this.onEvent(JSON.parse(data)); } catch (e) { console.error('opencode event', e.message); }
          }
        }
        throw new Error('event stream ended');
      } catch (e) {
        if (this.available) console.log('OpenCode events disconnected:', e.message);
        this.available = false;
        this.svc = null;
        this.ctx.invalidate();
        await sleep(delay);
        delay = Math.min(delay * 2, 15000);
      }
    }
  }

  // After (re)connecting: pick up running chats and anything already waiting for an answer.
  async resync() {
    this.listAt = 0;
    try {
      const a = await this.req('GET', '/api/session/active');
      this.active = new Set(Object.keys(a?.data || {}));
    } catch {}
    try {
      const p = await this.req('GET', '/api/permission/request');
      for (const r of p?.data || []) this.addPermission(r);
    } catch {}
    try {
      const f = await this.req('GET', '/api/form');
      for (const r of f?.data || []) this.addForm(r);
    } catch {}
    for (const sid of this.feeds.keys()) this.scheduleRefresh(sid, 0);
    this.ctx.invalidate();
  }

  onEvent(ev) {
    const d = ev.data || {};
    const sid = d.sessionID;
    const t = ev.type;
    switch (t) {
      case 'session.created': case 'session.renamed': case 'session.archived': case 'session.unarchived':
      case 'session.deleted': case 'session.moved': case 'session.forked': case 'session.agent.selected':
      case 'session.model.selected': case 'session.metadata.updated':
        this.listAt = 0; this.ctx.invalidate();
        if (sid && this.feeds.has(sid)) this.scheduleRefresh(sid);
        return;
      case 'session.execution.started':
        this.active.add(sid);
        this.ctx.emit('state', { id: PREFIX + sid, state: 'running' }, PREFIX + sid);
        this.listAt = 0; this.ctx.invalidate();
        return;
      case 'session.execution.succeeded': case 'session.execution.failed': case 'session.execution.interrupted': case 'session.idle':
        if (!this.active.has(sid) && t === 'session.idle') return;
        this.active.delete(sid);
        this.clearPartial(sid);
        this.ctx.emit('state', { id: PREFIX + sid, state: 'idle' }, PREFIX + sid);
        if (t === 'session.execution.failed') this.ctx.emit('result', { id: PREFIX + sid, isError: true, text: d.error?.message || 'The run failed.' }, PREFIX + sid);
        this.scheduleRefresh(sid, 50);
        this.listAt = 0; this.ctx.invalidate();
        return;
      case 'session.text.delta':
        this.addPartial(sid, `${d.assistantMessageID}:${d.ordinal}`, d.delta);
        return;
      case 'session.text.ended':
        this.scheduleRefresh(sid, 30);
        return;
      case 'permission.asked': this.addPermission(d); return;
      case 'permission.replied': this.finish(d.id || d.requestID); return;
      case 'form.created': this.addForm(d.form || d.info || d); return;
      case 'form.replied': case 'form.cancelled': this.finish(d.id || d.formID || d.form?.id); return;
      default:
        if (sid && (t.startsWith('session.') || t.startsWith('shell.'))) {
          if (/\.delta$/.test(t)) return; // reasoning/tool-input streaming: nothing to show yet
          this.scheduleRefresh(sid);
        }
    }
  }

  // ---------- streaming text ----------
  addPartial(sid, key, delta) {
    let p = this.partials.get(sid);
    if (!p || p.key !== key) { p = { key, text: '', timer: null }; this.partials.set(sid, p); }
    p.text += delta || '';
    if (!p.timer) p.timer = setTimeout(() => {
      p.timer = null;
      if (this.partials.get(sid) === p) this.ctx.emit('partial', { id: PREFIX + sid, text: p.text }, PREFIX + sid);
    }, 120);
  }
  clearPartial(sid) {
    const p = this.partials.get(sid);
    if (!p) return;
    clearTimeout(p.timer);
    this.partials.delete(sid);
    this.ctx.emit('partial', { id: PREFIX + sid, text: '' }, PREFIX + sid);
  }

  // ---------- approvals ----------
  addPermission(r) {
    if (!r?.id || this.approvalByRequest.has(r.id)) return;
    const sid = r.sessionID;
    const meta = r.metadata || {};
    const what = r.action || 'tool';
    const lines = [];
    if (r.message) lines.push(r.message);
    const detail = genericToolSummary(what, meta.input || meta);
    if (detail && detail !== '{}') lines.push(detail);
    if (r.resources?.length && !(r.resources.length === 1 && r.resources[0] === '*')) lines.push(r.resources.join('\n'));
    const payload = {
      sessionId: PREFIX + sid, provider: 'opencode', tool: what, input: meta,
      title: `OpenCode wants to use ${what}`, summary: clip(lines.join('\n\n'), 4000), canAlways: true,
    };
    const id = this.ctx.addApproval(payload, async (b) => {
      const decision = b.decision === 'deny' ? 'reject' : b.decision === 'always' ? 'always' : 'once';
      await this.req('POST', `/api/session/${sid}/permission/${r.id}/reply`, { decision, ...(b.message ? { message: b.message } : {}) });
      this.finish(r.id);
    });
    this.approvalByRequest.set(r.id, id);
    this.ctx.emit('state', { id: PREFIX + sid, state: 'needs_you' }, PREFIX + sid);
    this.ctx.invalidate();
  }

  addForm(f) {
    if (!f?.id || this.approvalByRequest.has(f.id)) return;
    const sid = f.sessionID;
    const fields = (f.fields || []).filter((x) => !x.hidden && x.type !== 'external');
    const questions = fields.map((x) => ({
      question: x.title || x.description || x.key, header: x.key, multiSelect: x.type === 'multiselect',
      options: x.type === 'boolean' ? [{ label: 'Yes' }, { label: 'No' }] : (x.options || []).map((o) => ({ label: o.label, description: o.description || '' })),
    }));
    const payload = { sessionId: PREFIX + sid, provider: 'opencode', tool: 'AskUserQuestion', title: f.title || 'OpenCode has a question', input: { questions } };
    const id = this.ctx.addApproval(payload, async (b) => {
      if (b.decision === 'deny') {
        await this.req('DELETE', `/api/session/${sid}/form/${f.id}`).catch(() => {});
      } else {
        const answer = {};
        fields.forEach((x, i) => {
          const raw = String(b.answers?.[questions[i].question] ?? '').trim();
          if (!raw || raw === '[No preference]') { if (x.default != null) answer[x.key] = x.default; return; }
          const toValue = (label) => (x.options || []).find((o) => o.label === label)?.value ?? label;
          if (x.type === 'boolean') answer[x.key] = /^(yes|true|y)$/i.test(raw);
          else if (x.type === 'number' || x.type === 'integer') answer[x.key] = Number(raw);
          else if (x.type === 'multiselect') answer[x.key] = raw.split(/,\s*/).map(toValue);
          else answer[x.key] = toValue(raw);
        });
        await this.req('POST', `/api/session/${sid}/form/${f.id}/reply`, { answer });
      }
      this.finish(f.id);
    });
    this.approvalByRequest.set(f.id, id);
    this.ctx.emit('state', { id: PREFIX + sid, state: 'needs_you' }, PREFIX + sid);
    this.ctx.invalidate();
  }

  finish(requestId) {
    const aid = this.approvalByRequest.get(requestId);
    if (!aid) return;
    this.approvalByRequest.delete(requestId);
    this.ctx.finishApproval(aid);
    this.ctx.invalidate();
  }
  pendingFor(sid) { return this.ctx.pendingApprovals(PREFIX + sid); }

  // ---------- chat list ----------
  async list() {
    if (Date.now() - this.listAt < 3000 && this.sessions.size) return this.summaries();
    if (!this.available && !this.svc && !(await this.ensureService())) return [];
    const [r, a] = await Promise.all([
      this.req('GET', '/api/session?limit=300&order=desc&parentID=null'),
      this.req('GET', '/api/session/active').catch(() => null),
    ]);
    this.sessions = new Map((r?.data || []).filter((s) => !s.parentID).map((s) => [s.id, s]));
    if (a?.data) this.active = new Set(Object.keys(a.data));
    this.listAt = Date.now();
    return this.summaries();
  }
  summaries() {
    return [...this.sessions.values()].map((s) => this.summary(s));
  }
  summary(s) {
    const sid = s.id;
    let live = null;
    if (this.pendingFor(sid)) live = { owner: 'shared', status: 'needs_you' };
    else if (this.active.has(sid)) live = { owner: 'shared', status: 'running' };
    return {
      id: PREFIX + sid, provider: 'opencode', title: s.title || 'New chat', cwd: s.location?.directory,
      lastActivity: s.time?.updated, createdAt: s.time?.created, archived: !!s.time?.archived, source: 'opencode',
      model: s.model ? `${s.model.providerID}/${s.model.id}` : null, permissionMode: s.agent || 'build', live,
      project: s.location?.directory ? path.basename(s.location.directory) : null,
    };
  }

  // ---------- transcripts ----------
  async load(sid) {
    let c = this.cache.get(sid);
    if (c?.loaded) return c;
    if (c?.loading) return c.loading;
    c = { msgs: new Map(), items: [], loaded: false };
    this.cache.set(sid, c);
    if (this.cache.size > 30) this.cache.delete(this.cache.keys().next().value);
    c.loading = (async () => {
      let cursor = null;
      for (let page = 0; page < 40; page++) {
        const r = await this.req('GET', `/api/session/${sid}/message?limit=200` + (cursor ? `&cursor=${encodeURIComponent(cursor)}` : '&order=desc'));
        for (const m of r?.data || []) c.msgs.set(m.id, m);
        if (!r?.cursor?.next || !(r.data || []).length) break;
        cursor = r.cursor.next;
      }
      this.rebuild(c);
      c.loaded = true;
      return c;
    })();
    try { return await c.loading; } catch (e) { this.cache.delete(sid); throw e; } finally { c.loading = null; }
  }
  rebuild(c) {
    const ms = [...c.msgs.values()].sort((a, b) => (a.time?.created || 0) - (b.time?.created || 0) || (a.id < b.id ? -1 : 1));
    c.items = normalize(ms);
  }
  scheduleRefresh(sid, ms = 200) {
    if (!this.feeds.has(sid)) { this.cache.delete(sid); return; }
    if (this.refreshTimers.has(sid)) return;
    this.refreshTimers.set(sid, setTimeout(async () => {
      this.refreshTimers.delete(sid);
      try {
        const c = this.cache.get(sid);
        if (!c?.loaded) { await this.load(sid); }
        else {
          const r = await this.req('GET', `/api/session/${sid}/message?limit=40&order=desc`);
          for (const m of r?.data || []) c.msgs.set(m.id, m);
          this.rebuild(c);
        }
        const c2 = this.cache.get(sid);
        const f = this.feeds.get(sid);
        if (c2 && f) {
          const hadText = c2.items.length && c2.items[c2.items.length - 1].kind === 'assistant';
          f.feed.update(c2.items);
          if (hadText && !this.active.has(sid)) this.clearPartial(sid);
          else if (this.partials.has(sid)) {
            // The streamed text is now part of the saved message: stop showing it twice.
            const p = this.partials.get(sid);
            const msg = c2.msgs.get(p.key.split(':')[0]);
            if (msg?.time?.completed || msg?.content?.some((x) => x.type === 'text' && x.text && x.text.length >= p.text.length)) this.clearPartial(sid);
          }
        }
      } catch (e) { console.error('opencode refresh', sid, e.message); }
    }, ms));
  }

  watch(sid) {
    const f = this.feeds.get(sid);
    if (f) { f.count++; return; }
    const entry = { feed: new Feed(PREFIX + sid, this.ctx.emit), count: 1 };
    this.feeds.set(sid, entry);
    this.load(sid).then((c) => entry.feed.update(c.items)).catch(() => {});
  }
  unwatch(sid) {
    const f = this.feeds.get(sid);
    if (!f) return;
    if (--f.count <= 0) this.feeds.delete(sid);
  }
  hello(sid) {
    const out = [];
    if (this.active.has(sid)) out.push(['state', { id: PREFIX + sid, state: this.pendingFor(sid) ? 'needs_you' : 'running' }]);
    const p = this.partials.get(sid);
    if (p?.text) out.push(['partial', { id: PREFIX + sid, text: p.text }]);
    return out;
  }

  async read(sid, limit) {
    if (!this.sessions.has(sid)) await this.list().catch(() => {});
    let s = this.sessions.get(sid);
    if (!s) { try { s = (await this.req('GET', `/api/session/${sid}`))?.data; if (s) this.sessions.set(sid, s); } catch {} }
    if (!s) throw new HttpError(404, { error: 'Unknown chat' });
    const c = await this.load(sid);
    // While nobody watches, the cache isn't kept fresh: re-read the newest messages.
    if (!this.feeds.has(sid)) {
      const r = await this.req('GET', `/api/session/${sid}/message?limit=40&order=desc`).catch(() => null);
      for (const m of r?.data || []) c.msgs.set(m.id, m);
      this.rebuild(c);
    }
    const all = c.items;
    const offset = limit && all.length > limit ? all.length - limit : 0;
    const running = this.active.has(sid);
    return {
      session: this.summary(s), items: offset ? all.slice(offset) : all, total: all.length, offset,
      runner: { state: this.pendingFor(sid) ? 'needs_you' : running ? 'running' : 'idle', shared: true, model: this.summary(s).model, permissionMode: s.agent || 'build', partial: this.partials.get(sid)?.text || '' },
    };
  }

  // ---------- sending ----------
  // Photos go inline (a data: URI), so the model sees the picture itself rather than a file path.
  async files(images = []) {
    return images.map((img, i) => {
      const type = img.type || 'image/jpeg';
      return { uri: `data:${type};base64,${img.data}`, name: `photo-${i + 1}.${type.includes('png') ? 'png' : 'jpg'}` };
    });
  }

  async send(sid, b) {
    let target = sid;
    let forked = false;
    if (b.fork) {
      const f = await this.req('POST', `/api/session/${sid}/fork`, {});
      target = f?.data?.id;
      if (!target) throw new HttpError(500, { error: 'OpenCode couldn\'t copy the chat.' });
      forked = true;
    }
    const s = this.sessions.get(sid);
    if (b.permissionMode && b.permissionMode !== (s?.agent || 'build') && this.isAgent(b.permissionMode)) {
      await this.req('POST', `/api/session/${target}/agent`, { agent: b.permissionMode }).catch(() => {});
    }
    if (b.model) {
      const ref = parseModel(b.model);
      if (ref) await this.req('POST', `/api/session/${target}/model`, { model: ref }).catch(() => {});
    }
    const files = await this.files(b.images);
    await this.req('POST', `/api/session/${target}/prompt`, { text: b.text || '', ...(files.length ? { files } : {}) });
    this.active.add(target);
    this.ctx.emit('state', { id: PREFIX + target, state: 'running' }, PREFIX + target);
    this.listAt = 0; this.ctx.invalidate();
    return { id: PREFIX + target, forked };
  }

  async create(b) {
    const cwd = b.cwd || HOME;
    const body = { location: { directory: cwd } };
    const ref = parseModel(b.model);
    if (ref) body.model = ref;
    if (b.permissionMode && this.isAgent(b.permissionMode)) body.agent = b.permissionMode;
    const r = await this.req('POST', '/api/session', body);
    const sid = r?.data?.id;
    if (!sid) throw new HttpError(500, { error: 'OpenCode didn\'t start a chat.' });
    this.sessions.set(sid, r.data);
    await this.send(sid, { text: b.text, images: b.images });
    return { id: PREFIX + sid };
  }

  async interrupt(sid) { await this.req('POST', `/api/session/${sid}/interrupt`); }
  async setMode(sid, mode) {
    if (!this.isAgent(mode)) return;
    await this.req('POST', `/api/session/${sid}/agent`, { agent: mode });
    this.ctx.emit('state', { id: PREFIX + sid, state: this.active.has(sid) ? 'running' : 'idle', permissionMode: mode }, PREFIX + sid);
  }
  async rename(sid, title) { await this.req('PATCH', `/api/session/${sid}`, { title }); this.listAt = 0; }
  async release() {}
  busyCount() { return this.active.size; }

  // ---------- models and modes ----------
  isAgent(id) { return (this.agents || [{ id: 'build' }, { id: 'plan' }]).some((a) => a.id === id); }
  async info() {
    if (!this.available) await this.list().catch(() => {});
    if (!this.available) return { id: 'opencode', name: 'OpenCode', available: false, error: this.error || 'Not connected', models: [], modes: [] };
    if (!this.infoCache || Date.now() - this.infoCache.at > 60000) {
      const [m, d, a] = await Promise.all([
        this.req('GET', '/api/model').catch(() => null),
        this.req('GET', '/api/model/default').catch(() => null),
        this.req('GET', '/api/agent').catch(() => null),
      ]);
      const models = (m?.data || []).filter((x) => x.enabled !== false && x.status !== 'deprecated');
      // Your own providers (local models) first, then OpenCode's hosted ones.
      models.sort((x, y) => (x.providerID === 'opencode') - (y.providerID === 'opencode') || String(x.name).localeCompare(String(y.name)));
      this.agents = (a?.data || []).filter((x) => x.mode === 'primary' && !x.hidden).map((x) => ({ id: x.id, label: x.name || x.id, description: x.description || '' }));
      const def = d?.data ? `${d.data.providerID}/${d.data.id}` : '';
      this.infoCache = {
        at: Date.now(),
        value: {
          id: 'opencode', name: 'OpenCode', available: true,
          models: [{ id: '', label: `Default${d?.data?.name ? ` (${d.data.name})` : ''}` }, ...models.map((x) => ({ id: `${x.providerID}/${x.id}`, label: x.name || x.id, group: x.providerID }))],
          defaultModel: def,
          modes: this.agents.length ? this.agents : [{ id: 'build', label: 'Build' }, { id: 'plan', label: 'Plan' }],
          defaultMode: 'build',
        },
      };
    }
    return this.infoCache.value;
  }
}

function parseModel(m) {
  if (!m || typeof m !== 'string') return null;
  const i = m.indexOf('/');
  if (i <= 0) return null;
  return { providerID: m.slice(0, i), id: m.slice(i + 1) };
}

function toolText(state) {
  if (!state) return '';
  const parts = [];
  for (const c of state.content || []) {
    if (c.type === 'text' && c.text) parts.push(c.text);
    else if (c.type === 'file') parts.push(`[file ${c.name || c.uri || ''}]`);
  }
  if (state.status === 'error' && state.error?.message) parts.push(state.error.message);
  return parts.join('\n');
}

/** OpenCode messages -> Claude Remote transcript items. */
export function normalize(msgs) {
  const items = [];
  for (const m of msgs) {
    switch (m.type) {
      case 'user': {
        const n = (m.files || []).filter((f) => /^image\//.test(f.mime || '') || /\.(png|jpe?g|gif|webp|heic)$/i.test(f.name || f.uri || '')).length;
        const others = (m.files || []).length - n;
        const text = [m.text || '', others ? `📎 ${others} file${others > 1 ? 's' : ''}` : ''].filter(Boolean).join('\n');
        items.push({ kind: 'user', uuid: m.id, text, images: n });
        break;
      }
      case 'assistant': {
        for (const c of m.content || []) {
          if (c.type === 'text' && c.text?.trim()) items.push({ kind: 'assistant', uuid: m.id, text: c.text });
          else if (c.type === 'tool') {
            const st = c.state || {};
            const input = typeof st.input === 'string' ? st.input : st.input || {};
            items.push({ kind: 'tool', uuid: m.id, id: c.id, name: c.name, summary: clip(genericToolSummary(c.name, input), 1500) });
            if (st.status === 'completed' || st.status === 'error') {
              items.push({ kind: 'tool_result', uuid: m.id, toolUseId: c.id, isError: st.status === 'error', text: clip(toolText(st), 3000) });
            }
          }
        }
        if (m.error?.message) items.push({ kind: 'system', uuid: m.id, text: `Error: ${clip(m.error.message, 600)}` });
        break;
      }
      case 'shell': {
        items.push({ kind: 'tool', uuid: m.id, id: m.id, name: 'shell', summary: `$ ${m.command}` });
        if (m.status !== 'running') items.push({ kind: 'tool_result', uuid: m.id, toolUseId: m.id, isError: m.status !== 'exited' || (m.exit != null && m.exit !== 0), text: clip(m.output?.output || '', 3000) });
        break;
      }
      case 'compaction':
        if (m.status === 'completed' || m.summary != null) items.push({ kind: 'system', uuid: m.id, text: 'Conversation compacted' });
        break;
      case 'idle':
        if (m.outcome === 'failed') items.push({ kind: 'system', uuid: m.id, text: `Stopped: ${clip(m.error?.message || 'the run failed', 600)}` });
        else if (m.outcome === 'interrupted') items.push({ kind: 'system', uuid: m.id, text: 'Interrupted' });
        break;
      case 'model-switched':
        if (m.previous) items.push({ kind: 'system', uuid: m.id, text: `Model: ${m.model?.id || ''}` });
        break;
      case 'agent-switched':
        if (m.previous) items.push({ kind: 'system', uuid: m.id, text: `Agent: ${m.agent}` });
        break;
      default: break;
    }
  }
  return items;
}
