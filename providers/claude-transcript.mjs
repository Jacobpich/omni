// Read Claude Code chats and sub-agent histories into the same items the clients display.
import fsp from 'node:fs/promises';
import { clip } from './common.mjs';
import { JsonlReader } from './jsonl.mjs';
import { AgentTracker, AGENT_TOOLS } from './subagents.mjs';
import { CompactTrail, cleanSummary, compactInfo } from './compact.mjs';
import { claudeImages, imageRefs } from './images.mjs';

const REMINDER_RE = /<system-reminder>[\s\S]*?<\/system-reminder>/g;
function cleanUserText(t) {
  return String(t)
    .replace(REMINDER_RE, '')
    .replace(/<task-notification>[\s\S]*?<\/task-notification>/g, '')
    .replace(/<(ide_selection|ide_opened_file|user-prompt-submit-hook)>[\s\S]*?<\/\1>/g, '')
    .replace(/<command-(name|message|args)>[\s\S]*?<\/command-\1>/g, (m) => m.replace(/<\/?command-\w+>/g, ''))
    .replace(/<local-command-stdout>[\s\S]*?<\/local-command-stdout>/g, '')
    .trim();
}

export function toolSummary(name, input = {}) {
  const i = input || {};
  switch (name) {
    case 'Bash': return i.description ? `${i.description}\n$ ${i.command}` : `$ ${i.command}`;
    case 'Read': case 'Write': case 'Edit': case 'NotebookEdit': return i.file_path || i.notebook_path || '';
    case 'Glob': case 'Grep': return `${i.pattern || ''}${i.path ? '  in ' + i.path : ''}`;
    case 'WebFetch': return i.url || '';
    case 'WebSearch': return i.query || '';
    case 'Agent': case 'Task': return i.description || i.prompt?.slice(0, 200) || '';
    case 'TodoWrite': return (i.todos || []).map(t => `${t.status === 'completed' ? '✓' : t.status === 'in_progress' ? '▸' : '○'} ${t.content}`).join('\n');
    default: {
      const s = JSON.stringify(i);
      return s.length > 300 ? s.slice(0, 300) + '…' : s;
    }
  }
}

function resultText(content) {
  if (typeof content === 'string') return content;
  if (Array.isArray(content)) return content.map(c => c.type === 'text' ? c.text : c.type === 'image' ? '[image]' : '').join('\n');
  return '';
}

