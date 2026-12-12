// Whether a Codex (or Forge) chat that another program has open is in the middle of a turn.
// Its file says so: Codex writes {"type":"event_msg","payload":{"type":"task_started"}} when a turn begins
// and task_complete (or turn_aborted, when it's stopped) when the turn ends. The file's last write time
// isn't enough: Codex goes quiet for long stretches while it thinks or a command runs.
import fs from 'node:fs';

const START = '"payload":{"type":"task_started"';
const ENDS = ['"payload":{"type":"task_complete"', '"payload":{"type":"turn_aborted"'];
// On the first look, how far back from the end to read: a turn's own lines can be long (tool output).
const FIRST_LOOK = 8 * 1024 * 1024;
// Read again a little before where the last look ended, so a marker cut in half by a write in progress is seen whole.
const OVERLAP = 128;

export class TurnWatch {
  constructor() {
    this.files = new Map();   // path -> { size, open }
  }

  /// true: a turn is going; false: the last turn ended; null: the file doesn't say (or can't be read).
  /// Reads only what was added since the last look.
  open(file) {
    if (!file) return null;
    let size;
    try { size = fs.statSync(file).size; } catch { this.files.delete(file); return null; }
    const known = this.files.get(file);
    if (known && known.size === size) return known.open;
    const growing = known && size > known.size;
    const from = growing ? Math.max(0, known.size - OVERLAP) : Math.max(0, size - FIRST_LOOK);
    const found = lastMarker(file, from, size);
    const open = found ?? (growing ? known.open : null);
    this.files.set(file, { size, open });
    return open;
  }

  /// Forgets files no longer asked about (chats closed in their app).
  keep(files) {
    for (const f of this.files.keys()) if (!files.has(f)) this.files.delete(f);
  }
}

/// The state the last turn marker in [from, to) of the file leaves the chat in, or null when there is none.
function lastMarker(file, from, to) {
  if (to <= from) return null;
  let text;
  try {
    const fd = fs.openSync(file, 'r');
    try {
      const buf = Buffer.alloc(to - from);
      const n = fs.readSync(fd, buf, 0, buf.length, from);
      text = buf.toString('utf8', 0, n);
    } finally { fs.closeSync(fd); }
  } catch { return null; }
  const start = text.lastIndexOf(START);
  const end = Math.max(...ENDS.map((m) => text.lastIndexOf(m)));
  if (start < 0 && end < 0) return null;
  return start > end;
}
