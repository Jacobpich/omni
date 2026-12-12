'use strict';
// Claude Remote — client

const $ = (s) => document.querySelector(s);
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

// ---------- token ----------
(function grabToken() {
  const m = location.hash.match(/token=([\w-]+)/);
  if (m) { localStorage.setItem('cr_token', m[1]); history.replaceState(null, '', location.pathname); }
})();
let TOKEN = localStorage.getItem('cr_token') || '';

async function api(path, opts = {}) {
  const res = await fetch(path, {
    method: opts.method || (opts.body ? 'POST' : 'GET'),
    credentials: 'same-origin',
    headers: { ...(TOKEN ? { 'x-token': TOKEN } : {}), ...(opts.body ? { 'content-type': 'application/json' } : {}) },
    body: opts.body ? JSON.stringify(opts.body) : undefined,
  });
  let data = {};
  try { data = await res.json(); } catch {}
  if (res.status === 401) {
    if (TOKEN) { TOKEN = ''; localStorage.removeItem('cr_token'); }
    showPair(opts.quiet ? '' : 'That access key was not accepted.'); throw new Error('unauthorized');
  }
  if (!res.ok) { const e = new Error(data.message || data.error || res.statusText); e.status = res.status; e.data = data; throw e; }
  return data;
}

// ---------- state ----------
const S = {
  sessions: [], filter: 'all', app: localStorage.getItem('cr_app') || 'all', search: '', current: null, items: [], showFrom: 0,
  // Chats whose sub-chats are shown (they're folded away until you click "3 sub-chats").
  expanded: new Set(),
  runner: null, partial: '', approvals: new Map(), es: null, globalEs: null, attachments: [], auth: null,
  providers: null,
};

// ---------- apps (Claude / Codex / Forge) ----------
const APP_NAMES = { claude: 'Claude', codex: 'Codex', forge: 'Forge' };
// A Mac can run Claude Code under more than one account (Personal, Work…): each is its own app, "claude"
// and then "claude-…", and their chat ids start with "claude-…:".
const isClaude = (a) => a === 'claude' || String(a || '').startsWith('claude-');
const severalClaudes = () => (S.providers || []).filter((p) => isClaude(p.id)).length > 1;
/// CSS class for an app's color: the first Claude account is "claude", the others "claude2".
const appClass = (a) => (isClaude(a) && a !== 'claude' ? 'claude2' : a);
const FALLBACK_PROVIDERS = [{
  id: 'claude', name: 'Claude', available: true, defaultMode: 'default',
  models: [{ id: '', label: 'Default' }, { id: 'claude-opus-5-5', label: 'Opus 5.5' }, { id: 'claude-sonnet-5-5', label: 'Sonnet 5.5' }, { id: 'claude-haiku-5-5', label: 'Haiku 5.5' }, { id: 'claude-fable-5-2', label: 'Fable 5.2' }],
  modes: [{ id: 'default', label: 'Ask before acting' }, { id: 'acceptEdits', label: 'Auto-accept edits' }, { id: 'plan', label: 'Plan only' }, { id: 'auto', label: 'Auto' }, { id: 'bypassPermissions', label: 'Bypass all (careful)' }],
}];
const appOf = (s) => s?.provider || (String(s?.id || '').match(/^(codex|forge|claude-[\w-]+):/)?.[1]) || 'claude';
const appName = (s) => APP_NAMES[typeof s === 'string' ? s : appOf(s)] || 'Claude';
/// Each app's replies in its own typeface (style.css, "face-…"): every Claude account's in a serif, Codex's in
/// the system sans, Forge's as Forge's own app sets them. The class goes on the chat, or the sub-agent panel.
const FACES = ['face-claude', 'face-codex', 'face-forge'];
function setFace(el, app) {
  el.classList.remove(...FACES);
  el.classList.add(isClaude(app) ? 'face-claude' : app === 'forge' ? 'face-forge' : 'face-codex');
}
const providerInfo = (id) => (S.providers || FALLBACK_PROVIDERS).find((p) => p.id === id) || (isClaude(id) ? FALLBACK_PROVIDERS[0] : null);
const enc = (id) => encodeURIComponent(id);
async function loadProviders() {
  try { S.providers = (await api('/api/providers')).providers; } catch { if (!S.providers) S.providers = null; }
  if (S.providers) {
    for (const p of S.providers) APP_NAMES[p.id] = p.name;
    // One tab per app the Mac has, in its order (two Claude accounts make two tabs).
    const tabs = $('#appTabs');
    const want = ['all', ...S.providers.map((p) => p.id)];
    if ([...tabs.querySelectorAll('button')].map((b) => b.dataset.p).join() !== want.join()) {
      tabs.innerHTML = want.map((id) => id === 'all' ? '<button data-p="all">All</button>'
        : `<button data-p="${esc(id)}"><span class="pdot ${appClass(id)}"></span>${esc(S.providers.find((p) => p.id === id)?.short || APP_NAMES[id])}</button>`).join('');
      if (!want.includes(S.app)) { S.app = 'all'; localStorage.setItem('cr_app', S.app); }
      if (typeof renderList === 'function') renderList();
    }
  }
  return S.providers || FALLBACK_PROVIDERS;
}

// ---------- markdown (small, safe) ----------
function inline(s) {
  s = esc(s);
  const codes = [];
  s = s.replace(/`([^`]+)`/g, (_, c) => { codes.push(c); return `\u0000${codes.length - 1}\u0000`; });
  s = s.replace(/\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)/g, '<a href="$2" target="_blank" rel="noopener">$1</a>');
  s = s.replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, '<span class="mono">$1</span>');
  s = s.replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
  s = s.replace(/(^|[^*\w])\*([^*\n]+)\*(?!\w)/g, '$1<em>$2</em>');
  s = s.replace(/(^|\s)(https?:\/\/[^\s<]+)/g, '$1<a href="$2" target="_blank" rel="noopener">$2</a>');
  s = s.replace(/\u0000(\d+)\u0000/g, (_, i) => `<code>${codes[i]}</code>`);
  return s;
}
function md(src) {
  const lines = String(src || '').replace(/\r/g, '').split('\n');
  let out = '', i = 0;
  while (i < lines.length) {
    let l = lines[i];
    const fence = l.match(/^\s*(```|~~~)(.*)$/);
    if (fence) {
      const buf = []; i++;
      while (i < lines.length && !lines[i].trim().startsWith(fence[1])) buf.push(lines[i++]);
      i++;
      out += `<div class="codebox"><pre><code>${esc(buf.join('\n'))}</code></pre><button class="copy" title="Copy" aria-label="Copy">Copy</button></div>`;
      continue;
    }
    if (/^\s*$/.test(l)) { i++; continue; }
    const h = l.match(/^(#{1,6})\s+(.*)$/);
    if (h) { const n = Math.min(h[1].length + 1, 4); out += `<h${n}>${inline(h[2])}</h${n}>`; i++; continue; }
    if (/^\s*(-{3,}|\*{3,})\s*$/.test(l)) { out += '<hr>'; i++; continue; }
    if (/^\s*\|.*\|\s*$/.test(l) && i + 1 < lines.length && /^\s*\|[\s:|-]+\|\s*$/.test(lines[i + 1])) {
      const row = (r) => r.trim().replace(/^\||\|$/g, '').split('|').map((c) => c.trim());
      let t = '<table><tr>' + row(l).map((c) => `<th>${inline(c)}</th>`).join('') + '</tr>';
      i += 2;
      while (i < lines.length && /^\s*\|.*\|\s*$/.test(lines[i])) { t += '<tr>' + row(lines[i]).map((c) => `<td>${inline(c)}</td>`).join('') + '</tr>'; i++; }
      out += t + '</table>'; continue;
    }
    if (/^\s*>/.test(l)) {
      const buf = [];
      while (i < lines.length && /^\s*>/.test(lines[i])) buf.push(lines[i++].replace(/^\s*>\s?/, ''));
      out += `<blockquote>${md(buf.join('\n'))}</blockquote>`; continue;
    }
    const li = l.match(/^(\s*)([-*+]|\d+[.)])\s+(.*)$/);
    if (li) {
      const ordered = /\d/.test(li[2]);
      let t = ordered ? '<ol>' : '<ul>';
      while (i < lines.length) {
        const m = lines[i].match(/^(\s*)([-*+]|\d+[.)])\s+(.*)$/);
        if (m) { t += `<li>${inline(m[3])}`; i++; }
        else if (/^\s{2,}\S/.test(lines[i]) ) { t += '<br>' + inline(lines[i].trim()); i++; continue; }
        else break;
        t += '</li>';
      }
      out += t + (ordered ? '</ol>' : '</ul>'); continue;
    }
    const buf = [];
    while (i < lines.length && lines[i].trim() && !/^(#{1,6}\s|\s*(```|~~~)|\s*>|\s*([-*+]|\d+[.)])\s+|\s*\|.*\|\s*$)/.test(lines[i])) buf.push(lines[i++]);
    if (!buf.length) { buf.push(lines[i++]); }
    out += `<p>${buf.map(inline).join('<br>')}</p>`;
  }
  return out;
}

// ---------- time ----------
function ago(t) {
  if (!t) return '';
  const s = (Date.now() - t) / 1000;
  if (s < 60) return 'now';
  if (s < 3600) return Math.floor(s / 60) + 'm';
  if (s < 86400) return Math.floor(s / 3600) + 'h';
  if (s < 86400 * 7) return Math.floor(s / 86400) + 'd';
  return new Date(t).toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
}
const shortPath = (p) => (p || '').replace(/^\/Users\/[^/]+/, '~');
const statusLabel = (live) => !live ? '' : live.compacting ? 'Compacting' : live.status === 'running' ? 'Working' : live.status === 'needs_you' ? 'Needs you' : live.status === 'starting' ? 'Starting' : live.status === 'background' ? bgLabel(live.background) : 'Open';
/** "Waiting on 3 agents": the main agent is done and only background work runs. */
function bgLabel(bg) {
  const n = (k, one) => `${k} ${one}${k === 1 ? '' : 's'}`;
  const parts = [bg?.agents && n(bg.agents, 'agent'), bg?.tasks && n(bg.tasks, 'task')].filter(Boolean);
  return parts.length ? `Waiting on ${parts.join(' and ')}` : 'Waiting on background work';
}
const ownerLabel = (o) => ({ desktop: 'Mac app', cli: 'Terminal', remote: 'Remote', 'codex-app': 'Codex app', 'forge-app': 'Forge', shared: 'Mac' }[o] || '');
function sourceTag(s) {
  const a = appOf(s);
  if (isClaude(a)) return s.source === 'desktop' ? 'Desktop' : s.source === 'remote' ? 'Remote' : 'CLI';
  if (a === 'codex') return { app: 'Codex app', cli: 'CLI', exec: 'Exec', remote: 'Remote' }[s.source] || '';
  if (a === 'forge') return { app: 'Forge app', cli: 'CLI', exec: 'Exec', remote: 'Remote' }[s.source] || '';
  return '';
}

// ---------- pairing ----------
function showPair(msg) {
  $('#app').classList.add('hidden');
  $('#pair').classList.remove('hidden');
  $('#pairErr').textContent = msg || '';
}
$('#pairBtn').onclick = async () => {
  let v = $('#pairKey').value.trim();
  const m = v.match(/token=([\w-]+)/); if (m) v = m[1];
  TOKEN = v; localStorage.setItem('cr_token', v);
  try { await api('/api/info'); boot(); } catch {}
};

// ---------- session list ----------
async function loadSessions(fresh) {
  try {
    const d = await api('/api/sessions' + (fresh ? '?fresh=1' : ''));
    S.sessions = d.sessions;
    renderList();
    if (S.current) {
      const s = S.sessions.find((x) => x.id === S.current.id);
      if (s) { S.current = { ...S.current, ...s }; renderChatHeader(); }
    }
  } catch (e) { if (e.message !== 'unauthorized') console.warn(e); }
}
function filtered() {
  const q = S.search.toLowerCase();
  return S.sessions.filter((s) => {
    if (S.app !== 'all' && appOf(s) !== S.app) return false;
    if (S.filter === 'archived') { if (!s.archived) return false; }
    else if (s.archived) return false;
    if (S.filter === 'active' && !s.live) return false;
    if (q && !(`${s.title} ${s.cwd} ${s.model || ''}`.toLowerCase().includes(q))) return false;
    return true;
  }).sort((a, b) => (b.lastActivity || 0) - (a.lastActivity || 0));
}
function renderTabs() {
  const counts = { all: 0, claude: 0, codex: 0, forge: 0 };
  const busy = { all: 0, claude: 0, codex: 0, forge: 0 };
  for (const s of S.sessions) {
    if (s.archived) continue;
    const a = appOf(s); counts.all++; counts[a] = (counts[a] || 0) + 1;
    if (s.live && s.live.status !== 'idle') { busy.all++; busy[a] = (busy[a] || 0) + 1; }
  }
  document.querySelectorAll('#appTabs button').forEach((b) => {
    const p = b.dataset.p;
    b.classList.toggle('on', p === S.app);
    let n = b.querySelector('.n');
    if (!n) { n = document.createElement('span'); n.className = 'n'; b.appendChild(n); }
    n.textContent = busy[p] ? String(busy[p]) : '';
    n.title = busy[p] ? `${busy[p]} working or waiting` : '';
    const off = p !== 'all' && !isClaude(p) && S.providers && !providerInfo(p)?.available;
    b.title = off ? `${APP_NAMES[p]} isn't reachable right now` : `${counts[p] || 0} chats`;
    b.style.opacity = off ? '.5' : '';
  });
}
/**
 * Sections for the list, the same on every tab: Needs you, then Running, then every other chat under Chats, newest
 * first. A chat another chat started or forked sits under it, folded behind a "3 sub-chats" row, and a chat's place
 * counts its sub-chats' activity, so a busy sub-chat brings the chat that started it up. A sub-chat that needs you
 * or is running shows on its own at the top, saying which chat started it.
 */
