'use strict';
// Browser helpers shared by the sidebar, chat and agent panel. Loaded before app.js.

// One top-level element per key. Compare the HTML we supplied, since the browser
// may have changed the live element (selection, focus, an expanded tool, an image).
class RowList {
  constructor(root) {
    this.root = root;
    this.rows = new Map();
    this.template = document.createElement('template');
  }

  get size() { return this.rows.size; }

  reset(html = '') {
    this.rows.clear();
    this.root.innerHTML = html;
  }

  set(key, html, before = null) {
    const old = this.rows.get(key);
    if (old?.html === html) return old.node;
    if (!html) {
      old?.node.remove();
      this.rows.delete(key);
      return null;
    }
    this.template.innerHTML = html;
    const node = this.template.content.firstElementChild;
    if (old) {
      if (old.node.open && node.matches('details')) node.open = true;
      if (old.node.matches('.toolgroup')) {
        const open = new Set([...old.node.querySelectorAll('details[open]')].map(step => step.dataset.tool));
        for (const step of node.querySelectorAll('details')) step.open = open.has(step.dataset.tool);
      }
      old.node.replaceWith(node);
    } else {
      this.root.insertBefore(node, before);
    }
    this.rows.set(key, { html, node });
    return node;
  }

  update(next) {
    if (!this.rows.size) {
      // Parse the initial page in one batch.
      this.root.innerHTML = [...next.values()].join('');
      let node = this.root.firstElementChild;
      for (const [key, html] of next) {
        this.rows.set(key, { html, node });
        node = node.nextElementSibling;
      }
      return;
    }
    for (const key of this.rows.keys()) if (!next.has(key)) this.set(key, null);
    let previous = null;
    for (const [key, html] of next) {
      const node = this.set(key, html);
      const expected = previous ? previous.nextElementSibling : this.root.firstElementChild;
      if (node !== expected) this.root.insertBefore(node, expected);
      previous = node;
    }
  }
}

const shortPath = (p) => (p || '').replace(/^\/Users\/[^/]+/, '~');

// A chat has at most one parent. Put parents first, then pass the newest activity
// up each edge once. Even a promoted chat contributes to its original family.
function chatFamilies(list) {
  const nodes = new Map();
  for (const chat of list) {
    nodes.set(chat.id, { chat, latest: chat.lastActivity || 0, children: [] });
  }
  for (const node of nodes.values()) node.parent = nodes.get(node.chat.parentId);

  const ordered = [];
  for (const start of nodes.values()) {
    if (start.visited) continue;
    const path = [];
    let current = start;
    while (current && !current.visited) {
      current.visited = true;
      path.push(current);
      current = current.parent;
    }
    // A parent cycle would hide the whole family. Promote the repeated node to a root.
    if (current && path.includes(current)) {
      current.parent = null;
      ordered.push(current);
    }
    while (path.length) {
      const node = path.pop();
      if (node !== current) ordered.push(node);
    }
  }
  for (let i = ordered.length - 1; i >= 0; i--) {
    const { parent, latest } = ordered[i];
    if (parent) parent.latest = Math.max(parent.latest, latest);
  }
  return nodes;
}

function listGroups(list, state) {
  const nodes = chatFamilies(list);
  const all = new Map(state.sessions.map(chat => [chat.id, chat]));
  const asking = new Set([...state.approvals.values()].map(a => a.sessionId));
  const needs = [], running = [], roots = [];
  for (const node of nodes.values()) {
    const { chat, parent } = node;
    const status = chat.live?.status;
    if (state.filter !== 'archived' && (asking.has(chat.id) || status === 'needs_you')) {
      needs.push(node);
    } else if (state.filter !== 'archived' && ['running', 'starting', 'background'].includes(status)) {
      running.push(node);
    } else if (parent) {
      parent.children.push(node);
      continue;
    } else {
      roots.push(node);
    }
    node.parent = null;
  }

  // Keep the current chat in view, stopping at an independently listed ancestor.
  const expanded = new Set(state.expanded);
  for (let p = nodes.get(state.current?.id)?.parent; p; p = p.parent) expanded.add(p.chat.id);

  function rows(top) {
    const out = [], stack = [];
    function push(branch, depth) {
      branch.sort((a, b) => b.latest - a.latest);
      for (let i = branch.length - 1; i >= 0; i--) stack.push({ node: branch[i], depth });
    }
    push(top, 0);
    while (stack.length) {
      const { node, depth } = stack.pop();
      const { chat, parent, children } = node;
      const source = !depth && all.get(chat.parentId);
      const from = source ? source.title || 'Untitled' : null;
      const showDir = !parent || shortPath(chat.cwd) !== shortPath(parent.chat.cwd);
      out.push({ ...chat, depth, from, showDir });
      if (!children.length) continue;
      const open = !!state.search || expanded.has(chat.id);
      out.push({ fold: true, id: chat.id, depth, count: children.length, open });
      if (open) push(children, depth + 1);
    }
    return out;
  }
  return [
    needs.length && { name: 'Needs you', items: rows(needs) },
    running.length && { name: 'Running', items: rows(running) },
    roots.length && { name: state.filter === 'archived' ? 'Archived' : 'Chats', items: rows(roots) },
  ].filter(Boolean);
}

// The server replaces everything from an absolute item index onwards. When
// a rollback starts before our page, keep at least the last page if available.
// A gap means this client needs a new snapshot.
function replaceTranscriptSuffix(view, { from, items }, pageSize) {
  const start = from - view.offset;
  if (start > view.items.length) return false;
  // A deletion can remove the entire visible window. Reload the preceding page.
  if (start <= 0 && from > 0 && items.length < pageSize) return false;
  if (start < 0) {
    const skip = Math.min(-start, Math.max(0, items.length - pageSize));
    view.offset = from + skip;
    view.items = items.slice(skip);
  } else {
    view.items.length = start;
    for (const item of items) view.items.push(item);
  }
  return true;
}
