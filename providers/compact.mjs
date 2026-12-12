// Compacting: a chat squeezes its earlier conversation into a summary to make room. How each app says so:
// - Claude Code through the Agent SDK (chats Omni runs): a system "status" message with status "compacting"
//   while it works, then a "compact_boundary" message, then "status" again (with compact_result). The same for
//   automatic compaction and for /compact.
// - Claude Code's transcript (every chat, read from its JSONL): a {"type":"system","subtype":"compact_boundary"}
//   line, then a user line with isCompactSummary: true that holds the summary. Nothing is written while it
//   works. The one early sign: a /compact typed in the Claude app is queued first (queue-operation enqueue,
//   then dequeue when it starts), so a dequeued /compact with nothing written after it is still compacting.
// - Codex and Forge: a contextCompaction thread item (item/started, then item/completed), with no summary.
// Claude Code also closes a turn that ended without a reply (a compaction, a turn cut off or interrupted) with
// a reply of its own, "No response requested.". It isn't something the model said to you, so it isn't shown.

const NO_RESPONSE = /^No response requested\.?$/i;
const COMPACT_CMD = /^\/compact(\s|$)/;
const CONTINUE_NUDGE = /^Continue from where you left off\.?$/i;
const SUMMARY_MAX = 32000;   // real summaries run 8–25K characters

/** What an Agent SDK message says about compacting: true (it started), false (it's over), null (nothing). */
export function sdkCompacting(m) {
  if (m?.type !== 'system') return null;
  if (m.subtype === 'compact_boundary') return false;
  if (m.subtype === 'status' && 'status' in m) return m.status === 'compacting';
  return null;
}

/** The divider a transcript's compact_boundary line becomes: when, why and how big the conversation was. */
export function compactInfo(d) {
  const meta = d?.compactMetadata || d?.compact_metadata || {};
  const at = Date.parse(d?.timestamp || '');
  const tokens = meta.preTokens ?? meta.pre_tokens;
  return { at: Number.isFinite(at) ? at : null, trigger: meta.trigger || null, tokens: Number.isFinite(tokens) ? tokens : null, summary: null };
}

/**
 * The summary Claude Code wrote, without what it says to the model around it: the "This session is being
 * continued…" opening, tool lists and reminders, and the closing "Continue the conversation…" instructions.
 */
export function cleanSummary(content) {
  let t = typeof content === 'string' ? content
    : Array.isArray(content) ? content.filter((c) => c?.type === 'text').map((c) => c.text || '').join('\n') : '';
  t = t.replace(/<system-reminder>[\s\S]*?<\/system-reminder>/g, '')
    .replace(/<tools-used-before-summary>[\s\S]*?<\/tools-used-before-summary>/g, '')
    .replace(/<artifact-content-authored-by-others\/>\s*(The summarized conversation included[^\n]*\n)?/g, '')
    .replace(/^\s*This session is being continued from a previous conversation[^\n]*\n/, '')
    .replace(/^\s*Summary:\s*\n/, '');
  const end = t.search(/\n\s*(If you need specific details from before compaction|Continue the conversation from where it left off|Please continue the conversation from where we left)/);
  if (end > 0) t = t.slice(0, end);
  t = t.trim();
  return t.length > SUMMARY_MAX ? t.slice(0, SUMMARY_MAX).trimEnd() + '\n…' : t;
}

const textOf = (content) => typeof content === 'string' ? content
  : Array.isArray(content) ? content.filter((c) => c?.type === 'text').map((c) => c.text || '').join('') : '';

/**
 * Whether an assistant line is filler, not a reply: its text is exactly "No response requested.", and either
 * Claude Code wrote it itself (model "<synthetic>": it never came from the model) or it answers a compact
 * summary or a "Continue from where you left off." nudge (`after`). A real reply never matches.
 */
export function isFillerReply(d, after = null) {
  if (d?.type !== 'assistant') return false;
  const content = d.message?.content;
  if (Array.isArray(content) && content.some((c) => c?.type !== 'text' && c?.type !== 'thinking' && c?.type !== 'redacted_thinking')) return false;
  if (!NO_RESPONSE.test(textOf(content).trim())) return false;
  return d.message?.model === '<synthetic>' || after === 'compact' || after === 'continue';
}

/**
 * Follows a Claude Code transcript, line by line in order, for what compaction leaves in it. `add(d)` says what
 * a line is to compaction: 'boundary', 'summary' (the summary for the divider just before), 'filler' (a "No
 * response requested." to leave out), 'leftover' (/compact's own "Compacted" note, which the divider replaces),
 * or null. `compacting` is the Claude app's queued /compact that has started and not finished yet.
 */
export class CompactTrail {
  constructor({ sidechain = false } = {}) {
    this.sidechain = sidechain;
    this.after = null;       // 'compact' after a boundary or summary, 'continue' after the nudge, else null
    this.queue = [];         // the Claude app's queued messages, oldest first
    this.compacting = false;
    this.since = null;       // when that /compact started (ms)
  }

  add(d) {
    if (!d || (d.isSidechain && !this.sidechain)) return null;
    if (d.type === 'queue-operation') { this.queued(d); return null; }
    if (d.type === 'system' && d.subtype === 'compact_boundary') { this.done(); this.after = 'compact'; return 'boundary'; }
    if (d.type === 'user') {
      if (d.isCompactSummary) { this.done(); this.after = 'compact'; return 'summary'; }
      this.done();
      const text = textOf(d.message?.content).trim();
      if (d.isMeta) { if (CONTINUE_NUDGE.test(text)) this.after = 'continue'; return null; }
      // /compact's own lines (its name, its output) come after the boundary and don't end what it left behind.
      if (text.startsWith('<command-name>') || text.startsWith('<local-command-caveat>')) return null;
      const out = text.match(/^<local-command-stdout>([\s\S]*)<\/local-command-stdout>$/);
      if (out) return this.after === 'compact' && /^Compacted\b/i.test(out[1].trim()) ? 'leftover' : null;
      this.after = null;   // your message, or a tool's result: the conversation has moved on
      return null;
    }
    if (d.type === 'assistant') {
      this.done();
      if (isFillerReply(d, this.after)) return 'filler';
      const content = d.message?.content;
      const said = typeof content === 'string' ? content.trim() : (content || []).some((c) => (c?.type === 'text' && c.text?.trim()) || c?.type === 'tool_use');
      if (said) this.after = null;
      return null;
    }
    if (d.type === 'attachment' && d.attachment?.type === 'queued_command' && d.attachment.commandMode === 'prompt') this.after = null;
    return null;
  }

  queued(d) {
    const content = typeof d.content === 'string' ? d.content : '';
    if (d.operation === 'enqueue') {
      this.queue.push(content);
      if (this.queue.length > 50) this.queue.shift();
    } else if (d.operation === 'dequeue') {
      const next = this.queue.shift();
      if (next != null && COMPACT_CMD.test(next.trim())) {
        this.compacting = true;
        const at = Date.parse(d.timestamp || '');
        this.since = Number.isFinite(at) ? at : null;
      }
    } else if (d.operation === 'remove') {
      const i = this.queue.indexOf(content);
      if (i >= 0) this.queue.splice(i, 1);
    }
  }

  done() { this.compacting = false; this.since = null; }
}