function listGroups(list) {
  const byId = new Map(list.map((x) => [x.id, x]));
  // The chat that started this one, when it's in the list too.
  const parentOf = (x) => (x.parentId && x.parentId !== x.id && byId.get(x.parentId)) || null;
  const kids = new Map();
  for (const x of list) { const p = parentOf(x); if (p) { if (!kids.has(p.id)) kids.set(p.id, []); kids.get(p.id).push(x); } }
  // Newest activity anywhere in a chat's family, the sub-chats up top included.
  const cache = new Map(), visiting = new Set();
  const latest = (x) => {
    if (cache.has(x.id)) return cache.get(x.id);
    if (visiting.has(x.id)) return x.lastActivity || 0;
    visiting.add(x.id);
    const v = Math.max(x.lastActivity || 0, ...(kids.get(x.id) || []).map(latest));
    cache.set(x.id, v);
    return v;
  };
  const newestFirst = (a) => a.slice().sort((p, q) => latest(q) - latest(p));

  // Chats that need you or are running go to the top, each on its own line.
  const asking = new Set([...S.approvals.values()].map((a) => a.sessionId));
  const needs = [], running = [];
  if (S.filter !== 'archived') {
    for (const x of list) {
      if (asking.has(x.id) || x.live?.status === 'needs_you') needs.push(x);
      else if (['running', 'starting', 'background'].includes(x.live?.status)) running.push(x);
    }
  }
  const pulled = new Set([...needs, ...running].map((x) => x.id));
  // Every other chat sits under the chat that started it, wherever that one is listed.
  const below = (x) => (kids.get(x.id) || []).filter((k) => !pulled.has(k.id));
  const roots = list.filter((x) => !pulled.has(x.id) && !parentOf(x));
  const reached = new Set();
  const reach = (x) => { if (reached.has(x.id)) return; reached.add(x.id); below(x).forEach(reach); };
  [...needs, ...running, ...roots].forEach(reach);
  // Chats whose parents loop back to each other (never expected) would vanish; list them on their own.
  for (const x of list) if (!reached.has(x.id)) { roots.push(x); reach(x); }
  // The open chat's parents stay unfolded.
  const openPath = new Set();
  for (let c = S.current && byId.get(S.current.id); c && !pulled.has(c.id) && parentOf(c) && !openPath.has(parentOf(c).id); c = parentOf(c)) openPath.add(parentOf(c).id);

  const rows = (top) => {
    const out = [];
    const add = (x, depth, seen, parentDir) => {
      // On its own, a sub-chat says which chat started it; nested, it names its folder only if it differs.
      out.push({ ...x, depth, from: depth ? null : parentTitle(x), showDir: !depth || shortPath(x.cwd) !== parentDir });
      seen = new Set([...seen, x.id]);
      const children = newestFirst(below(x).filter((c) => !seen.has(c.id)));
      if (!children.length) return;
      const open = !!S.search || S.expanded.has(x.id) || openPath.has(x.id);
      out.push({ fold: true, id: x.id, depth, count: children.length, open });
      if (open) for (const c of children) add(c, depth + 1, seen, shortPath(x.cwd));
    };
    for (const x of newestFirst(top)) add(x, 0, new Set(), null);
    return out;
  };
  return [
    needs.length && { name: 'Needs you', items: rows(needs) },
    running.length && { name: 'Running', items: rows(running) },
    roots.length && { name: S.filter === 'archived' ? 'Archived' : 'Chats', items: rows(roots) },
  ].filter(Boolean);
}
/** The title of the chat that started this one, if it's known. */
function parentTitle(s) {
  const p = s.parentId && S.sessions.find((x) => x.id === s.parentId);
  return p ? p.title || 'Untitled' : null;
}
function foldHTML(f) {
  const n = f.count === 1 ? '1 sub-chat' : `${f.count} sub-chats`;
  return `<li class="fold${f.open ? ' open' : ''}" data-fold="${esc(f.id)}" style="padding-left:${28 + 18 * f.depth}px"${S.search ? ' aria-disabled="true"' : ''}>
      <span class="chev">›</span><span>${n}</span>
    </li>`;
}
function rowHTML(s) {
  if (s.fold) return foldHTML(s);
  const st = s.live ? (s.live.compacting ? 'compacting' : s.live.status) : 'none';
  const a = appOf(s), src = sourceTag(s), own = s.live ? ownerLabel(s.live.owner) : '';
  // A sub-chat on its own line says which chat started it.
  const dir = s.showDir ? shortPath(s.cwd) : '';
  const where = [s.from && `↳ ${esc(s.from)}`, dir && esc(dir)].filter(Boolean).join(' · ');
  return `<li data-id="${esc(s.id)}" class="${S.current?.id === s.id ? 'sel' : ''}"${s.depth ? ` style="padding-left:${10 + 18 * s.depth}px"` : ''}>
      <div class="s-title">${s.depth ? '<span class="nest">↳</span>' : ''}<span class="dot ${st}"></span><span>${esc(s.title)}</span></div>
      <div class="s-time">${ago(s.lastActivity)}</div>
      <div class="s-sub">${S.app === 'all' ? `<span class="ptag ${appClass(a)}">${appName(a)}</span>` : ''}${src ? `<span class="tag">${src}</span>` : ''}
        ${s.live ? `<span>${statusLabel(s.live)}${own ? ' · ' + own : ''}</span>${where || (!isClaude(a) && s.model) ? ' ·' : ''}` : ''}${where ? `<span>${where}</span>` : ''}${!isClaude(a) && s.model ? `${where ? ' · ' : ''}<span>${esc(s.model)}</span>` : ''}</div>
    </li>`;
}
function renderList() {
  const ul = $('#sessionList');
  renderTabs();
  const list = filtered();
  let html = '';
  for (const g of listGroups(list)) {
    html += `<li class="group-h">${esc(g.name)}</li>`;
    for (const s of g.items) html += rowHTML(s);
  }
  if (!list.length) {
    const p = S.app !== 'all' ? providerInfo(S.app) : null;
    html = `<li class="group-h">${p && p.available === false ? `${APP_NAMES[S.app]} isn't reachable: ${esc(p.error || 'not running')}` : `No ${S.app !== 'all' ? APP_NAMES[S.app] + ' ' : ''}chats${S.search ? ' match' : ''}`}</li>`;
  }
  ul.innerHTML = html;
}
$('#sessionList').onclick = (e) => {
  const fold = e.target.closest('li[data-fold]');
  if (fold) {
    if (S.search) return;   // while searching every sub-chat shows
    const id = fold.dataset.fold;
    if (S.expanded.has(id)) S.expanded.delete(id); else S.expanded.add(id);
    return renderList();
  }
  const li = e.target.closest('li[data-id]');
  if (li) openSession(li.dataset.id);
};
$('#search').oninput = (e) => { S.search = e.target.value; renderList(); };
$('#filters').onclick = (e) => {
  const b = e.target.closest('.chip'); if (!b) return;
  S.filter = b.dataset.f;
  document.querySelectorAll('#filters .chip').forEach((c) => c.classList.toggle('on', c === b));
  renderList();
};
$('#appTabs').onclick = (e) => {
  const b = e.target.closest('button'); if (!b) return;
  S.app = b.dataset.p; localStorage.setItem('cr_app', S.app);
  renderList();
  $('#sessionList').scrollTop = 0;
};

// ---------- chat ----------
async function openSession(id, { push = true } = {}) {
  const s = S.sessions.find((x) => x.id === id) || { id, title: 'Chat' };
  hideTerminal();
  S.current = s; S.items = []; S.partial = ''; S.runner = null; S.showFrom = 0; S.pendingMode = null;
  $('#emptyChat').classList.add('hidden');
  $('#chat').classList.remove('hidden');
  setFace($('#chat'), appOf(s));
  $('#app').classList.add('in-chat');
  $('#chatMenu').classList.add('hidden');
  hideNotice();
  if (push && location.hash !== '#c=' + enc(id)) history.pushState({ id }, '', '#c=' + enc(id));
  setSuggestion(null);
  renderModeOptions();
  renderChatHeader();
  renderList();
  $('#transcript').innerHTML = '<div class="msg system">Loading…</div>';
  renderApprovals();
  connectSession(id);
  await refreshTranscript(true);
  localStorage.setItem('cr_last', id);
}
async function refreshTranscript(scrollBottom) {
  if (!S.current) return;
  const id = S.current.id;
  const d = await api(`/api/sessions/${enc(id)}`);
  if (S.current?.id !== id) return;
  S.items = d.items;
  if (d.session) S.current = { ...S.current, ...d.session };
  S.runner = d.runner;
  S.agents = new Map((d.agents || []).map((a) => [a.id, a]));
  S.waiting = d.waiting || [];
  renderWaiting();
  if (d.runner?.partial) S.partial = d.runner.partial;
  S.showFrom = Math.max(0, S.items.length - 250);
  renderChatHeader();
  renderTranscript(scrollBottom);
  fetchSuggestion();
}

// ---------- Claude Code's guess at your next message ----------
// Gray in the empty box; Tab (or a swipe right on a phone) puts it in. Only Claude Code sends these.
function setSuggestion(text) {
  S.suggestion = text || null;
  $('#input').placeholder = S.suggestion || `Message ${appName(S.current)}…`;
  $('#input').classList.toggle('suggesting', !!S.suggestion);
}
const isWorking = () => ['running', 'starting', 'needs_you'].includes(S.runner?.state);
async function fetchSuggestion() {
  const id = S.current?.id;
  if (!id || !isClaude(appOf(S.current)) || isWorking() || S.items[S.items.length - 1]?.kind !== 'assistant') return;
  try {
    const d = await api(`/api/sessions/${enc(id)}/suggestion`);
    if (S.current?.id === id && d.text && !isWorking()) setSuggestion(d.text);
  } catch {}
}
function acceptSuggestion() {
  if (!S.suggestion || input.value) return false;
  input.value = S.suggestion; autosize(); input.focus();
  return true;
}
function closeChat() {
  S.current = null;
  renderApprovals();
  S.es?.close(); S.es = null;
  $('#app').classList.remove('in-chat');
  $('#chat').classList.add('hidden');
  $('#emptyChat').classList.remove('hidden');
  renderList();
}
$('#backBtn').onclick = () => { if (history.state?.id) history.back(); else closeChat(); };
window.onpopstate = (e) => {
  if (e.state?.term) showTerminal(e.state.term, { push: false });
  else if (e.state?.id) openSession(e.state.id, { push: false });
  else { hideTerminal(); closeChat(); }
};

