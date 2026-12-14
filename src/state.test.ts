import { describe, expect, it } from "vitest";
import {
  addFiles,
  canConvert,
  clearAll,
  createStore,
  extractFailed,
  fileKey,
  fileName,
  finished,
  initialState,
  isPdfName,
  overallProgress,
  percentOf,
  previewFailed,
  previewLoaded,
  progressed,
  removeFile,
  requeued,
  retryWithPassword,
  savingFinished,
  savingStarted,
  selectFile,
  togglePreviewMode,
  uploadAccepted,
  uploadPercentOf,
  uploadProgress,
  uploadStarted,
  type FileInfo,
  type State,
} from "./state";

function ids() {
  let n = 0;
  return () => `id${++n}`;
}

const MAX = 250 * 1024 * 1024;

/** Browser file info for a name; size and date default to fixed values. */
const info = (name: string, size = 1000, lastModified = 1): FileInfo => ({ name, size, lastModified });

/** Test helper with the shape of the old `addPaths`: names in, result out. */
function addNames(state: State, names: string[], newId: () => string, maxBytes = MAX) {
  return addFiles(state, names.map((n) => info(n)), newId, maxBytes);
}

function withFiles(...names: string[]): State {
  return addNames(initialState(), names, ids()).state;
}

const ok = (id: string, pages = 3, warnings: string[] = []) =>
  ({ id, ok: true, pages, warnings }) as const;

describe("name helpers", () => {
  it("extracts the file name from Windows and POSIX paths", () => {
    expect(fileName("C:\\docs\\a b.pdf")).toBe("a b.pdf");
    expect(fileName("/home/me/a.pdf")).toBe("a.pdf");
  });
  it("recognises PDFs case-insensitively", () => {
    expect(isPdfName("a.PDF")).toBe(true);
    expect(isPdfName("a.pdf.txt")).toBe(false);
    expect(isPdfName("pdf")).toBe(false);
  });
  it("keys a file by name, size and last-modified time", () => {
    expect(fileKey(info("a.pdf", 10, 99))).toBe("a.pdf\u000010\u000099");
    expect(fileKey(info("a.pdf", 10, 99))).not.toBe(fileKey(info("a.pdf", 10, 100)));
  });
});

describe("adding files", () => {
  it("adds PDFs as queued and selects the first", () => {
    const r = addNames(initialState(), ["a.pdf", "b.pdf"], ids());
    expect(r.added.map((f) => f.name)).toEqual(["a.pdf", "b.pdf"]);
    expect(r.added[0]).toMatchObject({ size: 1000, key: fileKey(info("a.pdf")) });
    expect(r.state.files.every((f) => f.status.kind === "queued")).toBe(true);
    expect(r.state.selectedId).toBe("id1");
  });

  it("keeps the current selection when more files arrive", () => {
    let s = withFiles("a.pdf");
    s = addNames(s, ["b.pdf"], ids()).state;
    expect(s.selectedId).toBe("id1");
    expect(s.files).toHaveLength(2);
  });

  it("ignores duplicate files, across calls and within one call", () => {
    let s = withFiles("a.pdf");
    const r = addNames(s, ["a.pdf", "b.pdf", "b.pdf"], ids());
    s = r.state;
    expect(r.added).toHaveLength(1);
    expect(s.files.map((f) => f.name)).toEqual(["a.pdf", "b.pdf"]);
    expect(s.notice).toBeNull();
  });

  it("treats same-named files with a different size or date as different files", () => {
    const r = addFiles(
      initialState(),
      [info("a.pdf", 1, 1), info("a.pdf", 2, 1), info("a.pdf", 1, 2), info("A.pdf", 1, 1)],
      ids(),
      MAX,
    );
    expect(r.added).toHaveLength(4);
  });

  it("adds a PDF over the upload limit as failed with an actionable message", () => {
    const r = addFiles(initialState(), [info("big.pdf", 2_000_001), info("ok.pdf", 2_000_000)], ids(), 2_000_000);
    expect(r.added).toHaveLength(2);
    expect(r.state.files[0].status).toEqual({
      kind: "error",
      code: "too_large",
      message: "This PDF is larger than the 1 MB upload limit.",
      hint: "Split or compress the PDF, then add it again.",
    });
    expect(r.state.files[1].status).toEqual({ kind: "queued" });
  });

  it("states the limit in whole megabytes", () => {
    const r = addFiles(initialState(), [info("big.pdf", MAX + 1)], ids(), MAX);
    expect(r.state.files[0].status).toMatchObject({ message: "This PDF is larger than the 250 MB upload limit." });
  });

  it("rejects non-PDFs with a notice naming them", () => {
    const r = addNames(initialState(), ["a.pdf", "notes.docx", "x.txt"], ids());
    expect(r.rejected).toEqual(["notes.docx", "x.txt"]);
    expect(r.state.files).toHaveLength(1);
    expect(r.state.notice?.tone).toBe("warn");
    expect(r.state.notice?.text).toContain("notes.docx, x.txt");
    expect(r.state.notice?.text).toContain(".pdf");
  });

  it("uses singular wording and caps long name lists", () => {
    const one = addNames(initialState(), ["a.txt"], ids()).state.notice?.text ?? "";
    expect(one).toContain("This file is not a PDF and was skipped");
    const many = addNames(initialState(), ["1.txt", "2.txt", "3.txt", "4.txt", "5.txt"], ids());
    expect(many.state.notice?.text).toContain("1.txt, 2.txt, 3.txt and 2 more");
  });

  it("clears a stale notice when a clean add happens", () => {
    let s = addNames(initialState(), ["x.txt"], ids()).state;
    expect(s.notice).not.toBeNull();
    s = addNames(s, ["a.pdf"], ids()).state;
    expect(s.notice).toBeNull();
  });

  it("drops the previous save summary when files are added", () => {
    let s = withFiles("a.pdf");
    s = { ...s, result: { archive: null, saved: [], failed: [] } };
    expect(addNames(s, ["b.pdf"], ids()).state.result).toBeNull();
  });
});

