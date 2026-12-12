// Incrementally read append-only logs. Keep byte offsets for random access (chat images)
// and decode only complete lines, even if a write or a read splits a UTF-8 character.
import fs from 'node:fs';

const CHUNK_SIZE = 1024 * 1024;

export class JsonlReader {
  constructor(file) {
    this.file = file;
    this.inode = null;
    this.lines = new JsonlLines();
  }

  /** onLine receives a temporary view, valid only until it returns. */
  read(onLine, onReset) {
    let stat;
    try { stat = fs.statSync(this.file); } catch { return; }
    if (!stat.isFile()) return;
    if (this.inode !== null && (stat.ino !== this.inode || stat.size < this.lines.offset)) {
      this.lines = new JsonlLines();
      onReset();
    }
    this.inode = stat.ino;
    if (this.lines.offset === stat.size) return;

    let fd;
    try { fd = fs.openSync(this.file, 'r'); } catch { return; }
    try {
      const buffer = Buffer.allocUnsafe(Math.min(CHUNK_SIZE, stat.size - this.lines.offset));
      while (this.lines.offset < stat.size) {
        const length = Math.min(buffer.length, stat.size - this.lines.offset);
        let count;
        try { count = fs.readSync(fd, buffer, 0, length, this.lines.offset); }
        catch { return; } // Retry from the last successful read on the next poll.
        if (!count) break; // truncated during the read
        this.lines.consume(buffer.subarray(0, count), onLine);
      }
    } finally { fs.closeSync(fd); }
  }
}

// The same byte framing works for synchronous polling and asynchronous history scans.
export class JsonlLines {
  constructor(offset = 0) {
    this.lineStart = offset;
    this.offset = offset;
    this.fragments = [];
  }

  get partial() {
    return this.fragments.length ? Buffer.concat(this.fragments) : null;
  }

  // Scan only the bytes present at stat time, leaving later appends for the next pass.
  async readUntil(file, size, onLine) {
    if (size <= this.offset) return;
    const stream = fs.createReadStream(file, { start: this.offset, end: size - 1, highWaterMark: CHUNK_SIZE });
    for await (const chunk of stream) this.consume(chunk, onLine);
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
    this.offset += chunk.length;
    // A subarray, even an empty one, would keep the entire read buffer alive.
    if (start < chunk.length) this.fragments.push(Buffer.from(chunk.subarray(start)));
  }
}