function currentState() {
  const live = S.current?.live;
  if (S.runner && S.runner.state !== 'closed') {
    // A chat shared with a service that runs it (runner.shared): we never own it.
    if (S.runner.shared) return S.runner.state === 'idle' ? (live || null) : { owner: 'shared', status: S.runner.state, background: S.runner.background, compacting: S.runner.compacting };
    return { owner: 'remote', status: S.runner.state, background: S.runner.background, compacting: S.runner.compacting };
  }
  return live || null;
}
function renderChatHeader() {
  const s = S.current; if (!s) return;
  $('#chatTitle').textContent = s.title || 'Chat';
  const st = currentState();
  const bits = [];
  const a = appOf(s);
  if (!isClaude(a) || severalClaudes()) bits.push(`<span class="ptag ${appClass(a)}">${appName(a)}</span>`);
  if (st) bits.push(`<span class="dot ${st.compacting ? 'compacting' : st.status}"></span>${statusLabel(st)}${st.owner !== 'remote' && ownerLabel(st.owner) ? ' in ' + ownerLabel(st.owner) : ''}`);
  bits.push(esc(shortPath(s.cwd)));
  if (S.runner?.model || s.model) bits.push(esc(S.runner?.model || s.model));
  $('#chatSub').innerHTML = bits.join(' · ');
  const active = st && (st.status === 'running' || st.status === 'needs_you' || st.status === 'starting');
  // We can stop our own runs and runs in a shared service.
  const working = active && (st.owner === 'remote' || st.owner === 'shared');
  $('#stopBtn').classList.toggle('hidden', !working);
  const held = S.runner && S.runner.state !== 'closed' && !S.runner.shared;
  $('#releaseBtn').classList.toggle('hidden', !held);
  $('#releaseBtn').textContent = a === 'codex' ? 'Let go (so the Codex app can write)' : a === 'forge' ? 'Let go (so the Forge app can write)' : 'Release to Mac app';
  const want = S.runner?.permissionMode || s.permissionMode || providerInfo(a)?.defaultMode || 'default';
  if ([...$('#modeSel').options].some((o) => o.value === want)) $('#modeSel').value = want;
  // The model menu shows the chat's model; one that isn't in the list (or none known yet) shows as itself.
  const models = switchableModels(a), cur = currentModel(s), pick = modelChoice(cur, models);
  const sel = $('#modelSel');
  sel.querySelector('option[data-other]')?.remove();
  if (!pick && models.length) sel.insertAdjacentHTML('afterbegin', `<option data-other value="" disabled>${esc(cur ? cur.replace(/^claude-/, '') : 'Default')}</option>`);
  sel.value = pick ? pick.id : '';
}

// ---------- the chat's model (beside Permissions in the ⋯ menu) ----------
/** The models a chat can switch to: the app's list without "Default" and Codex profiles (picked only when a chat starts). */
const switchableModels = (a) => (providerInfo(a)?.models || []).filter((m) => m.id && !m.id.startsWith('profile:'));
/** The list entry for a model the Mac named: the same id, a dated one, one with a context suffix ("[1m]"), or an alias ("haiku"). */
function modelChoice(id, models) {
  const m = String(id || '').toLowerCase().replace(/\[.*\]$/, '');
  if (!m) return null;
  return models.find((x) => x.id.toLowerCase() === m) || models.find((x) => m.startsWith(x.id.toLowerCase() + '-'))
    || models.find((x) => x.id.toLowerCase().split('-').includes(m)) || null;
}
/** The model the next reply uses: the one picked for the chat, else the one it runs on, else the app's default. */
const currentModel = (s) => s.chosenModel || S.runner?.model || s.model || providerInfo(appOf(s))?.defaultModel || '';

// ---------- pictures ----------
// Items carry picture references ({ url, width, height }); the bytes come from the Mac when they scroll into view.
// The key goes along in the address, as <img> can't send it as a header.
const picSrc = (ref) => ref.url + (TOKEN ? `${ref.url.includes('?') ? '&' : '?'}token=${encodeURIComponent(TOKEN)}` : '');
/** A picture's size in the chat: its own shape, no taller than `h` or wider than `w`, and never blown up. */
function picSize(ref, h, w) {
  const a = ref.width > 0 && ref.height > 0 ? ref.width / ref.height : 0;
  if (!a) return `height:${h}px;width:auto;max-width:${w}px`;
  h = Math.min(h, ref.height); w = Math.min(w, ref.width);
  const width = Math.min(w, Math.max(h * 0.35, h * a));
  return `width:${Math.round(width)}px;height:${Math.round(Math.min(h, width / a))}px`;
}
/** A row of thumbnails (what a tool returned); click one to see it large. */
function picsHTML(refs, cls = '') {
  return `<div class="pics ${cls}">${refs.map((r) => `<img class="pic" src="${esc(picSrc(r))}" alt="Picture" loading="lazy" decoding="async" style="${picSize(r, 150, 300)}">`).join('')}</div>`;
}
/** Pictures you attached: square, one large or several smaller. */
function sentPicsHTML(refs) {
  const side = refs.length === 1 ? 180 : 96;
  return `<div class="pics sent">${refs.map((r) => `<img class="pic" src="${esc(picSrc(r))}" alt="Photo" loading="lazy" decoding="async" style="width:${side}px;height:${side}px">`).join('')}</div>`;
}
/** Pictures a model made: as wide as the reply, no taller than 560 px. */
function madePicsHTML(refs) {
  return `<div class="msg made">${refs.map((r) => {
    const a = r.width > 0 && r.height > 0 ? r.width / r.height : 1;
    return `<img class="pic" src="${esc(picSrc(r))}" alt="Picture" loading="lazy" decoding="async" style="aspect-ratio:${a};max-width:min(100%, ${Math.round(560 * a)}px)">`;
  }).join('')}</div>`;
}