describe("selection and removal", () => {
  it("select switches the file and asks for a preview only when ready", () => {
    let s = withFiles("a.pdf", "b.pdf");
    s = finished(s, ok("id2"));
    s = selectFile(s, "id2");
    expect(s.selectedId).toBe("id2");
    expect(s.preview.kind).toBe("loading");
    s = selectFile(s, "id1");
    expect(s.preview.kind).toBe("none");
  });

  it("selecting an unknown id changes nothing", () => {
    const s = withFiles("a.pdf");
    expect(selectFile(s, "nope")).toBe(s);
  });

  it("removing the selected file selects its neighbour", () => {
    let s = withFiles("a.pdf", "b.pdf", "c.pdf");
    s = selectFile(s, "id2");
    s = removeFile(s, "id2");
    expect(s.selectedId).toBe("id3");
    s = removeFile(s, "id3");
    expect(s.selectedId).toBe("id1");
    s = removeFile(s, "id1");
    expect(s.selectedId).toBeNull();
    expect(s.preview.kind).toBe("none");
  });

  it("removing another file keeps the selection", () => {
    let s = withFiles("a.pdf", "b.pdf");
    s = removeFile(s, "id2");
    expect(s.selectedId).toBe("id1");
  });

  it("clear all empties everything", () => {
    let s = withFiles("a.pdf", "b.pdf");
    s = clearAll(s);
    expect(s.files).toEqual([]);
    expect(s.selectedId).toBeNull();
  });

  it("the first file added after clearing becomes selected", () => {
    let s = clearAll(withFiles("a.pdf"));
    s = addNames(s, ["z.pdf"], ids()).state;
    expect(s.selectedId).toBe(s.files[0].id);
  });
});

