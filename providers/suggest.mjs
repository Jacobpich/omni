// What you'll probably say next in a chat, shown gray in the message box (swipe right on the phone to use it).
// These are Claude Code's own guesses (the SDK's promptSuggestions): it sends one a moment after a turn ends,
// from the third turn or so on, riding the chat's prompt cache. Omni only keeps the latest one per chat.

/** Identifies one finished reply, so a guess is only shown for the reply it was made for. */
export const textKey = (text) => `${String(text).length}:${String(text).slice(-60)}`;

/** The key of the chat's last reply, or null while a turn is still going (the last step is yours or a tool's). */
export function replyKey(items) {
  for (let i = items.length - 1; i >= 0; i--) {
    const k = items[i].kind;
    if (k === 'assistant') return textKey(items[i].text || '');
    if (k === 'user' || k === 'tool' || k === 'tool_result') return null;
  }
  return null;
}

export class Suggestions {
  constructor({ enabled = true } = {}) {
    this.enabled = enabled;
    this.cache = new Map(); // chat id -> { key, text }
  }

  put(id, key, text) {
    text = String(text || '').trim();
    if (!key || !text) return;
    this.cache.delete(id);
    this.cache.set(id, { key, text });
    if (this.cache.size > 300) this.cache.delete(this.cache.keys().next().value);
  }

  /** Claude Code's guess for the chat's last reply, waiting up to `waitMs` for one that's on its way. */
  async get(id, items, { waitMs = 0 } = {}) {
    if (!this.enabled) return null;
    const key = replyKey(items);
    if (!key) return null;
    const hit = () => { const c = this.cache.get(id); return c && c.key === key ? c.text : null; };
    for (let t = 0; !hit() && t < waitMs; t += 200) await new Promise((r) => setTimeout(r, 200));
    return hit();
  }
}