function toolResultsMap(items) {
  const m = new Map();
  for (const it of items) if (it.kind === 'tool_result') m.set(it.toolUseId, it);
  return m;
}
function itemHTML(it, results) {
  switch (it.kind) {
    case 'user': {
      // Pictures you attached show above the message; until the Mac has them, a count stands in.
      const pics = it.imageRefs?.length ? sentPicsHTML(it.imageRefs) : '';
      const count = !pics && it.images ? `${it.text ? '\n' : ''}🖼 ${it.images} image${it.images > 1 ? 's' : ''}` : '';
      const bubble = it.text || count ? `<div class="bubble">${esc(it.text)}${count}</div>` : '';
      return `<div class="msg user">${pics}${bubble}</div>`;
    }
    case 'image':
      return it.imageRefs?.length ? madePicsHTML(it.imageRefs) : '';
    case 'assistant':
      return `<div class="msg assistant"><div class="md">${md(it.text)}</div></div>`;
    case 'system':
      return it.compact ? compactHTML(it.compact) : `<div class="msg system">${esc(it.text)}</div>`;
    case 'agent':
      return agentHTML(it, S.agents);
    case 'tool': {
      const r = results.get(it.id);
      const first = (it.summary || '').split('\n')[0];
      const stat = r ? (r.isError ? '<span class="tstat err">failed</span>' : '<span class="tstat">✓</span>') : '<span class="tstat">…</span>';
      // What the step returned as pictures stays in view under it, open or not.
      return `<details class="tool"><summary><span class="tname">${esc(it.name.replace(/^mcp__[^_]+(?:_[^_]+)*?__/, ''))}</span><span class="tsum">${esc(first)}</span>${stat}</summary>
        <pre>${esc(it.summary)}</pre>${r && r.text ? `<pre class="res">${esc(r.text)}</pre>` : ''}</details>${r?.imageRefs?.length ? picsHTML(r.imageRefs, 'step') : ''}`;
    }
    default: return '';
  }
}
/** "Conversation compacted · 3:42 PM": a divider, with the summary the chat kept folded under it. */
function compactHTML(c) {
  const d = c.at ? new Date(c.at) : null;
  const when = !d ? '' : d.toDateString() === new Date().toDateString()
    ? d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })
    : d.toLocaleString([], { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
  const label = `Conversation compacted${when ? ' · ' + when : ''}`;
  if (!c.summary) return `<div class="compact-div"><span>${esc(label)}</span></div>`;
  const how = [c.trigger === 'manual' ? 'With /compact' : c.trigger === 'auto' ? 'Automatically, as the conversation filled up' : '',
    c.tokens ? `${Math.round(c.tokens / 1000)}K tokens before` : ''].filter(Boolean).join(' · ');
  return `<details class="compact-div"><summary><span>${esc(label)} <span class="chev">›</span></span></summary>
    <div class="compact-sum">${how ? `<div class="how">${esc(how)}</div>` : ''}<div class="md">${md(c.summary)}</div></div></details>`;
}
// Same wording as the iPhone/Mac app: "Ran 3 commands, read 2 files".
function toolGroupLabel(names) {
  const counts = [];
  const add = (k, noun) => { const c = counts.find((x) => x[0] === k); if (c) c[2]++; else counts.push([k, noun, 1]); };
  for (const raw of names) {
    const n = String(raw || '').toLowerCase();
    const has = (...w) => w.some((x) => n.includes(x));
    if (has('bash', 'shell', 'exec', 'command', 'terminal')) add('ran', 'command');
    else if (has('edit', 'write', 'patch', 'notebook')) add('edited', 'file');
    else if (has('read', 'view', 'cat')) add('read', 'file');
    else if (has('grep', 'glob', 'search', 'find', 'list', 'ls') && !has('web')) add('searched', 'search');
    else if (has('web', 'fetch', 'browser', 'navigate')) add('web', 'page');
    else if (has('agent', 'task')) add('agent', 'helper');
    else add('used', 'tool');
  }
  const phrase = ([k, noun, c]) => {
    const pl = c === 1 ? noun : noun + 's';
    if (k === 'ran') return `ran ${c} ${pl}`;
    if (k === 'edited') return `edited ${c} ${pl}`;
    if (k === 'read') return `read ${c} ${pl}`;
    if (k === 'searched') return c === 1 ? 'searched' : `searched ${c} times`;
    if (k === 'web') return `looked at ${c} web ${pl}`;
    return `used ${c} ${pl}`;
  };
  const t = counts.slice(0, 3).map(phrase).join(', ');
  return t.charAt(0).toUpperCase() + t.slice(1);
}
function toolGroupHTML(tools, results) {
  const failed = tools.some((t) => results.get(t.id)?.isError);
  const label = toolGroupLabel(tools.map((t) => t.name));
  // Folded, the latest pictures the steps returned show under it (open, each step shows its own).
  const latest = tools.flatMap((t) => results.get(t.id)?.imageRefs || []).slice(-3);
  return `<details class="toolgroup"><summary>${esc(label)}${failed ? ' <span class="warn">⚠</span>' : ''} <span class="chev">›</span></summary>
    <div class="steps">${tools.map((t) => itemHTML(t, results)).join('')}</div></details>${latest.length ? picsHTML(latest, 'latest') : ''}`;
}
function renderTranscript(scrollBottom) {
  const el = $('#transcript');
  const nearBottom = el.scrollHeight - el.scrollTop - el.clientHeight < 120;
  const results = toolResultsMap(S.items);
  let html = '';
  if (S.showFrom > 0) html += `<button class="load-more" id="loadMore">Show ${Math.min(250, S.showFrom)} earlier</button>`;
  let run = [];
  const flush = () => { if (run.length) html += toolGroupHTML(run, results); run = []; };
  for (let i = S.showFrom; i < S.items.length; i++) {
    const it = S.items[i];
    if (it.kind === 'tool') { run.push(it); continue; }
    if (it.kind === 'tool_result') continue;
    flush(); html += itemHTML(it, results);
  }
  flush();
  if (S.partial) html += `<div class="msg assistant"><div class="md">${md(S.partial)}</div></div>`;
  const st = currentState();
  if (st && st.compacting) html += `<div class="typing compacting"><span class="squeeze" aria-hidden="true"></span>Compacting conversation…</div>`;
  else if (st && st.status === 'background') {
    // With agents among the background work, the line lists them (click one to read its transcript).
    const n = runningAgents().length;
    html += n ? `<button type="button" class="typing bg-agents" aria-haspopup="menu">⧗ ${esc(bgLabel(st.background))} <span class="chev">⌄</span></button>`
      : `<div class="typing">⧗ ${esc(bgLabel(st.background))}</div>`;
  }
  else if (st && (st.status === 'running' || st.status === 'starting')) html += `<div class="typing"><span class="dots"><span></span><span></span><span></span></span>${st.owner === 'remote' || st.owner === 'shared' ? `${appName(S.current)} is working` : 'Working on the Mac'}</div>`;
  if (!S.items.length && !S.partial && !st) html = '<div class="msg system">No messages yet.</div>';
  const open = new Set([...el.querySelectorAll('details[open]')].map((d) => d.dataset.k));
  el.innerHTML = html;
  el.querySelectorAll('details').forEach((d, n) => { d.dataset.k = n; if (open.has(String(n))) d.open = true; });
  const lm = $('#loadMore');
  if (lm) lm.onclick = () => { const h = el.scrollHeight; S.showFrom = Math.max(0, S.showFrom - 250); renderTranscript(false); el.scrollTop = el.scrollHeight - h; };
  if (scrollBottom || nearBottom) el.scrollTop = el.scrollHeight;
}

// A picture clicked in the chat opens large; arrows move through its row, Escape or a click outside closes it.
function openLightbox(img) {
  const row = [...(img.closest('.pics, .made')?.querySelectorAll('img.pic') || [img])];
  let i = Math.max(0, row.indexOf(img));
  let lb = $('#lightbox');
  if (!lb) {
    lb = document.createElement('div');
    lb.id = 'lightbox';
    lb.className = 'lightbox';
    lb.innerHTML = '<img alt="Picture"><div class="lb-bar"><span class="lb-n"></span><a class="lb-open" target="_blank" rel="noopener">Open original</a><button class="lb-close" aria-label="Close">✕</button></div>';
    document.body.appendChild(lb);
    lb.addEventListener('click', (e) => { if (e.target === lb || e.target.closest('.lb-close')) closeLightbox(); });
  }
  const show = () => {
    const src = row[i].getAttribute('src');
    lb.querySelector('img').src = src;
    lb.querySelector('.lb-open').href = src;
    lb.querySelector('.lb-n').textContent = row.length > 1 ? `${i + 1} of ${row.length}` : '';
  };
  if (lb.onkey) document.removeEventListener('keydown', lb.onkey);
  lb.onkey = (e) => {
    if (e.key === 'Escape') closeLightbox();
    else if (e.key === 'ArrowRight' && i < row.length - 1) { i++; show(); }
    else if (e.key === 'ArrowLeft' && i > 0) { i--; show(); }
  };
  document.addEventListener('keydown', lb.onkey);
  show();
  lb.classList.add('open');
}
function closeLightbox() {
  const lb = $('#lightbox');
  if (!lb) return;
  lb.classList.remove('open');
  document.removeEventListener('keydown', lb.onkey);
  lb.onkey = null;
  lb.querySelector('img').removeAttribute('src');
}
$('#transcript').addEventListener('click', (e) => {
  const img = e.target.closest('img.pic');
  if (img) { e.preventDefault(); openLightbox(img); }
});

// ---------- live events ----------
function connectSession(id) {
  S.es?.close();
  const es = new EventSource(`/api/events?session=${enc(id)}${TOKEN ? '&token=' + encodeURIComponent(TOKEN) : ''}`);
  S.es = es;
  es.addEventListener('transcript', (e) => {
    const d = JSON.parse(e.data);
    if (d.id !== S.current?.id) return;
    // `from` = first changed item; everything after it is replaced (tool rows update in place).
    if (d.from <= S.items.length) S.items.splice(d.from, Infinity, ...d.items);
    else { refreshTranscript(false); return; }
    if (S.showFrom > S.items.length) S.showFrom = Math.max(0, S.items.length - 250);
    if (d.items.some((x) => x.kind === 'assistant')) S.partial = '';
    if (d.items.some((x) => x.kind === 'user')) setSuggestion(null);
    renderTranscript(false);
  });
  es.addEventListener('agents', (e) => {
    const d = JSON.parse(e.data);
    if (d.id !== S.current?.id) return;
    S.agents = new Map((d.agents || []).map((a) => [a.id, a]));
    renderTranscript(false);
  });
  es.addEventListener('waiting', (e) => {
    const d = JSON.parse(e.data);
    if (d.id !== S.current?.id) return;
    S.waiting = d.items || []; renderWaiting();
  });
  es.addEventListener('suggestion', (e) => {
    const d = JSON.parse(e.data);
    if (d.id === S.current?.id && !isWorking()) setSuggestion(d.text);
  });
  es.addEventListener('partial', (e) => {
    const d = JSON.parse(e.data);
    // The same text again changes nothing (older servers send an empty one for each step a sub-agent takes).
    if (d.id !== S.current?.id || (d.text || '') === (S.partial || '')) return;
    S.partial = d.text; renderTranscript(false);
  });
  es.addEventListener('state', (e) => {
    const d = JSON.parse(e.data);
    if (d.id !== S.current?.id) return;
    S.runner = { ...(S.runner || {}), state: d.state, background: d.background, compacting: !!d.compacting, ...(d.model ? { model: d.model } : {}), ...(d.permissionMode ? { permissionMode: d.permissionMode } : {}) };
    if (d.state === 'closed') { S.runner = null; loadSessions(true); }
    if (isWorking()) setSuggestion(null); else setTimeout(fetchSuggestion, 400);
    renderChatHeader(); renderTranscript(false);
  });
  es.addEventListener('result', (e) => {
    const d = JSON.parse(e.data);
    if (d.id !== S.current?.id) return;
    if (d.isError && d.text) showNotice(`${appName(S.current)} stopped: ${esc(d.text)}`, true);
    setTimeout(() => refreshTranscript(false), 600);
  });
  es.addEventListener('error', (e) => {
    if (!e.data) return;
    const d = JSON.parse(e.data);
    if (d.id !== S.current?.id) return;
    showNotice(`<b>Error:</b> <span class="mono">${esc(d.message)}</span>`, true);
    checkAuth();
  });
  hookApprovalEvents(es);
}
function connectGlobal() {
  S.globalEs?.close();
  const es = new EventSource(`/api/events${TOKEN ? '?token=' + encodeURIComponent(TOKEN) : ''}`);
  S.globalEs = es;
  let t = null;
  es.addEventListener('sessions', () => { clearTimeout(t); t = setTimeout(() => loadSessions(true), 400); });
  hookApprovalEvents(es);
  es.onerror = () => { $('#hostName').textContent = 'Reconnecting…'; };
  let opened = false;
  es.onopen = () => {
    api('/api/info').then((d) => { $('#hostName').textContent = d.host.replace(/\.local$/, ''); }).catch(() => {});
    // Back after a drop: the Mac's server may have restarted with other apps (say a Claude account turned on).
    if (opened) loadProviders().then(() => { renderList(); if (S.current) { renderModeOptions(); renderChatHeader(); } });
    opened = true;
    syncApprovals();
  };
}
// Both event streams replay pending prompts. Keep one card per request, including its
// unsent inputs, until the Mac confirms an answer. Never persist answers in storage.
const approvalCards = new Map();
const completedApprovals = new Map();
let approvalSync = 0;

function addApproval(a) {
  const previous = S.approvals.get(a.id);
  // Older Macs reused numeric IDs after restarting. Their timestamps distinguish prompts.
  if (completedApprovals.has(a.id) && completedApprovals.get(a.id) === a.at) return false;
  if (previous && (previous.at ?? 0) >= (a.at ?? 0)) return false;
  approvalCards.get(a.id)?.remove();
  approvalCards.delete(a.id);
  S.approvals.set(a.id, a);
  return true;
}

function finishApproval({ id, sessionId, at }) {
  const current = S.approvals.get(id);
  if (current && ((sessionId && current.sessionId !== sessionId) || (at != null && at !== current.at))) return;
  completedApprovals.set(id, at ?? current?.at ?? completedApprovals.get(id));
  if (completedApprovals.size > 256) completedApprovals.delete(completedApprovals.keys().next().value);
  S.approvals.delete(id);
  approvalCards.get(id)?.remove();
  approvalCards.delete(id);
}

// A delayed snapshot must not undo a more recent live event or a completed answer.
async function syncApprovals() {
  const request = ++approvalSync;
  const before = new Map(S.approvals);
  let d;
  try { d = await api('/api/approvals', { quiet: true }); } catch { return; }
  if (request !== approvalSync || !Array.isArray(d.approvals)) return;
  const waiting = new Set(d.approvals.map(a => a.id));
  for (const [id, a] of before) {
    if (S.approvals.get(id) === a && !waiting.has(id)) finishApproval(a);
  }
  for (const a of d.approvals) addApproval(a);
  renderApprovals();
  renderList();
}

function hookApprovalEvents(es) {
  es.addEventListener('approval', e => {
    const a = JSON.parse(e.data);
    if (!addApproval(a)) return;
    renderApprovals();
    renderList();
    notify(a);
  });
  es.addEventListener('approval_done', e => {
    finishApproval(JSON.parse(e.data));
    renderApprovals();
    renderList();
  });
}

function approvalCard(a) {
  if (approvalCards.has(a.id)) return approvalCards.get(a.id);
  const template = document.createElement('template');
  template.innerHTML = approvalHTML(a);
  const card = template.content.firstElementChild;
  card.querySelectorAll('[data-act]').forEach(b => b.onclick = () => answerApproval(card, b.dataset.act));
  card.querySelectorAll('.opts button').forEach(b => b.onclick = () => {
    const q = b.closest('.q');
    if (q.dataset.multi !== '1') q.querySelectorAll('.opts button').forEach(x => x.classList.remove('on'));
    b.classList.toggle('on');
  });
  const status = document.createElement('div');
  status.setAttribute('role', 'status');
  card.append(status);
  approvalCards.set(a.id, card);
  return card;
}

function renderApprovals() {
  const here = [...S.approvals.values()].filter(a => a.sessionId === S.current?.id);
  const other = [...S.approvals.values()].filter(a => a.sessionId !== S.current?.id);
  const box = $('#approvals');
  for (const card of [...box.children]) {
    if (S.approvals.get(card.dataset.id)?.sessionId !== S.current?.id) card.remove();
  }
  for (const a of here) {
    const card = approvalCard(a);
    if (card.parentNode !== box) box.append(card);
  }
  const ban = $('#approvalBanner');
  if (other.length) {
    const titles = other.map((a) => S.sessions.find((s) => s.id === a.sessionId)?.title || 'a chat');
    ban.innerHTML = `⚠︎ ${other.length} approval${other.length > 1 ? 's' : ''} waiting: ${esc(titles[0])}${other.length > 1 ? ' and more' : ''}`;
    ban.onclick = () => openSession(other[0].sessionId);
    ban.classList.remove('hidden');
  } else ban.classList.add('hidden');
  document.title = S.approvals.size ? `(${S.approvals.size}) Omni` : 'Omni';
}
// The kind of box: 'permission', 'question', 'plan' or 'form' (older Macs send only the tool).
const boxKind = (a) => a.kind || (a.tool === 'AskUserQuestion' ? 'question' : a.tool === 'ExitPlanMode' ? 'plan' : 'permission');
function approvalHTML(a) {
  const kind = boxKind(a), app = appOf({ id: a.sessionId });
  if (kind === 'question' && Array.isArray(a.input?.questions)) {
    return `<div class="approval" data-id="${esc(a.id)}"><h4>${a.title && !isClaude(app) ? esc(a.title) : `${appName(app)} has a question`}</h4>
      ${a.input.questions.map((q, qi) => `<div class="q" data-q="${qi}" data-multi="${q.multiSelect ? 1 : 0}">
        <div class="qh">${esc(q.question)}${q.multiSelect ? ' <small class="muted">Pick any</small>' : ''}</div>
        <div class="opts">${(q.options || []).map((o) => `<button type="button" data-label="${esc(o.label)}">${esc(o.label)}<small>${esc(o.description || '')}</small></button>`).join('')}</div>
        <input class="other" type="${q.secret ? 'password' : 'text'}" autocomplete="off" placeholder="${(q.options || []).length ? 'Or type your own answer' : 'Your answer'}">
      </div>`).join('')}
      <div class="btns"><button data-act="deny">Skip</button><button class="primary" data-act="answer">Send answer</button></div></div>`;
  }
  if (kind === 'plan') {
    return `<div class="approval" data-id="${esc(a.id)}"><h4>Claude's plan is ready</h4>
      <div class="md" style="max-height:300px;overflow:auto;margin-bottom:10px">${md(a.input?.plan || '')}</div>
      <div class="btns"><button data-act="replan">Keep planning</button><button class="primary" data-act="allow">Approve plan</button></div>
      ${isClaude(app) ? '<div class="more"><button data-act="acceptEdits">Approve, then auto-accept edits</button></div>' : ''}</div>`;
  }
  if (kind === 'form') {
    const i = a.input || {};
    const page = i.mode === 'url';
    const link = webPage(i.url);
    return `<div class="approval" data-id="${esc(a.id)}"><h4>${esc(a.title || `${i.server || 'A tool'} is asking`)}</h4>
      ${i.message ? `<p>${esc(i.message)}</p>` : ''}
      ${page ? `${link ? `<p class="muted mono">${esc(link.host)}</p>` : `<p class="muted">The tool's link isn't a web page, so it can't be opened from here.</p>`}<div class="btns"><button data-act="cancel">Cancel</button>${link ? '<button class="primary" data-act="open">Open page</button>' : ''}</div>`
        : `<div class="form">${formFieldsHTML(i.schema)}</div><div class="btns"><button data-act="deny">Decline</button><button class="primary" data-act="form">Send</button></div>`}</div>`;
  }
  const title = a.title || `${appName(app)} wants to use ${a.tool}`;
  return `<div class="approval" data-id="${esc(a.id)}"><h4>${esc(title)}</h4>
    <pre>${esc(a.summary)}</pre>${a.blockedPath ? `<p class="muted mono">${esc(a.blockedPath)}</p>` : ''}
    <div class="btns"><button data-act="deny">Deny</button>${a.canAlways ? `<button data-act="always">${esc(a.alwaysLabel || 'Always allow')}</button>` : ''}<button class="primary" data-act="allow">Allow</button></div>
    ${(a.choices || []).length ? `<div class="more">${a.choices.map((c) => `<button data-act="${esc(c.id)}">${esc(c.label)}</button>`).join('')}</div>` : ''}</div>`;
}
/// A page a tool wants opened, only if it's a web page (http or https); never javascript:, file: or an app's link.
function webPage(u) {
  try { const url = new URL(String(u || '')); return url.protocol === 'https:' || url.protocol === 'http:' ? url : null; } catch { return null; }
}
/// A field's choices as [value, label]: `enum` (with `enumNames`), or `oneOf` / `anyOf` of { const, title }.
function fieldOptions(s = {}) {
  if (Array.isArray(s.enum)) return s.enum.map((v, i) => [String(v), String(s.enumNames?.[i] ?? v)]);
  return (s.oneOf || s.anyOf || []).filter((o) => o && o.const != null).map((o) => [String(o.const), String(o.title ?? o.const)]);
}
/// A tool's form (an MCP server asking for details), required fields first.
function formFieldsHTML(schema) {
  const req = new Set(schema?.required || []);
  const props = Object.entries(schema?.properties || {}).sort(([x], [y]) => (req.has(y) - req.has(x)) || x.localeCompare(y));
  return props.map(([key, s = {}]) => {
    const k = esc(key), title = esc(s.title || key) + (req.has(key) ? ' *' : '');
    const desc = s.description ? `<small class="muted">${esc(s.description)}</small>` : '';
    if (s.type === 'boolean') return `<label class="field check"><input type="checkbox" data-key="${k}" data-type="boolean"${s.default ? ' checked' : ''}> ${title}</label>${desc}`;
    if (s.type === 'array') {
      return `<div class="field" data-key="${k}" data-type="array"><div class="qh">${title}</div>${fieldOptions(s.items).map(([v, l]) =>
        `<label class="check"><input type="checkbox" value="${esc(v)}"${(s.default || []).includes(v) ? ' checked' : ''}> ${esc(l)}</label>`).join('')}${desc}</div>`;
    }
    const opts = fieldOptions(s);
    if (opts.length) {
      return `<label class="field"><div class="qh">${title}</div><select data-key="${k}" data-type="string"><option value="">Choose…</option>${opts.map(([v, l]) =>
        `<option value="${esc(v)}"${s.default === v ? ' selected' : ''}>${esc(l)}</option>`).join('')}</select>${desc}</label>`;
    }
    const num = s.type === 'number' || s.type === 'integer';
    const type = num ? 'number' : s.format === 'email' ? 'email' : s.format === 'uri' ? 'url' : s.format === 'date' ? 'date' : 'text';
    return `<label class="field"><div class="qh">${title}</div><input data-key="${k}" data-type="${esc(s.type || 'string')}" type="${type}"${num ? ` step="${s.type === 'integer' ? 1 : 'any'}"` : ''} value="${esc(s.default ?? '')}">${desc}</label>`;
  }).join('');
}
/// A form's values: switches always, everything else once it's filled in.
function formContent(card) {
  const out = {};
  card.querySelectorAll('.form [data-key]').forEach((el) => {
    const key = el.dataset.key, type = el.dataset.type;
    if (type === 'boolean') out[key] = el.checked;
    else if (type === 'array') { const v = [...el.querySelectorAll('input:checked')].map((x) => x.value); if (v.length) out[key] = v; }
    else if (type === 'number' || type === 'integer') { const n = parseFloat(el.value); if (Number.isFinite(n)) out[key] = type === 'integer' ? Math.round(n) : n; }
    else if (el.value.trim()) out[key] = el.value.trim();
  });
  return out;
}
async function answerApproval(card, act) {
  const id = card.dataset.id;
  const a = S.approvals.get(id);
  if (!a || approvalCards.get(id) !== card || card.getAttribute('aria-busy') === 'true') return;
  const app = appName({ id: a.sessionId });
  const body = { decision: act === 'answer' || act === 'form' || act === 'open' ? 'allow' : act === 'replan' ? 'deny' : act };
  if (act === 'answer') {
    const answers = {}, answerLists = {};
    card.querySelectorAll('.q').forEach((q) => {
      const qd = a.input.questions[+q.dataset.q];
      const picked = [...q.querySelectorAll('.opts button.on')].map((b) => b.dataset.label);
      const other = q.querySelector('.other').value.trim();
      // Several picks go back together; your own words replace a single pick.
      const list = qd.multiSelect ? [...picked, ...(other ? [other] : [])] : other ? [other] : picked;
      answers[qd.question] = list.join(', ') || '[No preference]';
      answerLists[qd.question] = list;
    });
    body.answers = answers; body.answerLists = answerLists;
  }
  if (act === 'form') {
    body.content = formContent(card);
    const missing = (a.input?.schema?.required || []).filter((k) => body.content[k] === undefined);
    if (missing.length) return alert(`Fill in: ${missing.map((k) => a.input.schema.properties?.[k]?.title || k).join(', ')}`);
  }
  if (act === 'open') {
    const link = webPage(a.input?.url);
    if (!link) return;
    window.open(link.href, '_blank', 'noopener,noreferrer');
  }
  if (act === 'replan') {
    const why = prompt('What should change in the plan? (optional)', '');
    if (why === null) return;
    body.message = why.trim() || 'Keep planning.';
  }
  if (act === 'deny' && boxKind(a) === 'permission') {
    const why = prompt(`Tell ${app} what to do instead (optional):`, '');
    if (why === null) return;
    if (why) body.message = why;
  }
  body.sessionId = a.sessionId;
  const status = card.querySelector('[role=status]');
  const setSending = busy => {
    card.setAttribute('aria-busy', String(busy));
    card.querySelectorAll('button, input, select, textarea').forEach(el => el.disabled = busy);
  };
  setSending(true);
  status.className = 'muted';
  status.textContent = 'Sending answer…';
  try {
    const response = await api(`/api/approvals/${enc(id)}`, { body });
    if (response.ok !== true) throw new Error('The Mac did not confirm the answer.');
  } catch (error) {
    if (S.approvals.get(id) !== a) return; // already settled by the stream
    if (error.status !== 404) {
      setSending(false);
      status.className = 'err';
      status.textContent = `Couldn’t confirm your answer. ${error.message} Try again.`;
      syncApprovals();
      return;
    }
  }
  finishApproval(a);
  renderApprovals();
  renderList();
}
function notify(a) {
  if (navigator.vibrate) navigator.vibrate(120);
  if (document.visibilityState === 'visible' && a.sessionId === S.current?.id) return;
  if ('Notification' in window && Notification.permission === 'granted') {
    try {
      const n = new Notification(`${appName({ id: a.sessionId })} needs you`, { body: a.title || a.tool, tag: 'cr-' + a.id });
      n.onclick = () => { window.focus(); openSession(a.sessionId); };
    } catch {}
  }
}

// ---------- sending ----------
const input = $('#input');
input.addEventListener('input', autosize);
function autosize() { input.style.height = 'auto'; input.style.height = Math.min(input.scrollHeight, 180) + 'px'; }
input.addEventListener('keydown', (e) => {
  if (e.key === 'Tab' && !e.shiftKey && acceptSuggestion()) { e.preventDefault(); return; }
  if (e.key === 'Enter' && !e.shiftKey && !e.isComposing && matchMedia('(hover: hover)').matches) { e.preventDefault(); $('#composer').requestSubmit(); }
});
$('#composer').onsubmit = (e) => { e.preventDefault(); sendMessage({}); };
let swipeFrom = null;
input.addEventListener('touchstart', (e) => { const t = e.touches[0]; swipeFrom = S.suggestion && !input.value ? { x: t.clientX, y: t.clientY } : null; }, { passive: true });
input.addEventListener('touchend', (e) => {
  const t = e.changedTouches[0];
  if (swipeFrom && t.clientX - swipeFrom.x > 50 && Math.abs(t.clientY - swipeFrom.y) < 40) acceptSuggestion();
  swipeFrom = null;
});
async function sendMessage(extra) {
  const text = input.value.trim();
  if (!text && !S.attachments.length) return;
  if (!S.current) return;
  const id = S.current.id;
  const images = S.attachments.map((a) => ({ type: a.type, data: a.data }));
  $('#sendBtn').disabled = true;
  try {
    const d = await api(`/api/sessions/${enc(id)}/send`, { body: { text, images, clientId: S.pendingClientId || (S.pendingClientId = crypto.randomUUID?.() || String(Math.random())), ...(S.pendingMode ? { permissionMode: S.pendingMode } : {}), ...extra } });
    S.pendingClientId = null;
    input.value = ''; autosize(); S.attachments = []; renderAttachments(); hideNotice(); setSuggestion(null);
    if (d.waiting) { refreshTranscript(false); return; }   // busy on the Mac: it waits there (see renderWaiting)
    S.items.push({ kind: 'user', text, images: images.length });
    if (d.id !== id) { await loadSessions(true); openSession(d.id); return; }
    S.runner = { ...(S.runner || {}), state: 'running' };
    renderChatHeader(); renderTranscript(true);
    loadSessions(true);
  } catch (e) {
    if (e.status === 409 && e.data?.error === 'open_elsewhere') {
      showNotice(`${esc(e.data.message)} To answer from here, the Mac app lets go of it (it picks the chat back up, with these messages, the next time you type in it there).
        <div class="btns"><button class="primary" id="takeBtn">Take over and send</button><button id="forkBtn">Send as a copy</button></div>`);
      $('#takeBtn').onclick = () => sendMessage({ takeover: true });
      $('#forkBtn').onclick = () => sendMessage({ fork: true });
    } else if (e.status === 409) {
      showNotice(`${esc(e.data?.message || 'Busy')}<div class="btns"><button id="forkBtn">Send as a copy</button></div>`);
      $('#forkBtn').onclick = () => sendMessage({ fork: true });
    } else showNotice(esc(e.message), true);
  } finally { $('#sendBtn').disabled = false; }
}
// Messages sent while the chat was working on the Mac wait there and go out when that turn ends.
// One that couldn't be sent is out of the queue: it shows with why, its text kept, to Retry or Dismiss.
function renderWaiting() {
  const all = S.waiting || [];
  if (!all.length) { if ($('#notice').dataset.waiting) { delete $('#notice').dataset.waiting; hideNotice(); } return; }
  const failed = all.filter((x) => x.failed ?? !!x.error), w = all.filter((x) => !(x.failed ?? !!x.error));
  showNotice(failed.map((x) => `<div>Couldn't send: ${esc(x.error || 'unknown error')}</div>
      <div class="btns"><span style="flex:1">${esc(x.text || '(photos)')}</span><button data-cancel="${esc(x.qid)}">Dismiss</button><button class="primary" data-retry="${esc(x.qid)}">Retry</button></div>`).join('') +
    (w.length ? `${w.length === 1 ? 'Your message' : `${w.length} messages`} will send when ${appName(S.current)} finishes on the Mac:` +
      w.map((x) => `<div class="btns"><span style="flex:1">${esc(x.text || '(photos)')}</span><button data-cancel="${esc(x.qid)}">Cancel</button></div>`).join('') +
      `<div class="btns"><button class="primary" id="sendNowBtn">Stop the Mac and send now</button></div>` : ''), failed.length > 0);
  $('#notice').dataset.waiting = '1';
  const id = S.current.id;
  const act = (body) => api(`/api/sessions/${enc(id)}/waiting`, { body }).catch((e) => showNotice(esc(e.message), true));
  if ($('#sendNowBtn')) $('#sendNowBtn').onclick = () => act({ do: 'now' });
  for (const b of $('#notice').querySelectorAll('[data-retry]')) b.onclick = () => act({ do: 'retry', qid: b.dataset.retry });
  for (const b of $('#notice').querySelectorAll('[data-cancel]')) b.onclick = () => api(`/api/sessions/${enc(id)}/waiting`, { body: { do: 'cancel', qid: b.dataset.cancel } }).catch(() => {});
}
function showNotice(html, err) { const n = $('#notice'); n.innerHTML = html; n.classList.toggle('err', !!err); n.classList.remove('hidden'); }
function hideNotice() { $('#notice').classList.add('hidden'); }

$('#stopBtn').onclick = () => S.current && api(`/api/sessions/${enc(S.current.id)}/interrupt`, { body: {} }).catch(() => {});
$('#menuBtn').onclick = (e) => {
  e.stopPropagation();
  // Terminal opens only from a chat: a new one in its folder, or one already open on the Mac.
  $('#termHereBtn').classList.toggle('hidden', !T.supported || !S.current?.cwd);
  const showList = () => $('#termListBtn').classList.toggle('hidden', !T.supported || !T.list.length);
  showList();
  $('#chatMenu').classList.toggle('hidden');
  if (T.supported && !$('#chatMenu').classList.contains('hidden')) loadTerminals().then(showList);
};
$('#termHereBtn').onclick = () => { $('#chatMenu').classList.add('hidden'); if (S.current?.cwd) openTerminal(S.current.cwd); };
$('#termListBtn').onclick = () => { $('#chatMenu').classList.add('hidden'); pickTerminal(); };
document.addEventListener('click', (e) => {
  const b = e.target.closest('.codebox .copy');
  if (!b) return;
  const text = b.parentElement.querySelector('code').textContent;
  const done = () => { b.textContent = 'Copied'; b.classList.add('ok'); setTimeout(() => { b.textContent = 'Copy'; b.classList.remove('ok'); }, 1500); };
  if (navigator.clipboard?.writeText) navigator.clipboard.writeText(text).then(done, () => {});
  else { const t = document.createElement('textarea'); t.value = text; document.body.appendChild(t); t.select(); document.execCommand('copy'); t.remove(); done(); }
});
document.addEventListener('click', (e) => { if (!e.target.closest('#chatMenu') && !e.target.closest('#menuBtn')) $('#chatMenu').classList.add('hidden'); });
function renderModeOptions() {
  const a = appOf(S.current);
  const p = providerInfo(a) || { modes: [] };
  $('#modeLabel').firstChild.textContent = 'Permissions\n';
  $('#modeSel').innerHTML = (p.modes || []).map((m) => `<option value="${esc(m.id)}">${esc(m.label)}</option>`).join('');
  $('#modeLabel').classList.toggle('hidden', !(p.modes || []).length);
  const models = switchableModels(a);
  $('#modelSel').innerHTML = models.map((m) => `<option value="${esc(m.id)}">${esc(m.label)}</option>`).join('');
  $('#modelLabel').classList.toggle('hidden', !models.length);
}
$('#modeSel').onchange = async (e) => {
  const mode = e.target.value;
  S.pendingMode = mode; // sent with the next message, so it sticks even if nothing is running yet
  S.current.permissionMode = mode;
  // Claude, Codex and Forge change a running session.
  if ((S.runner && S.runner.state !== 'closed' && !S.runner.shared))
    await api(`/api/sessions/${enc(S.current.id)}/mode`, { body: { permissionMode: mode } }).catch(() => {});
};
// The Mac keeps the pick for the chat: the next message (from here, the phone or the Mac) uses it.
$('#modelSel').onchange = async (e) => {
  const model = e.target.value;
  if (!model || !S.current) return;
  S.current.chosenModel = model;
  renderChatHeader();
  await api(`/api/sessions/${enc(S.current.id)}/model`, { body: { model } }).catch((err) => showNotice(esc(err.message), true));
};
$('#renameBtn').onclick = async () => {
  const t = prompt(isClaude(appOf(S.current)) ? 'Rename chat (shown in Omni):' : `Rename chat (also renames it in ${appName(S.current)}):`, S.current.title);
  if (!t) return;
  await api(`/api/sessions/${enc(S.current.id)}/rename`, { body: { title: t } });
  S.current.title = t; renderChatHeader(); loadSessions(true);
};
$('#copyIdBtn').onclick = () => { navigator.clipboard?.writeText(S.current.id.replace(/^(codex|forge):/, '')); $('#chatMenu').classList.add('hidden'); };
$('#releaseBtn').onclick = async () => { await api(`/api/sessions/${enc(S.current.id)}/release`, { body: {} }); S.runner = null; renderChatHeader(); $('#chatMenu').classList.add('hidden'); };

// attachments
$('#fileIn').onchange = async (e) => {
  for (const f of e.target.files) {
    const data = await shrinkImage(f);
    S.attachments.push(data);
  }
  e.target.value = '';
  renderAttachments();
};
function shrinkImage(file) {
  return new Promise((resolve, reject) => {
    const img = new Image();
    img.onload = () => {
      const max = 1800, k = Math.min(1, max / Math.max(img.width, img.height));
      const c = document.createElement('canvas'); c.width = Math.round(img.width * k); c.height = Math.round(img.height * k);
      c.getContext('2d').drawImage(img, 0, 0, c.width, c.height);
      const url = c.toDataURL('image/jpeg', 0.85);
      resolve({ type: 'image/jpeg', data: url.split(',')[1], url });
      URL.revokeObjectURL(img.src);
    };
    img.onerror = reject;
    img.src = URL.createObjectURL(file);
  });
}
function renderAttachments() {
  const row = $('#attachRow');
  row.classList.toggle('hidden', !S.attachments.length);
  row.innerHTML = S.attachments.map((a, i) => `<div class="thumb"><img src="${a.url}"><button type="button" data-i="${i}">✕</button></div>`).join('');
  row.querySelectorAll('button').forEach((b) => b.onclick = () => { S.attachments.splice(+b.dataset.i, 1); renderAttachments(); });
}

// ---------- sheets ----------
function openSheet(html) { $('#sheetCard').innerHTML = html; $('#sheet').classList.remove('hidden'); }
function closeSheet() { $('#sheet').classList.add('hidden'); }
$('#sheet').onclick = (e) => { if (e.target.id === 'sheet') closeSheet(); };

$('#newBtn').onclick = async () => {
  const [f, provs] = await Promise.all([api('/api/folders').catch(() => ({ folders: [], home: '' })), loadProviders()]);
  let chosen = f.folders[0] || f.home;
  let app = S.app !== 'all' && provs.some((p) => p.id === S.app && p.available) ? S.app : 'claude';
  openSheet(`<h3>New chat</h3>
    <div class="app-pick" id="nApp">${provs.map((p) => `<button type="button" data-p="${p.id}" ${p.available ? '' : `disabled title="${esc(p.error || 'Not available')}"`}><span class="pdot ${appClass(p.id)}"></span>${esc(p.short || p.name)}</button>`).join('')}</div>
    <label>Folder<input id="nFolder" value="${esc(chosen)}" autocapitalize="off" spellcheck="false"></label>
    <div class="folder-list" id="nFolders"></div>
    <div class="row">
      <label>Model<select id="nModel"></select></label>
      <label><span id="nModeL">Permissions</span><select id="nMode"></select></label>
    </div>
    <label>Message<textarea id="nText"></textarea></label>
    <div class="btns"><button id="nCancel">Cancel</button><button class="primary" id="nGo">Start</button></div>`);
  const pickApp = (id) => {
    app = id;
    const p = provs.find((x) => x.id === id);
    $('#nApp').querySelectorAll('button').forEach((b) => b.classList.toggle('on', b.dataset.p === id));
    $('#nModel').innerHTML = (p.models || []).map((m) => `<option value="${esc(m.id)}">${esc(m.label)}</option>`).join('');
    $('#nMode').innerHTML = (p.modes || []).map((m) => `<option value="${esc(m.id)}">${esc(m.label)}</option>`).join('');
    if (p.defaultMode) $('#nMode').value = p.defaultMode;
    $('#nModeL').textContent = 'Permissions';
    $('#nText').placeholder = `What should ${p.name} do?`;
  };
  $('#nApp').onclick = (e) => { const b = e.target.closest('button'); if (b && !b.disabled) pickApp(b.dataset.p); };
  pickApp(app);
  const fl = $('#nFolders');
  const showRecent = () => {
    fl.innerHTML = `<div class="up" data-browse="${esc($('#nFolder').value || f.home)}">📁 Browse…</div>` +
      f.folders.map((x) => `<div data-f="${esc(x)}" class="${x === $('#nFolder').value ? 'on' : ''}">${esc(shortPath(x))}</div>`).join('');
  };
  const browse = async (dir) => {
    const d = await api('/api/browse?dir=' + encodeURIComponent(dir)).catch((e) => ({ error: e.message }));
    if (d.error) return;
    $('#nFolder').value = d.dir;
    fl.innerHTML = `<div class="up" data-recent="1">★ Recent folders</div>` + (d.dir !== '/' ? `<div class="up" data-browse="${esc(d.parent)}">↑ ${esc(shortPath(d.parent))}</div>` : '') +
      `<div class="on">${esc(shortPath(d.dir))}</div>` + d.dirs.map((x) => `<div data-browse="${esc(d.dir.replace(/\/$/, '') + '/' + x)}">📁 ${esc(x)}</div>`).join('');
  };
  fl.onclick = (e) => {
    const t = e.target.closest('div'); if (!t) return;
    if (t.dataset.recent) return showRecent();
    if (t.dataset.browse) return browse(t.dataset.browse);
    if (t.dataset.f) { $('#nFolder').value = t.dataset.f; showRecent(); }
  };
  showRecent();
  $('#nCancel').onclick = closeSheet;
  $('#nGo').onclick = async () => {
    const text = $('#nText').value.trim();
    if (!text) { $('#nText').focus(); return; }
    $('#nGo').disabled = true;
    try {
      const d = await api('/api/sessions/new', { body: { provider: app, cwd: $('#nFolder').value.trim(), text, model: $('#nModel').value || undefined, permissionMode: $('#nMode').value } });
      closeSheet();
      await loadSessions(true);
      openSession(d.id);
    } catch (e) { alert(e.message); $('#nGo').disabled = false; }
  };
  setTimeout(() => $('#nText').focus(), 50);
};

$('#settingsBtn').onclick = async () => {
  const [a, mac] = await Promise.all([api('/api/auth').catch(() => ({})), api('/api/settings').catch(() => null)]);
  const canNotify = 'Notification' in window;
  openSheet(`<h3>Settings</h3>
    <div><b>Claude account on this Mac:</b> ${a.loggedIn ? `<span style="color:var(--ok)">signed in</span> <span class="muted">(${esc(a.method || '')})</span>` : '<span style="color:var(--warn)">not signed in</span>'}</div>
    ${a.loggedIn ? '' : '<button class="primary" id="sLogin">Sign in to Claude</button>'}
    <div id="sLoginBox"></div>
    ${mac ? `<label class="check"><input type="checkbox" id="sSuggest"${mac.suggestions ? ' checked' : ''}> Suggest my next message (Claude)</label>
    <div class="muted">Claude Code guesses what you'll say next after each reply, shown gray in the message box. Each guess is an extra request on your Claude plan. Starts with the next message.</div>` : ''}
    ${canNotify ? `<div><b>Alerts:</b> ${Notification.permission === 'granted' ? 'on' : `<button id="sNotify">Turn on approval alerts</button>`}</div>` : '<div class="muted">Alerts need the HTTPS address (see README) and Add to Home Screen.</div>'}
    <div class="muted">Add this page to your Home Screen for a full-screen app.</div>
    <div class="btns"><button id="sForget">Forget this device</button><button class="primary" id="sClose">Done</button></div>`);
  $('#sClose').onclick = closeSheet;
  $('#sForget').onclick = async () => { localStorage.removeItem('cr_token'); await fetch('/api/forget', { method: 'POST', headers: TOKEN ? { 'x-token': TOKEN } : {} }).catch(() => {}); location.reload(); };
  if ($('#sNotify')) $('#sNotify').onclick = async () => { await Notification.requestPermission(); closeSheet(); };
  if ($('#sLogin')) $('#sLogin').onclick = startLogin;
  if ($('#sSuggest')) $('#sSuggest').onchange = async (e) => {
    try { e.target.checked = (await api('/api/settings', { body: { suggestions: e.target.checked } })).suggestions; }
    catch (err) { e.target.checked = !e.target.checked; alert(err.message); }
  };
};
async function startLogin() {
  const box = $('#sLoginBox');
  box.innerHTML = '<p class="muted">Starting sign-in…</p>';
  const d = await api('/api/auth/login', { body: {} }).catch((e) => ({ error: e.message }));
  if (!d.url) { box.innerHTML = `<p class="err">Couldn't get a sign-in link.</p><pre class="mono">${esc(d.output || d.error || '')}</pre>`; return; }
  box.innerHTML = `<p>1. <a href="${esc(d.url)}" target="_blank" rel="noopener">Open the Claude sign-in page</a> and approve.</p>
    <p>2. Paste the code it shows you:</p>
    <div class="row"><input id="sCode" placeholder="Code" autocapitalize="off" autocomplete="off"><button class="primary" id="sCodeGo" style="flex:none">Finish</button></div>`;
  $('#sCodeGo').onclick = async () => {
    const r = await api('/api/auth/code', { body: { code: $('#sCode').value } }).catch((e) => ({ error: e.message }));
    box.innerHTML = r.loggedIn ? '<p style="color:var(--ok)">Signed in. You\'re all set.</p>' : `<p class="err">Not signed in yet.</p><pre class="mono">${esc(r.login?.output || r.error || '')}</pre>`;
    checkAuth();
  };
}
async function checkAuth() {
  const a = await api('/api/auth').catch(() => null);
  S.auth = a;
  const b = $('#authBanner');
  if (a && !a.loggedIn) {
    b.innerHTML = 'Reading chats works, but sending needs this Mac\'s Claude Code sign-in. <br><button class="primary sm" id="bLogin">Sign in</button>';
    b.classList.remove('hidden');
    $('#bLogin').onclick = () => { $('#settingsBtn').click(); setTimeout(() => $('#sLogin')?.click(), 300); };
  } else b.classList.add('hidden');
}

// ---------- boot ----------
async function boot() {
  // No saved key (e.g. a fresh Home Screen app)? The login cookie may still let us in.
  try { await api('/api/info', { quiet: !TOKEN }); } catch { return; }
  $('#pair').classList.add('hidden');
  $('#app').classList.remove('hidden');
  await loadSessions(true);
  connectGlobal();
  checkAuth();
  loadProviders().then(() => { renderList(); if (S.current) { renderModeOptions(); renderChatHeader(); } });
  const m = location.hash.match(/c=([^&]+)/);
  if (m) openSession(decodeURIComponent(m[1]), { push: false });
  loadTerminals().then(() => {
    const t = location.hash.match(/^#t=([\w-]+)/);
    if (t && !S.current) showTerminal(t[1], { push: false });
  });
  setInterval(() => loadSessions(false), 10000);
  setInterval(renderList, 60000);
}
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && !$('#app').classList.contains('hidden')) {
    loadSessions(true);
    if (S.current) { connectSession(S.current.id); refreshTranscript(false); }
    if (S.globalEs?.readyState === 2) connectGlobal();
    if (T.id && !T.ws && !T.ended) connectTerm();
  }
});
if ('serviceWorker' in navigator && location.protocol === 'https:') navigator.serviceWorker.register('/sw.js').catch(() => {});
boot();

