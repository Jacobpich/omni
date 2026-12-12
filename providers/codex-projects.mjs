// Codex and Forge store project roots in config.toml but sidebar names in the
// results of list_projects calls. Keep just the names and a cursor per log.
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { JsonlLines } from './jsonl.mjs';
import { HOME, isScratchFolder, projectOf } from './common.mjs';

async function* logs(dir, depth = 0) {
  const entries = await fsp.readdir(dir, { withFileTypes: true }).catch(() => []);
  for (const entry of entries) {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory() && depth < 4) yield* logs(file, depth + 1);
    else if (entry.name.endsWith('.jsonl')) yield file;
  }
}

const TOOL = Buffer.from('list_projects');
const LABEL = Buffer.from(String.raw`\"label\":\"`);
const PAIR = /\\"label\\":\\"([^"\\]*)\\",\\"path\\":\\"([^"\\]*)\\"/g;

function collect(record, line) {
  if (!record.hasTool && line.includes(TOOL)) record.hasTool = true;
  if (!line.includes(LABEL)) return;
  for (const [, label, root] of line.toString('utf8').matchAll(PAIR)) {
    // Don't retain the original record through a substring.
    record.labels.set(Buffer.from(root).toString(), Buffer.from(label).toString());
  }
}

async function scan(file, previous) {
  const { ino, size, mtimeMs, ctimeMs } = await fsp.stat(file);
  const sameFile = previous?.ino === ino;
  if (sameFile && size === previous.size && mtimeMs === previous.mtimeMs && ctimeMs === previous.ctimeMs) return previous;

  // Logs grow by appends. Start from scratch on replacement, truncation or a same-size edit.
  const append = sameFile && size > previous.size;
  const record = {
    ino, size, mtimeMs, ctimeMs,
    offset: append ? previous.offset : 0,
    labels: new Map(append ? previous.labels : []),
    hasTool: append && previous.hasTool,
  };
  if (!size) return record;

  const stream = fs.createReadStream(file, { start: record.offset, end: size - 1, highWaterMark: 1024 * 1024 });
  const lines = new JsonlLines(record.offset);
  const onLine = line => collect(record, line);
  for await (const chunk of stream) lines.consume(chunk, onLine);
  // Include a final record without a newline, but revisit it if a later write completes it.
  const partial = lines.partial;
  if (partial) collect(record, partial);
  record.offset = lines.lineStart;
  record.size = lines.offset;
  return record;
}

export class ProjectIndex {
  constructor(home, parseToml) {
    this.home = home;
    this.parseToml = parseToml;
    this.files = new Map();
    this.expires = 0;
  }

  list() {
    if (Date.now() < this.expires) return Promise.resolve(this.projects);
    this.loading ??= this.refresh().finally(() => { this.loading = null; });
    return this.loading;
  }

  async refresh() {
    const config = await fsp.readFile(path.join(this.home, 'config.toml'), 'utf8').catch(() => '');
    const roots = new Set(Object.keys(this.parseToml(config).projects || {}));
    const current = new Map();
    for (const dir of ['sessions', 'archived_sessions']) {
      for await (const file of logs(path.join(this.home, dir))) {
        try { current.set(file, await scan(file, this.files.get(file))); }
        catch { /* A chat may have moved to the archive during the scan. */ }
      }
    }
    // Resolve conflicts again even on a cache hit. Deleting the latest log
    // can uncover an older label, and appending can change the winning log.
    const labels = new Map();
    for (const record of [...current.values()].sort((a, b) => a.mtimeMs - b.mtimeMs)) {
      if (!record.hasTool) continue;
      for (const [root, name] of record.labels) {
        roots.add(root);
        labels.set(root, name);
      }
    }
    this.files = current;
    this.projects = [...roots].map(root => ({ path: root, label: labels.get(root) || path.basename(root) || root }))
      .sort((a, b) => b.path.length - a.path.length);
    this.expires = Date.now() + 60_000;
    return this.projects;
  }
}

// The longest sidebar root wins. A trusted home or scratch folder is still a
// sidebar label, but the By project view falls back to the actual repository.
export function projectFields(cwd, projects) {
  const sidebar = cwd && projects.find(p => cwd === p.path || cwd.startsWith(p.path.replace(/\/$/, '') + '/'));
  const root = sidebar?.path?.replace(/\/$/, '');
  const repo = root && root !== HOME && !isScratchFolder(root) ? { name: sidebar.label, path: root } : projectOf(cwd);
  return { project: sidebar?.label || null, repo: repo?.name || null, projectPath: repo?.path || null };
}