describe("progress", () => {
  it("moves queued to extracting and records the page count", () => {
    let s = withFiles("a.pdf");
    s = progressed(s, "id1", 0, 0);
    expect(s.files[0].status).toEqual({ kind: "extracting", done: 0, total: 0 });
    expect(s.files[0].pages).toBeNull();
    s = progressed(s, "id1", 5, 20);
    expect(s.files[0].pages).toBe(20);
    expect(percentOf(s.files[0])).toBe(25);
  });

  it("never moves backwards for the same total", () => {
    let s = withFiles("a.pdf");
    s = progressed(s, "id1", 10, 20);
    s = progressed(s, "id1", 8, 20);
    expect(s.files[0].status).toMatchObject({ done: 10 });
  });

  it("ignores progress for unknown or finished files", () => {
    let s = withFiles("a.pdf");
    expect(progressed(s, "zzz", 1, 2)).toBe(s);
    s = finished(s, ok("id1"));
    expect(progressed(s, "id1", 1, 3)).toBe(s);
  });

  it("aggregates pages across files", () => {
    let s = withFiles("a.pdf", "b.pdf", "c.pdf");
    s = progressed(s, "id1", 10, 40);
    s = progressed(s, "id2", 0, 0);
    s = finished(s, ok("id3", 60));
    const o = overallProgress(s);
    expect(o).toMatchObject({ active: 2, ready: 1, tracked: 3, pagesDone: 70, pagesTotal: 100, percent: 70 });
  });

  it("excludes password and failed files from the aggregate", () => {
    let s = withFiles("a.pdf", "b.pdf", "c.pdf");
    s = finished(s, { id: "id1", ok: false, error: { code: "password_required", message: "m", hint: "h" } });
    s = finished(s, { id: "id2", ok: false, error: { code: "corrupt", message: "m", hint: "h" } });
    s = finished(s, ok("id3", 4));
    const o = overallProgress(s);
    expect(o).toMatchObject({ active: 0, tracked: 1, pagesDone: 4, pagesTotal: 4, percent: 100 });
  });

  it("reports no percent before any page total is known", () => {
    const s = withFiles("a.pdf");
    expect(overallProgress(s).percent).toBeNull();
  });
});

describe("completion", () => {
  it("marks a file ready with its page count and warnings", () => {
    let s = withFiles("a.pdf");
    s = finished(s, ok("id1", 7, ["Page 2: skipped"]));
    expect(s.files[0].pages).toBe(7);
    expect(s.files[0].status).toEqual({ kind: "ready", warnings: ["Page 2: skipped"] });
  });

  it("requests a preview when the selected file becomes ready", () => {
    let s = withFiles("a.pdf");
    s = finished(s, ok("id1"));
    expect(s.preview).toMatchObject({ kind: "loading", id: "id1" });
  });

  it("does not request a preview for a file that is not selected", () => {
    let s = withFiles("a.pdf", "b.pdf");
    s = finished(s, ok("id2"));
    expect(s.preview.kind).toBe("none");
  });

  it("keeps error code, message and hint", () => {
    let s = withFiles("a.pdf");
    s = finished(s, {
      id: "id1",
      ok: false,
      error: { code: "no_text_layer", message: "No text.", hint: "Run OCR first." },
    });
    expect(s.files[0].status).toEqual({
      kind: "error",
      code: "no_text_layer",
      message: "No text.",
      hint: "Run OCR first.",
    });
  });

  it("ignores events for removed files", () => {
    const s = withFiles("a.pdf");
    expect(finished(s, ok("ghost"))).toBe(s);
  });

  it("supplies a message when the backend sends none", () => {
    const s = finished(withFiles("a.pdf"), { id: "id1", ok: false });
    expect(s.files[0].status).toMatchObject({ kind: "error" });
  });

  it("extractFailed turns an IPC failure into an actionable error", () => {
    const s = extractFailed(withFiles("a.pdf"), "id1", "boom");
    const st = s.files[0].status;
    expect(st.kind).toBe("error");
    if (st.kind === "error") {
      expect(st.message).toBe("boom");
      expect(st.hint).toBe("Remove the file and add it again. If this keeps happening, reload the page.");
    }
  });
});

describe("password flow", () => {
  const needPw = { code: "password_required", message: "m", hint: "h" };

  it("password_required parks the file awaiting a password", () => {
    const s = finished(withFiles("a.pdf"), { id: "id1", ok: false, error: needPw });
    expect(s.files[0].status).toEqual({ kind: "password", wrong: false });
  });

  it("retrying queues the file to be uploaded again", () => {
    let s = finished(withFiles("a.pdf"), { id: "id1", ok: false, error: needPw });
    s = retryWithPassword(s, "id1");
    expect(s.files[0].status).toEqual({ kind: "queued" });
  });

  it("wrong_password flags the retry as wrong", () => {
    let s = finished(withFiles("a.pdf"), { id: "id1", ok: false, error: needPw });
    s = retryWithPassword(s, "id1");
    s = finished(s, { id: "id1", ok: false, error: { code: "wrong_password", message: "m", hint: "h" } });
    expect(s.files[0].status).toEqual({ kind: "password", wrong: true });
  });

  it("a correct password ends in ready", () => {
    let s = finished(withFiles("a.pdf"), { id: "id1", ok: false, error: needPw });
    s = retryWithPassword(s, "id1");
    s = finished(s, ok("id1", 9));
    expect(s.files[0].status.kind).toBe("ready");
  });

  it("retry is ignored unless a password is awaited", () => {
    const s = withFiles("a.pdf");
    expect(retryWithPassword(s, "id1")).toBe(s);
  });
});