// ---------- sub-agents ----------
// A chat's sub-agents get rows like the iPhone's; clicking one opens its own transcript in a panel, live while it runs.
function agentElapsed(a, now = Date.now()) {
  if (!a?.startedAt) return '';
  const end = a.state === 'running' ? now : a.endedAt;
  if (!end) return '';
  const s = Math.max(0, Math.floor((end - a.startedAt) / 1000));
  return s < 60 ? `${s}s` : s < 3600 ? `${Math.floor(s / 60)}m ${s % 60}s` : `${Math.floor(s / 3600)}h ${Math.floor(s % 3600 / 60)}m`;
}
function agentType(t) { const s = String(t || 'agent').replace(/[-_]/g, ' '); return s.charAt(0).toUpperCase() + s.slice(1); }
function activityText(name) {
  const n = String(name || '').toLowerCase();
  const has = (...w) => w.some((x) => n.includes(x));
  if (has('bash', 'shell', 'exec', 'command', 'terminal')) return 'Running a command';
  if (has('edit', 'write', 'patch', 'notebook')) return 'Editing files';
  if (has('grep', 'glob', 'search', 'find', 'list', 'ls')) return 'Searching';
  if (has('read', 'view', 'cat')) return 'Reading files';
  if (has('web', 'fetch', 'browser', 'navigate')) return 'Looking on the web';
  if (has('agent', 'task', 'workflow')) return 'Working with helpers';
  if (has('todo', 'plan')) return 'Planning';
  if (has('screenshot', 'computer', 'click', 'simulator')) return 'Using the computer';
  return 'Working';
}
function agentDetail(a) {
  const steps = a.toolUses ? `${a.toolUses} step${a.toolUses === 1 ? '' : 's'}` : '';
  const bits = [agentType(a.type)];
  if (a.state === 'running') bits.push(a.last ? activityText(a.last) : 'Starting', steps);
  else if (a.state === 'failed') bits.push('Failed');
  else if (a.state === 'stopped') bits.push('Stopped');
  else bits.push(steps);
  return bits.filter(Boolean).join(' · ');
}
const AGENT_MARK = { running: '<span class="amark spin" aria-label="Working"></span>', done: '<span class="amark ok" aria-label="Done">✓</span>',
  failed: '<span class="amark bad" aria-label="Failed">✕</span>', stopped: '<span class="amark" aria-label="Stopped">✕</span>' };