function entryToMessage(d, sidechain = false) {
  if (!d || (d.isSidechain && !sidechain) || d.isMeta || d.isCompactSummary) return null;
  // Hide slash commands and show their output as a system note.
  if (d.type === 'user' && typeof d.message?.content === 'string') {
    const c = d.message.content.trim();
    if (c.startsWith('<command-name>') || c.startsWith('<local-command-caveat>')) return null;
    const m = c.match(/^<local-command-(?:stdout|stderr)>([\s\S]*)<\/local-command-(?:stdout|stderr)>$/);
    if (m) {
      const content = m[1].replace(/`/g, '').trim();
      return content ? { type: 'system', uuid: d.uuid, message: { content } } : null;
    }
  }
  if (d.type === 'user' || d.type === 'assistant') return d;
  // Claude records mid-turn prompts as queued commands.
  if (d.type === 'attachment' && d.attachment?.type === 'queued_command' && d.attachment.commandMode === 'prompt') {
    const p = d.attachment.prompt;
    if (typeof p !== 'string' && !Array.isArray(p)) return null;
    if (!sidechain && typeof p === 'string' && p.trimStart().startsWith('<agent-message')) return null;   // a sub-agent's report, shown on its row
    return { type: 'user', uuid: d.uuid, message: { role: 'user', content: p } };
  }
  if (d.type === 'system' && d.subtype === 'compact_boundary') {
    return { type: 'system', uuid: d.uuid, compact: compactInfo(d) };
  }
  return null;
}

// Skip unrelated records (notably progress snapshots) before decoding them.
const LINE_KEYS = ['"type":"user"', '"type":"assistant"', 'compact_boundary', '"queued_command"', '"type":"queue-operation"']
  .map(key => Buffer.from(key));

export class ClaudeTranscript {
  constructor(file, { chatId, sidechain = false }) {
    this.file = file;
    this.reader = new JsonlReader(file);
    this.chatId = chatId;
    this.sidechain = sidechain;
    this.reset();
  }

  reset() {
    this.items = [];
    this.pictures = new Map();
    this.agents = new AgentTracker({ sidechain: this.sidechain });
    this.trail = new CompactTrail({ sidechain: this.sidechain });
    this.changedFrom = null;
  }

  refresh() {
    // The summary may follow a divider in this read, or one already sent to the client.
    const batch = { start: this.items.length, divider: null, sinceDivider: 0 };
    this.reader.read((line, position) => {
      if (!this.sidechain && !LINE_KEYS.some(key => line.includes(key))) return;
      // A malformed record shouldn't hide the rest of the conversation.
      try { this.add(JSON.parse(line.toString('utf8')), position, line.length, batch); } catch {}
    }, () => {
      this.reset();
      this.changedFrom = 0;
      batch.start = 0;
    });
  }

  add(entry, position, length, batch) {
    this.agents.add(entry);
    const role = this.trail.add(entry);
    if (role === 'filler' || role === 'leftover') return;
    if (role === 'summary') {
      this.attachSummary(cleanSummary(entry.message?.content), batch);
      return;
    }

    const message = entryToMessage(entry, this.sidechain);
    if (!message) return;
    const { uuid, type, compact } = message;
    const content = message.message?.content;
    if (batch.divider && ++batch.sinceDivider >= 30) batch.divider = null;
    if (compact) {
      batch.divider = compact;
      batch.sinceDivider = 0;
      this.items.push({ kind: 'system', uuid, text: 'Conversation compacted', compact });
      return;
    }
    if (type === 'system') {
      this.items.push({ kind: 'system', uuid, text: clip(cleanUserText(content), 600) });
      return;
    }
    const blocks = typeof content === 'string' ? [{ type: 'text', text: content }] : content;
    if (!Array.isArray(blocks)) return;
    if (type === 'assistant') {
      this.addAssistant(uuid, blocks);
    } else {
      const pictures = this.chatId && uuid ? claudeImages(message) : [];
      if (pictures.length) this.pictures.set(uuid, { position, length });
      this.addUser(uuid, blocks, pictures);
    }
  }

  addAssistant(uuid, blocks) {
    for (const block of blocks) {
      if (block.type === 'text' && block.text?.trim()) {
        this.items.push({ kind: 'assistant', uuid, text: block.text });
      } else if (block.type === 'tool_use') {
        const { id, name, input } = block;
        const kind = AGENT_TOOLS.has(name) ? 'agent' : 'tool';
        this.items.push({ kind, uuid, id, name, summary: clip(toolSummary(name, input), 1500) });
      }
    }
  }

  addUser(uuid, blocks, pictures) {
    const texts = [];
    let images = 0;
    const addRefs = (item, owner) => {
      if (!pictures.length) return;
      const refs = imageRefs(pictures, this.chatId, uuid, picture => picture.owner === owner);
      if (refs.length) item.imageRefs = refs;
    };
    for (const block of blocks) {
      if (block.type === 'text') {
        const text = cleanUserText(block.text);
        if (text) texts.push(text);
      } else if (block.type === 'image') {
        images++;
      } else if (block.type === 'tool_result') {
        const toolUseId = block.tool_use_id;
        const item = { kind: 'tool_result', uuid, toolUseId, isError: !!block.is_error, text: clip(resultText(block.content), 3000) };
        addRefs(item, toolUseId);
        this.items.push(item);
      }
    }
    if (!texts.length && !images) return;
    const item = { kind: 'user', uuid, text: texts.join('\n\n'), images };
    if (images) addRefs(item, 'user');
    this.items.push(item);
  }

  attachSummary(summary, batch) {
    if (!summary) return;
    if (batch.divider) {
      batch.divider.summary ||= summary;
      return;
    }
    // Earlier reads have already been flattened into items. Resend from the edited divider.
    for (let i = batch.start - 1; i >= Math.max(0, batch.start - 30); i--) {
      const item = this.items[i];
      if (!item.compact) continue;
      if (!item.compact.summary) {
        this.items[i] = { ...item, compact: { ...item.compact, summary } };
        this.changedFrom = Math.min(this.changedFrom ?? i, i);
      }
      return;
    }
  }

  // Read only the original record, keeping base64 out of the cache.
  async image(uuid, index) {
    const at = this.pictures.get(uuid);
    if (!at) return null;
    const file = await fsp.open(this.file, 'r');
    try {
      const buffer = Buffer.allocUnsafe(at.length);
      let offset = 0;
      while (offset < buffer.length) {
        const { bytesRead } = await file.read(buffer, offset, buffer.length - offset, at.position + offset);
        if (!bytesRead) return null;
        offset += bytesRead;
      }
      const message = entryToMessage(JSON.parse(buffer.toString('utf8')));
      return message?.uuid === uuid ? claudeImages(message)[index] ?? null : null;
    } catch { return null; }
    finally { await file.close(); }
  }
}

// Agent rows need only tool counts. Avoid constructing the agent's full history until it opens.
export class AgentProgress {
  constructor(file) {
    this.reader = new JsonlReader(file);
    this.reset();
  }

  reset() {
    this.toolUses = 0;
    this.last = null;
  }

  read() {
    this.reader.read(line => {
      if (!line.includes('"tool_use"') || !line.includes('"type":"assistant"')) return;
      let entry;
      try { entry = JSON.parse(line.toString('utf8')); } catch { return; }
      if (!Array.isArray(entry?.message?.content)) return;
      for (const block of entry.message.content) {
        if (block?.type !== 'tool_use') continue;
        this.toolUses++;
        this.last = block.name;
      }
    }, () => this.reset());
    return { toolUses: this.toolUses, last: this.last };
  }
}
