// How hard a model thinks: the effort levels beside the model under the message box.
import fs from 'node:fs';
import path from 'node:path';

const LEVELS = [
  ['none', 'None'], ['minimal', 'Minimal'], ['low', 'Low'], ['medium', 'Medium'], ['high', 'High'],
  ['xhigh', 'Extra'], ['max', 'Max'], ['ultra', 'Ultra'], ['persistent', 'Persistent'],
];
const rank = (id) => LEVELS.findIndex(([l]) => l === id);

/** A level as the apps list it. One this file doesn't know keeps its own name. */
export function effortChoice(id, description) {
  const label = LEVELS[rank(id)]?.[1] || id[0].toUpperCase() + id.slice(1);
  return { id, label, ...(description ? { description } : {}) };
}

/** A level sent by a phone, or null: a short plain word. */
export const cleanEffort = (e) => (typeof e === 'string' && /^[a-z][a-z_-]{0,23}$/.test(e) ? e : null);

/**
 * The level to run a model at when `effort` was picked: that one if the model has it, else the closest below it
 * (Ultra on a model that stops at Max runs at Max), else the model's lowest. `levels` unknown: as picked.
 */
export function fitEffort(effort, levels) {
  if (!effort || !levels?.length || levels.includes(effort)) return effort || null;
  const want = rank(effort);
  if (want < 0) return null;
  const below = levels.filter((l) => rank(l) >= 0 && rank(l) < want).sort((a, b) => rank(b) - rank(a));
  return below[0] || levels[0];
}

export const CLAUDE_EFFORTS = ['low', 'medium', 'high', 'xhigh', 'max'].map((e) => effortChoice(e));

/**
 * What a new Claude chat runs on when nothing is picked: the person's own settings.json first, else what Claude
 * Code says its default is (it depends on their plan). Asked once a day per account and Claude Code version, by
 * starting Claude Code without sending it anything, so it costs nothing. Null until it's known.
 */
export class ClaudeDefaults {
  constructor({ query, bin, env, store, save, log = () => {} }) {
    Object.assign(this, { query, bin, env, store, save, log });
    this.asking = new Map();
  }
  get(acct) {
    let own = {};
    try { own = JSON.parse(fs.readFileSync(path.join(acct.dir, 'settings.json'), 'utf8')) || {}; } catch {}
    const known = this.store()[acct.id];
    this.refresh(acct).catch(() => {});
    return { model: (typeof own.model === 'string' && own.model) || known?.model || null, effort: cleanEffort(own.effortLevel), ultracode: known ? known.ultracode !== false : true };
  }
  async refresh(acct) {
    const bin = this.bin(), known = this.store()[acct.id];
    let stamp = bin;
    try { stamp = `${bin}:${Math.round(fs.statSync(bin).mtimeMs)}`; } catch { return; }
    if (this.asking.has(acct.id) || (known?.stamp === stamp && Date.now() - known.at < 24 * 3600e3)) return;
    const p = this.ask(acct, bin).then((got) => {
      if (!got) return;
      this.store()[acct.id] = { ...got, stamp, at: Date.now() };
      this.save();
    }).catch((e) => this.log(`couldn't ask Claude Code for its default model: ${e.message}`))
      // A failed try isn't repeated on every look at the list.
      .finally(() => setTimeout(() => this.asking.delete(acct.id), 10 * 60e3).unref?.());
    this.asking.set(acct.id, p);
    await p;
  }
  async ask(acct, bin) {
    let stop; const quiet = new Promise((r) => { stop = r; });
    const q = this.query({
      prompt: (async function* () { await quiet; })(),
      options: { cwd: acct.dir, pathToClaudeCodeExecutable: bin, settingSources: [], persistSession: false, env: this.env(acct) },
    });
    let timer;
    try {
      return await Promise.race([
        (async () => {
          const { models = [] } = await q.initializationResult();
          const model = models.find((m) => m.value === 'default')?.resolvedModel;
          const now = (await q.getSettings?.().catch(() => null))?.applied;
          return model || now?.model ? { model: model || now.model, ultracode: now?.ultracodeAvailable !== false } : null;
        })(),
        new Promise((_, no) => { timer = setTimeout(() => no(new Error('no answer')), 30e3); }),
      ]);
    } finally { clearTimeout(timer); stop(); try { q.close(); } catch {} }
  }
}
