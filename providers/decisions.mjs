// Decision boxes: everything an app stops and waits on you for, in one shape, so the phone and the web page
// show them all the same way and answer them with the same few words.
//
// An approval sent to the phone has:
//   kind     'permission' (run a command, change files, use a tool), 'question' (pick from choices),
//            'plan' (a plan for your OK) or 'form' (a tool asks you to fill something in, or to open a page)
//   tool     the tool asking ('Bash', 'AskUserQuestion', 'ExitPlanMode', 'MCP'…), for older phones
//   input    the details: a question's choices, the plan, a form's fields
//   choices  extra ways to allow or deny beyond Allow / Always / Deny, as [{ id, label, deny? }]
//   alwaysLabel  what "Always" means here, when it isn't "always" (Codex: just for this chat)
// The phone answers with { decision, message?, answers?, answerLists?, content? }:
//   decision 'allow', 'always', 'auto', 'deny', 'acceptEdits' (a plan), 'cancel' (a form), or a choice's id
//   answers  question -> answer text (several picks joined with ", "); answerLists: question -> each pick
//   content  a form's values
// Plain functions, so they're easy to test (test/decisions.test.mjs).
import { clip } from './common.mjs';

/** The kind of box for a tool's prompt. */
export function kindOf(tool) {
  return tool === 'AskUserQuestion' ? 'question' : tool === 'ExitPlanMode' ? 'plan' : tool === 'MCP' ? 'form' : 'permission';
}

/** Check the action before handing it to a provider. Several provider adapters treat
 * anything other than an explicit refusal as permission to proceed. */
export function acceptsDecision(prompt, decision) {
  if (decision === 'allow' || decision === 'deny') return true;
  const claude = prompt.provider === 'claude' || prompt.provider?.startsWith('claude-');
  switch (prompt.kind) {
    case 'form': return decision === 'cancel';
    case 'plan': return claude && decision === 'acceptEdits';
    case 'permission':
      if (decision === 'auto') return !!claude;
      if (decision === 'always') return prompt.canAlways === true;
      return typeof decision === 'string' && !!prompt.choices?.some(choice => choice.id === decision);
    default: return false;
  }
}