describe("convert-enabled rule", () => {
  it("is off with no files and while nothing is ready", () => {
    expect(canConvert(initialState())).toBe(false);
    let s = withFiles("a.pdf");
    expect(canConvert(s)).toBe(false);
    s = progressed(s, "id1", 1, 4);
    expect(canConvert(s)).toBe(false);
  });

  it("turns on as soon as one file is ready, even while others extract", () => {
    let s = withFiles("a.pdf", "b.pdf");
    s = progressed(s, "id1", 1, 4);
    s = finished(s, ok("id2"));
    expect(canConvert(s)).toBe(true);
  });

  it("stays off for password-required and failed files", () => {
    let s = withFiles("a.pdf", "b.pdf");
    s = finished(s, { id: "id1", ok: false, error: { code: "password_required", message: "", hint: "" } });
    s = finished(s, { id: "id2", ok: false, error: { code: "corrupt", message: "", hint: "" } });
    expect(canConvert(s)).toBe(false);
  });

  it("is off while saving and back on afterwards", () => {
    let s = finished(withFiles("a.pdf"), ok("id1"));
    s = savingStarted(s);
    expect(canConvert(s)).toBe(false);
    s = savingFinished(s, { archive: null, saved: [], failed: [] });
    expect(canConvert(s)).toBe(true);
  });
});

describe("preview results", () => {
  it("stores loaded text for the matching request only", () => {
    let s = finished(withFiles("a.pdf"), ok("id1"));
    const p = s.preview;
    if (p.kind !== "loading") throw new Error("expected loading");
    expect(previewLoaded(s, "id1", p.seq + 1, "stale")).toBe(s);
    s = previewLoaded(s, "id1", p.seq, "# Title");
    expect(s.preview).toEqual({ kind: "ready", id: "id1", text: "# Title" });
  });

  it("drops a late answer after the selection moved", () => {
    let s = withFiles("a.pdf", "b.pdf");
    s = finished(s, ok("id1"));
    const p = s.preview;
    if (p.kind !== "loading") throw new Error("expected loading");
    s = selectFile(s, "id2");
    expect(previewLoaded(s, "id1", p.seq, "late")).toBe(s);
  });

  it("records failures", () => {
    let s = finished(withFiles("a.pdf"), ok("id1"));
    const p = s.preview;
    if (p.kind !== "loading") throw new Error("expected loading");
    s = previewFailed(s, "id1", p.seq, "gone");
    expect(s.preview).toEqual({ kind: "error", id: "id1", message: "gone" });
  });
});

describe("store", () => {
  it("notifies subscribers only on change and supports unsubscribe", () => {
    const store = createStore();
    let calls = 0;
    const off = store.subscribe(() => calls++);
    store.update((s) => s);
    expect(calls).toBe(0);
    store.update((s) => addNames(s, ["a.pdf"], ids()).state);
    expect(calls).toBe(1);
    off();
    store.update((s) => addNames(s, ["b.pdf"], ids()).state);
    expect(calls).toBe(1);
  });
});

describe("preview mode", () => {
  it("starts on the rendered view and toggles both ways", () => {
    const s = initialState();
    expect(s.previewMode).toBe("markdown");
    const raw = togglePreviewMode(s);
    expect(raw.previewMode).toBe("raw");
    expect(togglePreviewMode(raw).previewMode).toBe("markdown");
  });

  it("keeps the chosen mode when the selection changes", () => {
    let s = togglePreviewMode(withFiles("a.pdf", "b.pdf"));
    s = selectFile(s, "id2");
    expect(s.previewMode).toBe("raw");
  });
});