function agentHTML(it, agents) {
  const a = agents?.get(it.id) || { id: it.id, description: it.summary };
  const sum = a.state !== 'running' && a.summary ? `<span class="asum">${esc(a.summary)}</span>` : '';
  return `<button type="button" class="agent-row" data-agent="${esc(a.agentId || '')}"${a.agentId ? '' : ' disabled'}>
      ${AGENT_MARK[a.state] || '<span class="amark">○</span>'}
      <span class="abody"><span class="atop"><span class="aname">${esc(a.description || 'Agent')}</span><span class="atime"${a.state === 'running' && a.startedAt ? ` data-start="${a.startedAt}"` : ''}>${agentElapsed(a)}</span></span>
      <span class="adetail">${esc(agentDetail(a))}</span>${sum}</span><span class="chev">›</span></button>`;
}
// Running agents' times tick along.
setInterval(() => {
  for (const el of document.querySelectorAll('.atime[data-start]')) el.textContent = agentElapsed({ state: 'running', startedAt: Number(el.dataset.start) });
}, 1000);

const P = { chatId: null, agentId: null, items: [], offset: 0, stream: null, agent: null, nested: new Map(), es: null };
async function openAgent(chatId, agentId) {
  P.es?.close();
  Object.assign(P, { chatId, agentId, items: [], offset: 0, stream: null, agent: [...(S.agents?.values() || [])].find((a) => a.agentId === agentId) || null, nested: new Map() });
  $('#agentPanel').classList.remove('hidden');
  setFace($('#agentPanel'), appOf((S.sessions || []).find((x) => x.id === chatId) || { id: chatId }));
  renderAgentPanel(true);
  let d;
  try { d = await api(`/api/sessions/${enc(chatId)}/agents/${enc(agentId)}?limit=400`); } catch (e) { $('#agentBody').innerHTML = `<div class="msg system">${esc(e.message || "Couldn't load this agent.")}</div>`; return; }
  if (P.agentId !== agentId) return;
  Object.assign(P, { items: d.items, offset: d.offset || 0, stream: d.stream, agent: d.agent || P.agent, nested: new Map((d.agents || []).map((a) => [a.id, a])) });
  renderAgentPanel(true);
  const es = new EventSource(`/api/events?session=${enc(chatId)}&agent=${enc(agentId)}${TOKEN ? '&token=' + encodeURIComponent(TOKEN) : ''}`);
  P.es = es;
  es.addEventListener('transcript', (e) => {
    const x = JSON.parse(e.data);
    if (x.id !== P.stream) return;
    const rel = x.from - P.offset;
    if (rel >= 0 && rel <= P.items.length) { P.items.splice(rel, Infinity, ...x.items); renderAgentPanel(false); }
  });
  es.addEventListener('agents', (e) => {
    const x = JSON.parse(e.data);
    if (x.id === P.chatId) {
      const a = (x.agents || []).find((y) => y.agentId === P.agentId);
      if (a) { const was = P.agent; P.agent = { ...a, report: was?.report }; if (was?.state === 'running' && a.state !== 'running') openAgent(P.chatId, P.agentId); else renderAgentPanel(false); }
    } else if (x.id === P.stream) { P.nested = new Map((x.agents || []).map((a) => [a.id, a])); renderAgentPanel(false); }
  });
}
function closeAgent() { P.es?.close(); P.es = null; P.agentId = null; $('#agentPanel').classList.add('hidden'); }
function renderAgentPanel(scrollBottom) {
  const a = P.agent || {};
  $('#agentTitle').textContent = a.description || 'Agent';
  $('#agentSub').textContent = [{ running: 'Working', done: 'Done', failed: 'Failed', stopped: 'Stopped' }[a.state] || '', agentType(a.type), a.background ? 'Background' : '', agentElapsed(a)].filter(Boolean).join(' · ');
  const el = $('#agentBody');
  const near = el.scrollHeight - el.scrollTop - el.clientHeight < 120;
  const results = toolResultsMap(P.items);
  let html = P.offset ? '<div class="msg system">Earlier steps aren\'t shown.</div>' : '';
  let run = [];
  const flush = () => { if (run.length) html += toolGroupHTML(run, results); run = []; };
  for (const it of P.items) {
    if (it.kind === 'tool') { run.push(it); continue; }
    if (it.kind === 'tool_result') continue;
    flush();
    html += it.kind === 'agent' ? agentHTML(it, P.nested) : itemHTML(it, results);
  }
  flush();
  if (a.state === 'running') html += `<div class="typing"><span class="amark spin"></span>${esc(a.last ? activityText(a.last) : 'Working')}…</div>`;
  if (a.state && a.state !== 'running' && a.report) html += `<div class="agent-report"><div class="label">Report</div><div class="md">${md(a.report)}</div></div>`;
  if (!html) html = '<div class="msg system">Loading…</div>';
  const open = new Set([...el.querySelectorAll('details[open]')].map((d) => d.dataset.k));
  el.innerHTML = html;
  el.querySelectorAll('details').forEach((d, n) => { d.dataset.k = n; if (open.has(String(n))) d.open = true; });
  if (scrollBottom || near) el.scrollTop = el.scrollHeight;
}
// "Waiting on 2 agents" lists the agents still working: what each is doing and for how long. Click one to open it.
function runningAgents() {
  return [...(S.agents?.values() || [])].filter((a) => a.state === 'running').sort((a, b) => (a.startedAt || 0) - (b.startedAt || 0));
}
function closeAgentMenu() { $('#agentMenu')?.remove(); }
function openAgentMenu(btn) {
  closeAgentMenu();
  const list = runningAgents();
  if (!list.length || !S.current) return;
  const m = document.createElement('div');
  m.id = 'agentMenu';
  m.className = 'agent-menu';
  m.setAttribute('role', 'menu');
  m.innerHTML = `<div class="label">Still working</div>` + list.map((a) => `<button type="button" role="menuitem" data-agent="${esc(a.agentId || '')}"${a.agentId ? '' : ' disabled'}>
      <span class="aname">${esc(a.description || 'Agent')}</span><span class="adetail">${esc([a.last ? activityText(a.last) : 'Working', agentElapsed(a)].filter(Boolean).join(' · '))}</span></button>`).join('');
  document.body.appendChild(m);
  const r = btn.getBoundingClientRect();
  m.style.left = `${Math.max(8, Math.min(r.left, window.innerWidth - m.offsetWidth - 8))}px`;
  m.style.bottom = `${Math.max(8, window.innerHeight - r.top + 6)}px`;
  const chatId = S.current.id;
  m.onclick = (e) => { const b = e.target.closest('button[data-agent]'); if (b?.dataset.agent) { closeAgentMenu(); openAgent(chatId, b.dataset.agent); } };
}
document.addEventListener('click', (e) => {
  const btn = e.target.closest?.('.bg-agents');
  if (btn) { if ($('#agentMenu')) closeAgentMenu(); else openAgentMenu(btn); return; }
  if (!e.target.closest?.('#agentMenu')) closeAgentMenu();
});
document.addEventListener('keydown', (e) => { if (e.key === 'Escape') closeAgentMenu(); });
$('#agentClose').onclick = closeAgent;
document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && P.agentId) closeAgent(); });
document.addEventListener('click', (e) => {
  const row = e.target.closest?.('.agent-row');
  if (!row || !row.dataset.agent) return;
  const chatId = row.closest('#agentPanel') ? P.chatId : S.current?.id;
  if (chatId) openAgent(chatId, row.dataset.agent);
});

