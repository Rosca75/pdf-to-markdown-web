/**
 * Incremental NDJSON reader. It is fed already-decoded text slices (for
 * example successive parts of `XMLHttpRequest.responseText`) and returns the
 * complete events found so far. A line that is not valid JSON becomes
 * `{ type: "invalid" }` so one bad line never stops the stream.
 */
export class NdjsonReader {
  private tail = "";

  /** Add a chunk; returns the events completed by it. */
  push(chunk: string): unknown[] {
    this.tail += chunk;
    const out: unknown[] = [];
    let nl = this.tail.indexOf("\n");
    while (nl >= 0) {
      const line = this.tail.slice(0, nl);
      this.tail = this.tail.slice(nl + 1);
      parseInto(line, out);
      nl = this.tail.indexOf("\n");
    }
    return out;
  }

  /** The stream ended: deliver a last line that had no trailing newline. */
  end(): unknown[] {
    const line = this.tail;
    this.tail = "";
    const out: unknown[] = [];
    parseInto(line, out);
    return out;
  }
}

function parseInto(line: string, out: unknown[]): void {
  const trimmed = line.trim();
  if (trimmed === "") return;
  try {
    out.push(JSON.parse(trimmed));
  } catch {
    out.push({ type: "invalid" });
  }
}
