// Lists one Claude account's chats. Runs in a worker thread whose environment carries that account's
// CLAUDE_CONFIG_DIR, because Claude Code's listSessions reads its folder from there.
import { parentPort } from 'node:worker_threads';
import { listSessions } from '@anthropic-ai/claude-agent-sdk';

parentPort.on('message', async ({ seq, opts }) => {
  try { parentPort.postMessage({ seq, list: await listSessions(opts || {}) }); }
  catch (e) { parentPort.postMessage({ seq, error: String(e?.message || e) }); }
});