// ---------- terminal ----------
// A shell on the Mac (providers/terminal.mjs), drawn by xterm.js (public/vendor/xterm), which loads when the first
// one opens. The Mac keeps a shell running for a while after this page lets go, so coming back picks it up again.
const T = {
  supported: false, allowed: false, list: [], folder: '',
  lib: null, term: null, fit: null,
  id: null, ws: null, live: false, ended: false, retry: 0, timer: null, ctrl: false, command: '', cwd: '',
  size: Math.min(24, Math.max(9, +localStorage.getItem('cr_term_size') || 13)),
};
const termBytes = new TextEncoder();
const TERM_COLORS = ['black', 'red', 'green', 'yellow', 'blue', 'magenta', 'cyan', 'white',
  'brightBlack', 'brightRed', 'brightGreen', 'brightYellow', 'brightBlue', 'brightMagenta', 'brightCyan', 'brightWhite'];
// The iPhone app's colours (TerminalTheme), so a shell looks the same everywhere.
const TERM_DARK = ['#48484A', '#FF6B60', '#5DD36F', '#E8C26A', '#5E9EFF', '#D08CFF', '#5AC8E0', '#D1D1D6',
  '#8E8E93', '#FF8F87', '#8DE89A', '#FFDE8A', '#95BFFF', '#E2B2FF', '#8FE2F4', '#FFFFFF'];
