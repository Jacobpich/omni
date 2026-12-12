// The app-server returns newest turns first. Keep one chronological snapshot
// per chat so a refresh can reuse the normalized items of older turns.
import { clip, oneLine, genericToolSummary } from './common.mjs';
import { shellText } from './decisions.mjs';
import { codexAgents } from './subagents.mjs';
import { codexImages, imageRefs } from './images.mjs';

const PAGE_SIZE = 40;
const MAX_PAGES = 60;
const RECENT_SIZE = 4;

// A local file can change independently of the turn that referenced it.
function dependsOnFile(item) {
  switch (item.type) {
    case 'userMessage': return item.content?.some(c => c.type === 'localImage');
    case 'imageView': return !!item.path;
    case 'imageGeneration': return !!item.savedPath;
    case 'mcpToolCall': return !!item.result?.structuredContent?.images?.length;
    default: return false;
  }
}

export class CodexHistory {
  constructor(chatId) {
    this.chatId = chatId;
    this.entries = [];
    this.items = [];
    this.agents = [];
  }

  async refresh(rpc, threadId) {
    const incoming = [];
    let cursor;
    let overlap = -1;
    for (let page = 0; page < MAX_PAGES; page++) {
      const limit = !page && this.entries.length ? RECENT_SIZE : PAGE_SIZE;
      const result = await rpc.call('thread/turns/list', {
        threadId, limit, sortDirection: 'desc', itemsView: 'full', ...(cursor ? { cursor } : {}),
      });
      if (!result.data?.length) break;
      incoming.push(...result.data);
      // A disconnected client can be many turns behind. Keep paging until
      // the oldest fetched turn meets the cache or we reach the beginning.
      const oldest = incoming.at(-1).id;
      overlap = this.entries.findLastIndex(entry => entry.turn.id === oldest);
      if (overlap >= 0 || !result.nextCursor) break;
      cursor = result.nextCursor;
    }
    this.replaceFrom(Math.max(0, overlap), incoming.reverse());
  }

  replaceFrom(start, turns) {
    const entries = this.entries.slice(0, start);
    for (const turn of turns) {
      entries.push({
        turn, items: normalizeTurn(turn, this.chatId),
        usesFiles: turn.items?.some(dependsOnFile),
        hasAgents: turn.items?.some(it => it.type === 'subAgentActivity' || it.type === 'collabAgentToolCall'),
      });
    }

    // Never mutate a published snapshot. The stream uses object identity to
    // skip unchanged items, and a paginated read may still reference them.
    const items = [], agentTurns = [];
    for (let index = 0; index < entries.length; index++) {
      const entry = entries[index];
      if (index < start && entry.usesFiles) {
        entries[index] = { ...entry, items: normalizeTurn(entry.turn, this.chatId) };
      }
      for (const item of entries[index].items) items.push(item);
      if (entry.hasAgents) agentTurns.push(entry.turn);
    }
    this.agents = codexAgents(agentTurns);
    this.entries = entries;
    this.items = items;
  }

  image(itemId, index) {
    for (let i = this.entries.length - 1; i >= 0; i--) {
      const item = this.entries[i].turn.items?.find(it => it.id === itemId);
      if (item) return codexImages(item)[index] || null;
    }
    return null;
  }
}

// ---------- Codex turns -> Claude Remote transcript items ----------
function textOf(content) {
  if (!content) return '';
  if (typeof content === 'string') return content;
  return (Array.isArray(content) ? content : [content]).map((c) => {
    if (typeof c === 'string') return c;
    if (c?.type === 'text' || c?.type === 'inputText') return c.text || '';
    if (c?.type === 'image' || c?.type === 'inputImage') return '[image]';
    return '';
  }).filter(Boolean).join('\n');
}

/**
 * A Codex or Forge turn as chat items. `chatId` lets items point at their pictures: a tool's result carries
 * `imageRefs` for what it looked at, your message for what you attached, and a picture a model made is its
 * own `image` item, shown full width as part of the reply.
 */
