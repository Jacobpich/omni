// Incrementally read append-only logs. Keep byte offsets for random access (chat images)
// and decode only complete lines, even if a write or a read splits a UTF-8 character.
import fs from 'node:fs';

const CHUNK_SIZE = 1024 * 1024;

export class JsonlReader {
  constructor(file) {
    this.file = file;
    this.inode = null;
    this.offset = 0;
    this.fragments = [];
    this.lineStart = 0;
  }

  /** onLine receives a temporary view, valid only until it returns. */
  read(onLine, onReset) {
    let stat;
    try { stat = fs.statSync(this.file); } catch { return; }
    if (!stat.isFile()) return;
    if (this.inode !== null && (stat.ino !== this.inode || stat.size < this.offset)) {
      this.offset = this.lineStart = 0;
      this.fragments = [];
      onReset();
    }
    this.inode = stat.ino;
    if (this.offset === stat.size) return;

    let fd;
    try { fd = fs.openSync(this.file, 'r'); } catch { return; }
    try {
      const buffer = Buffer.allocUnsafe(Math.min(CHUNK_SIZE, stat.size - this.offset));
      while (this.offset < stat.size) {
        const length = Math.min(buffer.length, stat.size - this.offset);
        let count;
        try { count = fs.readSync(fd, buffer, 0, length, this.offset); }
        catch { return; } // Retry from the last successful read on the next poll.
        if (!count) break; // truncated during the read
        this.consume(buffer.subarray(0, count), onLine);
        this.offset += count;
      }
    } finally { fs.closeSync(fd); }
  }

  consume(chunk, onLine) {
    let start = 0;
    for (let end = chunk.indexOf(10); end !== -1; end = chunk.indexOf(10, start)) {
      let line = chunk.subarray(start, end);
      if (this.fragments.length) {
        this.fragments.push(line);
        line = Buffer.concat(this.fragments);
        this.fragments = [];
      }
      if (line.length) onLine(line, this.lineStart);
      start = end + 1;
      this.lineStart = this.offset + start;
    }
    // A subarray, even an empty one, would keep the entire read buffer alive.
    if (start < chunk.length) this.fragments.push(Buffer.from(chunk.subarray(start)));
  }
}
