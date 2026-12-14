import { strFromU8, unzipSync } from "fflate";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  archiveName,
  buildZip,
  candidateName,
  outputStem,
  planNames,
  triggerDownload,
} from "./download";

describe("outputStem (ported from save.rs)", () => {
  it("stem_strips_extension", () => {
    expect(outputStem("report.pdf")).toBe("report");
    expect(outputStem("Report.PDF")).toBe("Report");
    expect(outputStem("a.b.pdf")).toBe("a.b");
    expect(outputStem("noext")).toBe("noext");
  });

  it("stem_is_sanitised", () => {
    expect(outputStem("a:b?c.pdf")).toBe("a_b_c");
    expect(outputStem("dir/sub\\x.pdf")).toBe("x");
    expect(outputStem(".pdf")).toBe("document");
    expect(outputStem("  .pdf")).toBe("document");
    expect(outputStem("con.pdf")).toBe("_con");
    expect(outputStem("Müller Büro.pdf")).toBe("Müller Büro");
  });

  it("reserved_device_names_are_prefixed_even_with_dots", () => {
    expect(outputStem("CON.pdf")).toBe("_CON");
    expect(outputStem("con.report.pdf")).toBe("_con.report");
    expect(outputStem("lpt1 .final.pdf")).toBe("_lpt1 .final");
    expect(outputStem("console.pdf")).toBe("console");
  });

  it("replaces control characters", () => {
    expect(outputStem("a\u0001b\u007f.pdf")).toBe("a_b_");
  });
});

describe("candidateName", () => {
  it("candidate_names", () => {
    expect(candidateName("x", 0)).toBe("x.md");
    expect(candidateName("x", 2)).toBe("x (2).md");
  });
});

describe("planNames", () => {
  it("collisions_within_batch", () => {
    const out = planNames([
      { id: "a", name: "report.pdf" },
      { id: "b", name: "report.pdf" },
      { id: "c", name: "Report.PDF" },
    ]);
    expect(out).toEqual([
      { id: "a", output: "report.md" },
      { id: "b", output: "report (1).md" },
      { id: "c", output: "Report (2).md" },
    ]);
  });

  it("does not collide with an earlier suffixed name", () => {
    const out = planNames([
      { id: "a", name: "x (1).pdf" },
      { id: "b", name: "x.pdf" },
      { id: "c", name: "x.pdf" },
    ]);
    expect(out.map((o) => o.output)).toEqual(["x (1).md", "x.md", "x (2).md"]);
  });

  it("keeps distinct names unchanged and in order", () => {
    expect(planNames([{ id: "1", name: "a.pdf" }, { id: "2", name: "b.pdf" }])).toEqual([
      { id: "1", output: "a.md" },
      { id: "2", output: "b.md" },
    ]);
  });
});

describe("archiveName", () => {
  it("uses local time with zero padding", () => {
    expect(archiveName(new Date(2026, 11, 13, 10, 15, 0))).toBe("pdf2md-20261213-101500.zip");
    expect(archiveName(new Date(2027, 0, 2, 3, 4, 5))).toBe("pdf2md-20270102-030405.zip");
  });
});

describe("buildZip", () => {
  it("round-trips names and UTF-8 content", () => {
    const now = new Date(2026, 11, 13, 10, 15, 0);
    const unicode = "# Zażółć gęślą jaźń — 日本語\n";
    const zip = buildZip(
      [
        { output: "report.md", markdown: "# A\n" },
        { output: "report (1).md", markdown: unicode },
        { output: "Müller Büro.md", markdown: "ü" },
      ],
      now,
    );
    const files = unzipSync(zip);
    expect(Object.keys(files).sort()).toEqual(["Müller Büro.md", "report (1).md", "report.md"]);
    expect(strFromU8(files["report.md"])).toBe("# A\n");
    expect(strFromU8(files["report (1).md"])).toBe(unicode);
    expect(strFromU8(files["Müller Büro.md"])).toBe("ü");
  });

  it("produces an empty but valid archive for no entries", () => {
    expect(Object.keys(unzipSync(buildZip([], new Date())))).toEqual([]);
  });
});

describe("triggerDownload", () => {
  afterEach(() => {
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  it("clicks a hidden download link and revokes the URL after 60 s", () => {
    vi.useFakeTimers();
    const create = vi.fn(() => "blob:test");
    const revoke = vi.fn();
    Object.assign(URL, { createObjectURL: create, revokeObjectURL: revoke });
    let clicked: HTMLAnchorElement | null = null;
    const click = vi
      .spyOn(HTMLAnchorElement.prototype, "click")
      .mockImplementation(function (this: HTMLAnchorElement) {
        clicked = this;
      });
    const blob = new Blob(["# x"], { type: "text/markdown" });
    triggerDownload(blob, "report.md");
    expect(create).toHaveBeenCalledWith(blob);
    expect(click).toHaveBeenCalledTimes(1);
    expect(clicked!.download).toBe("report.md");
    expect(clicked!.getAttribute("href")).toBe("blob:test");
    expect(clicked!.isConnected).toBe(false);
    vi.advanceTimersByTime(59_999);
    expect(revoke).not.toHaveBeenCalled();
    vi.advanceTimersByTime(1);
    expect(revoke).toHaveBeenCalledWith("blob:test");
  });
});
