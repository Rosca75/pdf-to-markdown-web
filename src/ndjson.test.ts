import { describe, expect, it } from "vitest";
import { NdjsonReader } from "./ndjson";

const lines = (...events: unknown[]) => events.map((e) => `${JSON.stringify(e)}\n`).join("");

describe("NdjsonReader", () => {
  it("returns many events from one chunk", () => {
    const r = new NdjsonReader();
    const events = r.push(
      lines({ type: "accepted", bytes: 10 }, { type: "ping" }, { type: "progress", done: 1, total: 2 }),
    );
    expect(events).toEqual([
      { type: "accepted", bytes: 10 },
      { type: "ping" },
      { type: "progress", done: 1, total: 2 },
    ]);
    expect(r.end()).toEqual([]);
  });

  it("assembles one event delivered across many chunks", () => {
    const r = new NdjsonReader();
    const text = lines({ type: "done", ok: true, markdown: "# Title\n\nBody" });
    const out: unknown[] = [];
    for (const ch of text) out.push(...r.push(ch));
    expect(out).toEqual([{ type: "done", ok: true, markdown: "# Title\n\nBody" }]);
  });

  it("survives a split at every index, including inside surrogate pairs", () => {
    const md = "# Zażółć gęślą jaźń — 日本語 😀🎉\n";
    const text = lines({ type: "progress", done: 0, total: 0 }, { type: "done", ok: true, markdown: md });
    for (let i = 0; i <= text.length; i++) {
      const r = new NdjsonReader();
      const out = [...r.push(text.slice(0, i)), ...r.push(text.slice(i)), ...r.end()];
      expect(out).toEqual([
        { type: "progress", done: 0, total: 0 },
        { type: "done", ok: true, markdown: md },
      ]);
    }
  });

  it("splits at arbitrary indices into three parts", () => {
    const text = lines({ a: "😀" }, { b: "ü" }, { c: "日本" });
    for (let i = 0; i < text.length; i++) {
      for (let j = i; j < text.length; j += 3) {
        const r = new NdjsonReader();
        const out = [
          ...r.push(text.slice(0, i)),
          ...r.push(text.slice(i, j)),
          ...r.push(text.slice(j)),
        ];
        expect(out).toEqual([{ a: "😀" }, { b: "ü" }, { c: "日本" }]);
      }
    }
  });

  it("ignores empty lines and CRLF line endings", () => {
    const r = new NdjsonReader();
    expect(r.push('\n\n{"type":"ping"}\r\n\n')).toEqual([{ type: "ping" }]);
  });

  it("turns an unparseable line into an invalid event", () => {
    const r = new NdjsonReader();
    expect(r.push('{"type":"ping"}\nnot json\n{"type":"ping"}\n')).toEqual([
      { type: "ping" },
      { type: "invalid" },
      { type: "ping" },
    ]);
  });

  it("delivers a trailing line without a newline only at end()", () => {
    const r = new NdjsonReader();
    expect(r.push('{"type":"ping"}\n{"type":"done","ok":false}')).toEqual([{ type: "ping" }]);
    expect(r.end()).toEqual([{ type: "done", ok: false }]);
    expect(r.end()).toEqual([]);
  });

  it("reports a truncated trailing line as invalid", () => {
    const r = new NdjsonReader();
    r.push('{"type":"do');
    expect(r.end()).toEqual([{ type: "invalid" }]);
  });
});