describe("uploading", () => {
  it("uploadStarted moves a queued file to uploading 0 of its size", () => {
    const s = uploadStarted(withFiles("a.pdf"), "id1");
    expect(s.files[0].status).toEqual({ kind: "uploading", sent: 0, total: 1000 });
  });

  it("uploadStarted is ignored unless the file is queued", () => {
    let s = finished(withFiles("a.pdf"), ok("id1"));
    expect(uploadStarted(s, "id1")).toBe(s);
    s = withFiles("a.pdf");
    expect(uploadStarted(s, "nope")).toBe(s);
  });

  it("uploadProgress records progress and never moves backwards for the same total", () => {
    let s = uploadStarted(withFiles("a.pdf"), "id1");
    s = uploadProgress(s, "id1", 400, 1000);
    expect(s.files[0].status).toEqual({ kind: "uploading", sent: 400, total: 1000 });
    expect(uploadPercentOf(s.files[0])).toBe(40);
    s = uploadProgress(s, "id1", 300, 1000);
    expect(s.files[0].status).toMatchObject({ sent: 400 });
    s = uploadProgress(s, "id1", 500, 1200);
    expect(s.files[0].status).toEqual({ kind: "uploading", sent: 500, total: 1200 });
  });

  it("uploadProgress returns the same state when nothing changes", () => {
    let s = uploadStarted(withFiles("a.pdf"), "id1");
    s = uploadProgress(s, "id1", 400, 1000);
    expect(uploadProgress(s, "id1", 400, 1000)).toBe(s);
    expect(uploadProgress(s, "id1", 100, 1000)).toBe(s);
  });

  it("uploadProgress is ignored unless the file is uploading", () => {
    const s = withFiles("a.pdf");
    expect(uploadProgress(s, "id1", 1, 2)).toBe(s);
    expect(uploadProgress(s, "zzz", 1, 2)).toBe(s);
  });

  it("uploadPercentOf is null before a total is known and for other statuses", () => {
    let s = withFiles("a.pdf");
    expect(uploadPercentOf(s.files[0])).toBeNull();
    s = uploadStarted(s, "id1");
    s = uploadProgress(s, "id1", 0, 0);
    expect(uploadPercentOf(s.files[0])).toBeNull();
    s = uploadProgress(s, "id1", 5, 4);
    expect(uploadPercentOf(s.files[0])).toBe(100);
  });

  it("percentOf stays null while uploading", () => {
    const s = uploadProgress(uploadStarted(withFiles("a.pdf"), "id1"), "id1", 500, 1000);
    expect(percentOf(s.files[0])).toBeNull();
  });

  it("uploadAccepted puts an uploading file back in the queue", () => {
    let s = uploadStarted(withFiles("a.pdf"), "id1");
    s = uploadAccepted(s, "id1");
    expect(s.files[0].status).toEqual({ kind: "queued" });
    expect(uploadAccepted(s, "id1")).toBe(s);
  });

  it("progressed and finished accept an uploading file", () => {
    let s = uploadStarted(withFiles("a.pdf", "b.pdf"), "id1");
    s = uploadStarted(s, "id2");
    s = progressed(s, "id1", 2, 8);
    expect(s.files[0].status).toEqual({ kind: "extracting", done: 2, total: 8 });
    s = finished(s, ok("id2", 5));
    expect(s.files[1].status.kind).toBe("ready");
  });

  it("requeued sends an uploading or extracting file back to the queue", () => {
    let s = uploadStarted(withFiles("a.pdf", "b.pdf"), "id1");
    s = requeued(s, "id1");
    expect(s.files[0].status).toEqual({ kind: "queued" });
    s = progressed(s, "id2", 0, 0);
    s = requeued(s, "id2");
    expect(s.files[1].status).toEqual({ kind: "queued" });
  });

  it("requeued is ignored for queued, finished and unknown files", () => {
    let s = withFiles("a.pdf");
    expect(requeued(s, "id1")).toBe(s);
    expect(requeued(s, "zzz")).toBe(s);
    s = finished(s, ok("id1"));
    expect(requeued(s, "id1")).toBe(s);
  });

  it("uploading files count as active and tracked but add no pages", () => {
    let s = withFiles("a.pdf", "b.pdf");
    s = uploadStarted(s, "id1");
    s = uploadProgress(s, "id1", 999, 1000);
    s = finished(s, ok("id2", 6));
    expect(overallProgress(s)).toMatchObject({
      active: 1,
      ready: 1,
      tracked: 2,
      pagesDone: 6,
      pagesTotal: 6,
      percent: 100,
    });
  });

  it("an uploading file does not enable Convert", () => {
    const s = uploadStarted(withFiles("a.pdf"), "id1");
    expect(canConvert(s)).toBe(false);
  });

  it("a password retry can be uploaded again", () => {
    let s = finished(withFiles("a.pdf"), {
      id: "id1",
      ok: false,
      error: { code: "password_required", message: "m", hint: "h" },
    });
    s = retryWithPassword(s, "id1");
    s = uploadStarted(s, "id1");
    expect(s.files[0].status.kind).toBe("uploading");
  });
});
