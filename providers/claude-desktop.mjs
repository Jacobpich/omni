// Claude Desktop stores one JSON file per chat under <user>/<organization>.
// Keep only sidebar fields. A title write must always use the original, current document.
import fs from 'node:fs';
import path from 'node:path';
import { setImmediate as yieldToRequests } from 'node:timers/promises';

function names(dir) {
  try { return fs.readdirSync(dir); } catch { return []; }
}

function sidebarFields(prefix, record) {
  const summary = record.postTurnSummary;
  return {
    title: record.title, cwd: record.cwd, archived: !!record.isArchived, model: record.model,
    effort: record.effort, permissionMode: record.permissionMode,
    lastActivity: record.lastActivityAt || record.createdAt, createdAt: record.createdAt,
    desktopId: prefix + record.sessionId, originCwd: record.originCwd || null,
    spawnedFrom: record.spawnedFrom?.sessionId ? prefix + record.spawnedFrom.sessionId : null,
    forkedFrom: record.forkedFromSessionId ? prefix + record.forkedFromSessionId : null,
    preview: summary?.status_detail || null, outcome: summary?.status_category || null,
    needsAction: summary?.needs_action || null, seenAt: record.lastFocusedAt || null,
    turnEndAt: record.lastTurnEdgeAt || null,
  };
}

function readRecord(file, prefix, cached) {
  try {
    const { ino, size, mtimeMs, ctimeMs } = fs.statSync(file);
    if (cached && cached.ino === ino && cached.size === size &&
        cached.mtimeMs === mtimeMs && cached.ctimeMs === ctimeMs) return cached;
    const record = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (!record?.cliSessionId) return null;
    return { ino, size, mtimeMs, ctimeMs, id: prefix + record.cliSessionId, fields: sidebarFields(prefix, record) };
  } catch { return null; } // Removed or mid-write. Retry on the next scan.
}

export class DesktopSessions {
  constructor(accounts) {
    this.accounts = accounts.filter(a => a.desktopDir);
    this.cache = new Map();
    this.locations = new Map();
  }

  *files() {
    for (const acct of this.accounts) {
      for (const user of names(acct.desktopDir)) {
        const root = path.join(acct.desktopDir, user);
        for (const org of names(root)) {
          const dir = path.join(root, org);
          for (const name of names(dir)) {
            if (!name.startsWith('local_') || !name.endsWith('.json')) continue;
            const file = path.join(dir, name);
            yield { acct, file, key: acct.prefix + file };
          }
        }
      }
    }
  }

  async has(id) {
    // Finishing or renaming a chat usually needs to check just one known file.
    const location = this.locations.get(id);
    if (location && this.read(location)?.id === id) return true;
    return (await this.list()).has(id);
  }

  read({ acct, file, key }) {
    return readRecord(file, acct.prefix, this.cache.get(key));
  }

  list() {
    this.loading ??= this.scan().finally(() => { this.loading = null; });
    return this.loading;
  }

  async scan() {
    const records = new Map(), cache = new Map(), locations = new Map();
    let count = 0;
    for (const location of this.files()) {
      // Let live messages through even when thousands of files need a first read.
      if (++count % 64 === 0) await yieldToRequests();
      const entry = this.read(location);
      if (!entry) continue;
      cache.set(location.key, entry);
      locations.set(entry.id, location);
      records.set(entry.id, entry.fields);
    }
    this.cache = cache;
    this.locations = locations;
    return records;
  }
}