const TERM_LIGHT = ['#1C1C1E', '#C9261E', '#1E8B3A', '#8C6A00', '#0B57D0', '#A02DA8', '#0C7C87', '#8E8E93',
  '#636366', '#E0453C', '#2EA44F', '#AE8600', '#3478F6', '#BD4BC4', '#1596A4', '#AEAEB2'];

async function loadTerminals() {
  try {
    const d = await api('/api/terminals', { quiet: true });
    Object.assign(T, { supported: true, allowed: !!d.allowed, list: d.terminals || [], folder: d.folder || d.home || '' });
  } catch (e) { if (e.status === 404) T.supported = false; }
  return T;
}

// The terminals open on the Mac, from a chat's menu: pick one to go back to it.
async function pickTerminal() {
  await loadTerminals();
  if (!T.list.length) return;
  openSheet(`<h3>Open on the Mac</h3>
    <div class="term-pick" id="tPick">
      ${T.list.map((t) => `<button data-id="${esc(t.id)}"><span>${esc(t.command || 'Terminal')}</span><span class="sub">${esc(shortPath(t.cwd))}</span></button>`).join('')}
    </div>
    <div class="btns"><button id="tCancel">Cancel</button></div>`);
  $('#tCancel').onclick = closeSheet;
  $('#tPick').onclick = (e) => {
    const b = e.target.closest('button'); if (!b) return;
    closeSheet();
    showTerminal(b.dataset.id);
  };
}

async function openTerminal(cwd) {
  const size = termSize();
  try {
    const d = await api('/api/terminals', { body: { cwd, ...size } });
    T.list.unshift(d.terminal);
    showTerminal(d.terminal.id);
  } catch (e) {
    if (e.message === 'unauthorized') return;
    openSheet(`<h3>Couldn't open a terminal</h3><p class="muted">${esc(e.message)}</p><div class="btns"><button class="primary" id="tOk">OK</button></div>`);
    $('#tOk').onclick = closeSheet;
  }
}
/// The size a new shell starts at; the real one follows as soon as the screen is drawn.
function termSize() {
  if (T.term && !$('#term').classList.contains('hidden')) return { cols: T.term.cols, rows: T.term.rows };
  const r = $('#chatPane').getBoundingClientRect();
  return { cols: Math.max(20, Math.floor((r.width - 16) / (T.size * 0.6))), rows: Math.max(8, Math.floor((r.height - 120) / (T.size * 1.2))) };
}

async function showTerminal(id, { push = true } = {}) {
  // Leaves the chat that was open, if any.
  if (S.current) { S.current = null; S.es?.close(); S.es = null; renderApprovals(); renderList(); }
  $('#emptyChat').classList.add('hidden');
  $('#chat').classList.add('hidden');
  $('#term').classList.remove('hidden');
  $('#termMenu').classList.add('hidden');
  $('#app').classList.add('in-chat');
  if (push && location.hash !== '#t=' + id) history.pushState({ term: id }, '', '#t=' + id);
  if (T.id !== id) {
    disconnectTerm();
    const info = T.list.find((t) => t.id === id);
    Object.assign(T, { id, ended: false, retry: 0, command: info?.command || '', cwd: info?.cwd || '' });
    T.term?.reset();
    termEnded(null);
  }
  let lib;
  try { lib = await loadXterm(); } catch { return termEnded("Couldn't load the terminal."); }
  if (T.id !== id) return;
  if (!T.term) makeXterm(lib);
  fitTerm();
  if (!T.ws && !T.ended) connectTerm();
  T.term.focus();
}
function hideTerminal() {
  if ($('#term').classList.contains('hidden')) return;
  disconnectTerm();
  T.id = null;
  $('#term').classList.add('hidden');
  $('#termMenu').classList.add('hidden');
}
function termBack() { if (history.state?.term) history.back(); else { hideTerminal(); closeChat(); } }
$('#termBack').onclick = termBack;

function loadXterm() {
  if (!T.lib) T.lib = (async () => {
    const css = document.createElement('link');
    css.rel = 'stylesheet'; css.href = '/vendor/xterm/xterm.css';
    const styled = new Promise((r) => { css.onload = css.onerror = r; });
    document.head.appendChild(css);
    const [x, f] = await Promise.all([import('/vendor/xterm/xterm.mjs'), import('/vendor/xterm/addon-fit.mjs'), styled]);
    return { Terminal: x.Terminal, FitAddon: f.FitAddon };
  })().catch((e) => { T.lib = null; throw e; });
  return T.lib;
}
function termTheme() {
  const light = matchMedia('(prefers-color-scheme: light)').matches;
  const css = getComputedStyle(document.documentElement);
  const bg = css.getPropertyValue('--term-bg').trim(), fg = css.getPropertyValue('--term-fg').trim();
  const colors = Object.fromEntries(TERM_COLORS.map((n, i) => [n, (light ? TERM_LIGHT : TERM_DARK)[i]]));
  return { ...colors, background: bg, foreground: fg, cursor: fg, cursorAccent: bg, selectionBackground: light ? 'rgba(0,0,0,.18)' : 'rgba(255,255,255,.28)' };
}
function makeXterm(lib) {
  const term = new lib.Terminal({
    fontFamily: 'ui-monospace, "SF Mono", Menlo, Monaco, monospace', fontSize: T.size,
    cursorBlink: true, scrollback: 10000, macOptionIsMeta: true, theme: termTheme(),
  });
  const fit = new lib.FitAddon();
  term.loadAddon(fit);
  term.open($('#termScreen'));
  term.onData((d) => termInput(d));
  term.onBinary((d) => termWrite(Uint8Array.from(d, (c) => c.charCodeAt(0))));
  term.onResize(({ cols, rows }) => termSend({ type: 'resize', cols, rows }));
  new ResizeObserver(() => { if (T.id) fitTerm(); }).observe($('#termScreen'));
  matchMedia('(prefers-color-scheme: light)').addEventListener('change', () => { term.options.theme = termTheme(); });
  T.term = term; T.fit = fit;
}
function fitTerm() { if (!$('#term').classList.contains('hidden')) try { T.fit?.fit(); } catch {} }

function connectTerm() {
  const id = T.id;
  if (!id || T.ended || !T.term) return;
  clearTimeout(T.timer); T.timer = null;
  const q = `cols=${T.term.cols}&rows=${T.term.rows}${TOKEN ? '&token=' + encodeURIComponent(TOKEN) : ''}`;
  const ws = new WebSocket(`${location.protocol === 'https:' ? 'wss' : 'ws'}://${location.host}/api/terminals/${enc(id)}/socket?${q}`);
  ws.binaryType = 'arraybuffer';
  T.ws = ws; T.live = false;
  termHeader();
  ws.onmessage = (ev) => {
    if (T.ws !== ws) return;
    if (typeof ev.data !== 'string') return T.term.write(new Uint8Array(ev.data));
    let m; try { m = JSON.parse(ev.data); } catch { return; }
    if (m.type === 'hello') {
      // The scrollback follows, so start from a clean screen.
      T.live = true; T.retry = 0;
      T.term.reset();
      termHeader(m);
      // A size that changed while the connection was opening never reached the Mac.
      termSend({ type: 'resize', cols: T.term.cols, rows: T.term.rows });
    } else if (m.type === 'status') termHeader(m);
    else if (m.type === 'exit') termEnded(m.code ? `The shell ended (exit ${m.code}).` : 'The shell ended.');
    else if (m.type === 'closed') termEnded({
      idle: 'This terminal was closed after a while unused.',
      'turned off': 'Terminal was turned off on the Mac.',
      restart: 'Omni restarted on the Mac, which ended this terminal.',
    }[m.reason] || 'This terminal was closed.');
  };
  ws.onclose = () => { if (T.ws === ws) { T.ws = null; T.live = false; termDropped(id); } };
}
function disconnectTerm() {
  clearTimeout(T.timer); T.timer = null;
  const ws = T.ws;
  T.ws = null; T.live = false;
  if (ws) { ws.onmessage = ws.onclose = null; try { ws.close(1000); } catch {} }
}
/// A page can't tell a refused connection from a dropped one, so it asks whether the terminal is still there.
async function termDropped(id) {
  if (T.id !== id || T.ended) return;
  await loadTerminals();
  if (T.id !== id || T.ws || T.ended) return;
  if (T.supported && !T.allowed) return termEnded('Terminal is turned off on the Mac.');
  if (T.supported && !T.list.some((t) => t.id === id)) return termEnded('This terminal has ended.');
  termHeader();
  T.retry = Math.min(T.retry + 1, 10);
  T.timer = setTimeout(() => { if (T.id === id && !T.ws) connectTerm(); }, T.retry * 1000);
}
function termHeader(info) {
  if (info?.command) T.command = info.command;
  if (info?.cwd) T.cwd = info.cwd;
  $('#termTitle').textContent = T.command || 'Terminal';
  $('#termSub').textContent = T.live || T.ended ? shortPath(T.cwd) : T.retry ? 'Reconnecting…' : 'Connecting…';
}
function termEnded(text) {
  T.ended = !!text;
  $('#termEnded').classList.toggle('hidden', !text);
  $('#termEndedText').textContent = text || '';
  $('#termKeys').classList.toggle('hidden', !!text);
  if (text) { disconnectTerm(); T.list = T.list.filter((t) => t.id !== T.id); T.term?.blur(); }
  termHeader();
}
$('#termAgain').onclick = () => openTerminal(T.cwd || T.folder);

function termWrite(bytes) { if (T.ws?.readyState === 1) T.ws.send(bytes); }
function termSend(msg) { if (T.ws?.readyState === 1) T.ws.send(JSON.stringify(msg)); }
/// Typing, with the key row's Ctrl applied to the next key.
function termInput(d) {
  if (T.ctrl && d.length === 1) {
    const c = d.toUpperCase().charCodeAt(0);
    if (c >= 64 && c <= 95) d = String.fromCharCode(c - 64);
    else if (d === ' ') d = '\x00';
    else if (d === '?') d = '\x7f';
  }
  if (T.ctrl) setCtrl(false);
  termWrite(termBytes.encode(d));
}
function setCtrl(on) { T.ctrl = on; $('#termKeys [data-k="ctrl"]').classList.toggle('on', on); }

// The key row (touch screens only): keeps the keyboard up, and sends what a phone keyboard lacks.
$('#termKeys').addEventListener('pointerdown', (e) => e.preventDefault());
$('#termKeys').onclick = (e) => {
  const b = e.target.closest('button');
  if (!b || !T.term) return;
  const k = b.dataset.k;
  const arrow = { up: 'A', down: 'B', right: 'C', left: 'D' }[k];
  if (k === 'ctrl') setCtrl(!T.ctrl);
  else if (arrow) { setCtrl(false); termWrite(termBytes.encode((T.term.modes.applicationCursorKeysMode ? '\x1bO' : '\x1b[') + arrow)); }
  else if (k === 'esc' || k === 'tab') { setCtrl(false); termWrite(termBytes.encode(k === 'esc' ? '\x1b' : '\t')); }
  else termInput(k);
  T.term.focus();
};

$('#termMenuBtn').onclick = (e) => { e.stopPropagation(); $('#termMenu').classList.toggle('hidden'); };
document.addEventListener('click', (e) => { if (!e.target.closest('#termMenu') && !e.target.closest('#termMenuBtn')) $('#termMenu').classList.add('hidden'); });
$('#termMenu').addEventListener('click', (e) => { if (e.target.closest('button')) $('#termMenu').classList.add('hidden'); });
$('#termCopy').onclick = () => { const t = T.term?.getSelection(); if (t) navigator.clipboard?.writeText(t); T.term?.focus(); };
$('#termPaste').onclick = async () => {
  try { const t = await navigator.clipboard.readText(); if (t && !T.ended) T.term?.paste(t); } catch {}
  T.term?.focus();
};
function termFont(d) {
  T.size = Math.min(24, Math.max(9, T.size + d));
  localStorage.setItem('cr_term_size', T.size);
  if (T.term) { T.term.options.fontSize = T.size; fitTerm(); }
}
$('#termBigger').onclick = () => termFont(1);
$('#termSmaller').onclick = () => termFont(-1);
$('#termNewHere').onclick = () => openTerminal(T.cwd || T.folder);
$('#termClose').onclick = async () => {
  const id = T.id;
  if (!id || !confirm('Close this terminal? Anything running in it stops.')) return;
  await api(`/api/terminals/${enc(id)}/close`, { body: {} }).catch(() => {});
  T.list = T.list.filter((t) => t.id !== id);
  termBack();
};