export function normalizeTurn(turn, chatId = null) {
  if (!turn) return [];
  const items = [];
  // Pictures in this item: what it looked at (on its tool result) or what it made (an `image` item after it).
  const seen = (it) => (chatId ? imageRefs(codexImages(it), chatId, it.id, (s) => !s.made) : []);
  const made = (it) => {
    const refs = chatId ? imageRefs(codexImages(it), chatId, it.id, (s) => s.made) : [];
    if (refs.length) items.push({ kind: 'image', uuid: `${it.id}:image`, imageRefs: refs });
  };
  const withRefs = (item, refs) => (refs.length ? { ...item, imageRefs: refs } : item);
  for (const it of turn.items || []) {
    const uuid = it.id;
    switch (it.type) {
      case 'userMessage': {
        let text = '', images = 0;
        for (const c of it.content || []) {
          if (c.type === 'text') text += (text ? '\n' : '') + c.text;
          else if (c.type === 'image' || c.type === 'localImage') images++;
          else if (c.type === 'mention' || c.type === 'skill') text += (text ? ' ' : '') + `@${c.name}`;
        }
        if (text || images) items.push(withRefs({ kind: 'user', uuid, text, images }, seen(it)));
        break;
      }
      case 'agentMessage':
        if (it.text?.trim()) items.push({ kind: 'assistant', uuid, text: it.text });
        break;
      case 'plan':
        if (it.text?.trim()) items.push({ kind: 'assistant', uuid, text: it.text });
        break;
      case 'commandExecution': {
        const cmd = shellText(it.command);
        items.push({ kind: 'tool', uuid, id: it.id, name: 'Shell', summary: clip(`$ ${cmd}`, 1500) });
        if (it.status && it.status !== 'inProgress') {
          const out = it.aggregatedOutput || (it.status === 'declined' ? 'Declined' : it.exitCode != null ? `exit ${it.exitCode}` : '');
          items.push({ kind: 'tool_result', uuid, toolUseId: it.id, isError: it.status !== 'completed' || (it.exitCode != null && it.exitCode !== 0), text: clip(out, 3000) });
        }
        break;
      }
      case 'fileChange': {
        const sum = (it.changes || []).map((c) => `${c.kind?.type || 'update'} ${c.path}\n${c.diff || ''}`).join('\n\n');
        items.push({ kind: 'tool', uuid, id: it.id, name: 'Edit', summary: clip(sum, 1500) });
        if (it.status && it.status !== 'inProgress') items.push({ kind: 'tool_result', uuid, toolUseId: it.id, isError: it.status !== 'completed', text: it.status === 'completed' ? '' : it.status });
        break;
      }
      case 'mcpToolCall': {
        items.push({ kind: 'tool', uuid, id: it.id, name: `${it.server}.${it.tool}`, summary: clip(genericToolSummary(it.tool, it.arguments), 1500) });
        if (it.status && it.status !== 'inProgress') {
          items.push(withRefs({ kind: 'tool_result', uuid, toolUseId: it.id, isError: it.status === 'failed', text: clip(it.error?.message || textOf(it.result?.content), 3000) }, seen(it)));
          made(it);
        }
        break;
      }
      case 'dynamicToolCall': {
        items.push({ kind: 'tool', uuid, id: it.id, name: it.tool, summary: clip(genericToolSummary(it.tool, it.arguments), 1500) });
        if (it.status && it.status !== 'inProgress') items.push(withRefs({ kind: 'tool_result', uuid, toolUseId: it.id, isError: it.success === false, text: clip(textOf(it.contentItems), 3000) }, seen(it)));
        break;
      }
      case 'webSearch':
        items.push({ kind: 'tool', uuid, id: it.id, name: 'WebSearch', summary: it.query || it.action?.query || '' });
        items.push({ kind: 'tool_result', uuid, toolUseId: it.id, isError: false, text: '' });
        break;
      case 'imageView':
        items.push({ kind: 'tool', uuid, id: it.id, name: 'ViewImage', summary: it.path || '' });
        items.push(withRefs({ kind: 'tool_result', uuid, toolUseId: it.id, isError: false, text: '' }, seen(it)));
        break;
      case 'imageGeneration':
        // A picture Codex made: part of the reply, full width.
        if (it.status !== 'failed') made(it);
        break;
      case 'collabAgentToolCall':
        // A spawned agent gets a row of its own (keyed by its thread); other calls to agents are tool steps.
        if (it.tool === 'spawnAgent' && it.receiverThreadIds?.length) { for (const tid of it.receiverThreadIds) items.push({ kind: 'agent', uuid: `${uuid}:${tid}`, id: tid, name: 'Agent', summary: oneLine(it.prompt || 'Agent', 100) }); break; }
        items.push({ kind: 'tool', uuid, id: it.id, name: 'Agent', summary: clip(it.prompt || String(it.tool || ''), 1500) });
        if (it.status && it.status !== 'inProgress') items.push({ kind: 'tool_result', uuid, toolUseId: it.id, isError: it.status === 'failed', text: '' });
        break;
      case 'subAgentActivity':
        if (it.kind === 'started' && it.agentThreadId) items.push({ kind: 'agent', uuid, id: it.agentThreadId, name: 'Agent', summary: it.agentPath || 'Agent' });
        break;
      case 'contextCompaction': {
        // A divider; Codex keeps no summary in the thread. Its time: when it finished (the item says, in
        // Codex 0.177), else the turn's start if it opened the turn, else the turn's end.
        const sec = turn.items[0] === it ? turn.startedAt : turn.completedAt;
        const at = it.completedAtMs || it.startedAtMs || (sec ? sec * 1000 : null);
        items.push({ kind: 'system', uuid, text: 'Conversation compacted', compact: { at, trigger: null, tokens: null, summary: null } });
        break;
      }
      case 'enteredReviewMode':
        items.push({ kind: 'system', uuid, text: 'Review started' });
        break;
      default: break;
    }
  }
  if (turn.status === 'failed' && turn.error?.message) items.push({ kind: 'system', uuid: turn.id + ':err', text: `Error: ${clip(turn.error.message, 600)}` });
  else if (turn.status === 'interrupted') items.push({ kind: 'system', uuid: turn.id + ':int', text: 'Interrupted' });
  return items;
}