/** "/bin/zsh -lc 'ls -la'" -> "ls -la" (what the agent actually asked to run). */
export function shellText(command) {
  let c = String(command || '').replace(/^\/bin\/(ba|z)?sh -lc /, '');
  if (c.length > 1 && c[0] === "'" && c.endsWith("'")) c = c.slice(1, -1).replace(/'\\''/g, "'");
  else if (c.length > 1 && c[0] === '"' && c.endsWith('"')) c = c.slice(1, -1).replace(/\\(["\\$`])/g, '$1');
  return c;
}

/** A command rule as one short line: ['/bin/zsh', '-lc', 'git status'] -> "git status". */
function ruleText(rule) {
  const words = /^\/bin\/(ba|z)?sh$/.test(rule[0]) && rule[1] === '-lc' && rule.length > 2 ? rule.slice(2) : rule;
  const t = words.join(' ').replace(/\s+/g, ' ').trim();
  return t.length > 60 ? `${t.slice(0, 59)}…` : t;
}

const isObj = (v) => !!v && typeof v === 'object' && !Array.isArray(v);

/**
 * A page a tool asks you to open, only when it's a web page (http or https). Anything else is dropped: a
 * clauderemote:// link would re-pair the phone, a javascript: one would run on the web page, file: opens files.
 */
export function webURL(u) {
  if (typeof u !== 'string' || !u.trim()) return null;
  try {
    const url = new URL(u.trim());
    return url.protocol === 'https:' || url.protocol === 'http:' ? url.href : null;
  } catch { return null; }
}

/** A page form's text and address, with a note in place of an address that isn't a web page. */
function pageParts(message, rawURL) {
  const url = webURL(rawURL);
  const dropped = rawURL && !url ? "The tool's link isn't a web page (http or https), so Omni won't open it." : '';
  return { url, summary: clip([message, url, dropped].filter(Boolean).join('\n\n'), 4000) };
}

// ---------- Claude ----------

/** AskUserQuestion's answers: one line per question, several picks joined with ", " (as Claude Code does). */
export function claudeAnswers(b) {
  const out = {};
  for (const [q, v] of Object.entries(isObj(b.answers) ? b.answers : {})) out[q] = Array.isArray(v) ? v.join(', ') : String(v ?? '');
  for (const [q, v] of Object.entries(isObj(b.answerLists) ? b.answerLists : {})) if (!(q in out) && Array.isArray(v)) out[q] = v.join(', ');
  return out;
}

const DENIED = {
  AskUserQuestion: 'The user skipped the question.',
  ExitPlanMode: 'Keep planning.',
};

/**
 * What Claude Code gets when the phone answers one of its prompts: a canUseTool result, or the decision a
 * PermissionRequest hook prints. `suggestions` are the rules Claude offered with the prompt ("always").
 */
export function claudeDecision(tool, input, b, suggestions = []) {
  const i = isObj(input) ? input : {};
  if (b.decision === 'deny' || b.decision === 'cancel') {
    const note = String(b.message || '').trim();
    // A bare note reads to Claude like a settings rule, so say it came from the user.
    if (note && !DENIED[tool]) return { behavior: 'deny', message: `The user denied this from their phone and said: ${note}` };
    return { behavior: 'deny', message: note || DENIED[tool] || 'The user denied this from their phone.' };
  }
  let updatedInput = i;
  if (tool === 'AskUserQuestion' || b.answers) {
    updatedInput = { ...i, answers: claudeAnswers(b) };
    delete updatedInput.afkTimeoutMs;   // answered, so nothing should time it out
  }
  const out = { behavior: 'allow', updatedInput };
  if (b.decision === 'always' && suggestions?.length) out.updatedPermissions = suggestions;
  // "Approve + Auto": the chat stops asking. A plan approved with "auto-accept edits": Claude edits without asking.
  if (b.decision === 'auto') out.updatedPermissions = [{ type: 'setMode', mode: 'auto', destination: 'session' }];
  if (b.decision === 'acceptEdits') out.updatedPermissions = [{ type: 'setMode', mode: 'acceptEdits', destination: 'session' }];
  return out;
}

/**
 * Prompts from the Mac's own Claude (the app or Terminal, through the hook). `idle`: seconds since the Mac's
 * keyboard or mouse was last used; `atMac`: the "even while I'm at the Mac" setting, which never applies to a
 * form (its hook runs before Claude shows it, so holding it would hide it from the Mac).
 * `holds`: hold it for the phone (else Claude asks on the Mac as usual). `handsBack`: someone's back at the Mac,
 * so a held one goes back to Claude's own dialog.
 */
export const MAC_AWAY_AFTER = 45;
export function macPromptGate({ form = false, idle, atMac = false, awayAfter = MAC_AWAY_AFTER }) {
  const always = !!atMac && !form;
  return { holds: always || idle >= awayAfter, handsBack: !always && idle < 3 };
}

/** A form from one of Claude's tools (an MCP server asking), from the SDK's request or the Elicitation hook. */
export function claudeForm(r, appName = 'Claude') {
  const server = String(r.serverName || r.mcp_server_name || 'A tool');
  const mode = (r.mode || 'form') === 'url' ? 'url' : 'form';
  const page = pageParts(r.message, r.url);
  return {
    kind: 'form', tool: 'MCP', canAlways: false,
    title: r.title || (mode === 'url' ? `${server} wants you to open a page` : `${server} is asking`),
    summary: page.summary,
    input: { server, app: appName, mode, message: String(r.message || ''), url: page.url, schema: r.requestedSchema || r.requested_schema || null },
  };
}

/** The answer to a form, as the MCP server gets it. */
export function formResult(b) {
  if (b.decision === 'cancel') return { action: 'cancel' };
  if (b.decision === 'deny') return { action: 'decline' };
  return { action: 'accept', content: isObj(b.content) ? b.content : {} };
}

// ---------- Codex and Forge (the app-server protocol) ----------

/**
 * One of Codex's (or Forge's) requests as a box for the phone, and how to turn the phone's answer into the
 * reply Codex expects. Returns null for requests that aren't decisions. `items` holds the turn's items by
 * id (a file change's diff arrives as an item before its approval).
 */
export function codexRequest(method, p = {}, { name = 'Codex', items = new Map() } = {}) {
  switch (method) {
    case 'item/commandExecution/requestApproval': {
      const cmd = shellText(p.command);
      const net = p.networkApprovalContext;
      // Codex can say which answers it takes; without the list, it takes them all.
      const offered = Array.isArray(p.availableDecisions) ? p.availableDecisions : null;
      const offers = (key) => !offered || offered.some((d) => d === key || (isObj(d) && key in d));
      const no = offered && !offers('decline') && offers('cancel') ? 'cancel' : 'decline';
      const rule = Array.isArray(p.proposedExecpolicyAmendment) && p.proposedExecpolicyAmendment.length && offers('acceptWithExecpolicyAmendment') ? p.proposedExecpolicyAmendment : null;
      const hosts = (Array.isArray(p.proposedNetworkPolicyAmendments) ? p.proposedNetworkPolicyAmendments : []).filter((a) => a?.host && offers('applyNetworkPolicyAmendment'));
      const choices = [];
      if (rule) choices.push({ id: 'rule', label: `Always allow commands starting with ${ruleText(rule)}` });
      hosts.forEach((a, i) => choices.push(a.action === 'deny' ? { id: `host${i}`, label: `Always block ${a.host}`, deny: true } : { id: `host${i}`, label: `Always allow ${a.host}` }));
      const lines = [];
      if (cmd) lines.push(`$ ${cmd}`);
      if (net?.host) lines.push(`Connect to ${net.host}${net.protocol ? ` (${net.protocol})` : ''}`);
      if (p.cwd) lines.push(`in ${p.cwd}`);
      if (p.reason) lines.push(p.reason);
      const title = p.kind === 'writeStdin' ? `${name} wants to type into a running command`
        : net ? (cmd ? `${name} wants network access` : `${name} wants to connect to ${net.host || 'the internet'}`) : `${name} wants to run a command`;
      return {
        payload: { kind: 'permission', tool: 'Bash', title, summary: clip(lines.join('\n\n'), 4000), canAlways: offers('acceptForSession'), alwaysLabel: 'Allow for this chat',
          ...(choices.length ? { choices } : {}), input: { command: cmd } },
        reply: (b) => {
          if (b.decision === 'deny') return { decision: no };
          if (b.decision === 'always') return { decision: 'acceptForSession' };
          if (b.decision === 'rule' && rule) return { decision: { acceptWithExecpolicyAmendment: { execpolicy_amendment: rule } } };
          const h = /^host(\d+)$/.exec(b.decision || '');
          if (h && hosts[+h[1]]) return { decision: { applyNetworkPolicyAmendment: { network_policy_amendment: { host: hosts[+h[1]].host, action: hosts[+h[1]].action === 'deny' ? 'deny' : 'allow' } } } };
          return { decision: 'accept' };
        },
      };
    }
    case 'item/fileChange/requestApproval': {
      const item = items.get(p.itemId);
      const changes = (item?.changes || []).map((c) => `${c.kind?.type || 'update'} ${c.path}\n${c.diff || ''}`).join('\n\n');
      return {
        payload: { kind: 'permission', tool: 'Edit', title: `${name} wants to change files`, alwaysLabel: 'Allow for this chat',
          summary: clip([changes, p.reason, p.grantRoot ? `Write access to ${p.grantRoot}` : ''].filter(Boolean).join('\n\n') || 'File changes', 4000), canAlways: true, input: {} },
        reply: (b) => ({ decision: b.decision === 'deny' ? 'decline' : b.decision === 'always' ? 'acceptForSession' : 'accept' }),
      };
    }
    case 'item/permissions/requestApproval': {
      const perms = isObj(p.permissions) ? p.permissions : {};
      return {
        payload: { kind: 'permission', tool: 'Permissions', title: `${name} wants more access`, alwaysLabel: 'Allow for this chat',
          summary: clip([p.reason, ...accessLines(perms)].filter(Boolean).join('\n\n') || 'More than its sandbox allows', 4000), canAlways: true, input: perms },
        reply: (b) => {
          if (b.decision === 'deny') return { permissions: {}, scope: 'turn' };
          const granted = {};
          if (perms.fileSystem) granted.fileSystem = perms.fileSystem;
          if (perms.network) granted.network = perms.network;
          return { permissions: granted, scope: b.decision === 'always' ? 'session' : 'turn' };
        },
      };
    }
    case 'item/tool/requestUserInput': {
      const qs = Array.isArray(p.questions) ? p.questions : [];
      const questions = qs.map((q) => ({
        question: q.question, header: q.header, multiSelect: !!q.multiSelect, secret: !!q.isSecret,
        options: (q.options || []).map((o) => ({ label: o.label, description: o.description || '' })),
      }));
      return {
        payload: { kind: 'question', tool: 'AskUserQuestion', title: `${name} has a question`, input: { questions } },
        reply: (b) => {
          const answers = {};
          if (b.decision !== 'deny') qs.forEach((q, i) => {
            const key = questions[i].question;
            const list = Array.isArray(b.answerLists?.[key]) ? b.answerLists[key] : [b.answers?.[key]];
            const picked = list.map((a) => String(a ?? '').trim()).filter((a) => a && a !== '[No preference]');
            if (picked.length) answers[q.id] = { answers: picked };
          });
          return { answers };
        },
      };
    }
    case 'mcpServer/elicitation/request': {
      const server = p.serverName || 'A tool';
      const url = p.mode === 'url';
      const page = pageParts(p.message, p.url);
      return {
        payload: { kind: 'form', tool: 'MCP', canAlways: false,
          title: url ? `${server} wants you to open a page` : `${server} is asking`,
          summary: page.summary,
          input: { server, app: name, mode: url ? 'url' : 'form', message: String(p.message || ''), url: page.url, schema: url ? null : p.requestedSchema || null } },
        reply: (b) => { const r = formResult(b); return { action: r.action, content: r.content ?? null, _meta: null }; },
      };
    }
    default: return null;
  }
}

/** Codex's extra-access request in plain lines ("Network access", "Write ~/x"). */
function accessLines(perms) {
  const out = [];
  if (perms.network?.enabled) out.push('Network access');
  const fs = perms.fileSystem || {};
  const name = (e) => e?.path?.path || e?.path?.pattern || e?.path?.value?.kind || null;
  const read = [...(fs.read || []), ...(fs.entries || []).filter((e) => e.access === 'read').map(name)].filter(Boolean);
  const write = [...(fs.write || []), ...(fs.entries || []).filter((e) => e.access === 'write').map(name)].filter(Boolean);
  for (const p of new Set(read)) out.push(`Read ${p}`);
  for (const p of new Set(write)) out.push(`Write ${p}`);
  return out;
}
