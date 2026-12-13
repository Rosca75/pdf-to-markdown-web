import { strFromU8, unzipSync } from "fflate";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { Api, ConvertHandlers, ConvertResult, DonePayload, Me } from "./api";
import { MAX_RETRIES, mount, NO_TEXT_YET, type App } from "./app";
import { fileKey } from "./state";
import { PREVIEW_LIMIT, truncatePreview } from "./view/preview";

/* ---------- harness ---------- */

interface Call {
  /** Id of the file this upload is for (looked up when `convert` is called). */
  id: string;
  file: File;
  password: string | undefined;
  h: ConvertHandlers;
  abort: ReturnType<typeof vi.fn>;
}

interface Harness {
  app: App;
  root: HTMLElement;
  api: ReturnType<typeof makeApi>["api"];
  calls: Call[];
  copy: ReturnType<typeof vi.fn>;
  download: ReturnType<typeof vi.fn<(blob: Blob, name: string) => void>>;
  /** The latest upload for a file id. */
  call(id: string): Call;
  progress(id: string, done: number, total: number): void;
  /** Terminal event; a successful one carries `# Markdown of <id>` unless `md` is given. */
  done(d: DonePayload, md?: string): void;
}

const ME: Me = {
  version: "1.0.0",
  commit: "abc1234",
  authMode: "easyauth",
  user: { name: "Test User", upn: "test.user@example.com" },
  limits: { maxUploadBytes: 2_000_000, maxParallelUploads: 2, convertTimeoutSecs: 300 },
  signOutUrl: "/.auth/logout",
};

const ANON: Me = { ...ME, authMode: "none", user: null, signOutUrl: null };

const NOW = new Date(2026, 11, 13, 10, 15, 0);

function makeApi(me: Me, calls: Call[], idOf: (file: File) => string) {
  const api = {
    me: vi.fn<Api["me"]>(async () => me),
    convert: vi.fn<Api["convert"]>((file, password, h) => {
      const abort = vi.fn();
      calls.push({ id: idOf(file), file, password, h, abort });
      return { abort };
    }),
  };
  return { api };
}

const flush = () => new Promise<void>((r) => setTimeout(r, 0));

let current: Harness | null = null;

async function setup(opts: { me?: Me } = {}): Promise<Harness> {
  const root = document.createElement("div");
  document.body.append(root);
  const calls: Call[] = [];
  let app: App | null = null;
  const idOf = (file: File) => {
    const key = fileKey(file);
    const f = app?.store.get().files.find((x) => x.key === key && x.status.kind === "uploading");
    return f?.id ?? "?";
  };
  const { api } = makeApi(opts.me ?? ME, calls, idOf);
  const copy = vi.fn(async () => undefined);
  const download = vi.fn<(blob: Blob, name: string) => void>();
  let n = 0;
  app = await mount(root, {
    api,
    me: opts.me ?? ME,
    newId: () => `id${++n}`,
    copy,
    now: () => NOW,
    download,
  });
  const mounted = app;
  const callFor = (id: string): Call => {
    const found = [...calls].reverse().find((c) => c.id === id);
    if (!found) throw new Error(`no convert call for ${id}`);
    return found;
  };
  const h: Harness = {
    app: mounted,
    root,
    api,
    calls,
    copy,
    download,
    call: callFor,
    progress: (id, done, total) => callFor(id).h.onProgress(done, total),
    done: (d, md) => {
      const { id, ...rest } = d;
      const result: ConvertResult = rest;
      callFor(id).h.onDone(result, d.ok ? (md ?? `# Markdown of ${id}`) : undefined);
    },
  };
  current = h;
  return h;
}

afterEach(() => {
  current?.app.dispose();
  current?.root.remove();
  current = null;
  vi.useRealTimers();
  vi.restoreAllMocks();
});

const q = <T extends Element = HTMLElement>(h: Harness, sel: string): T => {
  const found = h.root.querySelector<T>(sel);
  if (!found) throw new Error(`no element for ${sel}`);
  return found;
};
const qa = (h: Harness, sel: string) => [...h.root.querySelectorAll<HTMLElement>(sel)];
const text = (h: Harness, sel: string) => q(h, sel).textContent?.trim() ?? "";
const apiOf = (h: Harness) => h.api;

const convertBtn = (h: Harness) => q<HTMLButtonElement>(h, "#convert");
const rows = (h: Harness) => qa(h, "#files > li");
const chips = (h: Harness) => rows(h).map((li) => li.querySelector(".chip")?.textContent);

/** A PDF-named File; the same name and options give the same duplicate key. */
function pdf(name: string, opts: { size?: number; lastModified?: number } = {}): File {
  const body = opts.size === undefined ? `%PDF-1.7 ${name}` : new Uint8Array(opts.size);
  return new File([body], name, { type: "application/pdf", lastModified: opts.lastModified ?? 1 });
}

const asFile = (f: string | File) => (typeof f === "string" ? pdf(f) : f);

/** Choose files through the hidden file input, as the browser does after a click. */
async function addViaInput(h: Harness, ...files: (string | File)[]) {
  const input = q<HTMLInputElement>(h, "#file-input");
  Object.defineProperty(input, "files", { value: files.map(asFile), configurable: true });
  input.dispatchEvent(new Event("change", { bubbles: true }));
}

/** A window-level HTML5 drag event carrying files. */
function dragEvent(type: string, files: (string | File)[] = [], types = ["Files"]): Event {
  const ev = new Event(type, { bubbles: true, cancelable: true });
  Object.defineProperty(ev, "dataTransfer", {
    value: { types, files: files.map(asFile), dropEffect: "none" },
  });
  return ev;
}

function drop(...files: (string | File)[]) {
  window.dispatchEvent(dragEvent("drop", files));
}

const okDone = (id: string, pages = 3): DonePayload => ({ id, ok: true, pages, warnings: [] });

async function readBlob(blob: Blob): Promise<Uint8Array> {
  return new Uint8Array(await blob.arrayBuffer());
}

/* ---------- tests ---------- */

describe("welcome state", () => {
  it("shows an empty preview, a disabled Convert button and a focusable drop zone", async () => {
    const h = await setup();
    expect(convertBtn(h).disabled).toBe(true);
    expect(convertBtn(h).textContent).toBe("Convert to Markdown");
    expect(text(h, "#bar-status")).toBe("No files yet");
    expect(text(h, "#pv-state-title")).toContain("Add PDFs");
    expect(q(h, "#pv-text").hidden).toBe(true);
    expect(q<HTMLButtonElement>(h, "#copy").disabled).toBe(true);
    expect(q<HTMLButtonElement>(h, "#pv-mode").disabled).toBe(true);
    expect(q(h, "#progress").hidden).toBe(true);
    expect(q(h, "#list-head").hidden).toBe(true);
    const dz = q(h, "#dropzone");
    expect(dz.getAttribute("tabindex")).toBe("0");
    expect(dz.getAttribute("role")).toBe("button");
    expect(dz.classList.contains("is-compact")).toBe(false);
  });

  it("shows the web tagline", async () => {
    const h = await setup();
    expect(text(h, ".tagline")).toBe("PDF in, Markdown out. Files are converted in memory and never stored.");
  });

  it("has a hidden PDF file input that accepts several files", async () => {
    const h = await setup();
    const input = q<HTMLInputElement>(h, "#file-input");
    expect(input.type).toBe("file");
    expect(input.accept).toBe(".pdf,application/pdf");
    expect(input.multiple).toBe(true);
    expect(input.hidden).toBe(true);
  });
});

describe("user badge", () => {
  it("shows the signed-in name and a Sign out link", async () => {
    const h = await setup();
    expect(q(h, "#user").hidden).toBe(false);
    expect(text(h, "#user-name")).toBe("Test User");
    const link = q<HTMLAnchorElement>(h, "#sign-out");
    expect(link.hidden).toBe(false);
    expect(link.textContent).toBe("Sign out");
    expect(link.getAttribute("href")).toBe("/.auth/logout");
  });

  it("shows Anonymous without a link in interim mode", async () => {
    const h = await setup({ me: ANON });
    expect(q(h, "#user").hidden).toBe(false);
    expect(text(h, "#user-name")).toBe("Anonymous");
    expect(q(h, "#sign-out").hidden).toBe(true);
  });

  it("uses the sign-out address from the server", async () => {
    const h = await setup({ me: { ...ME, signOutUrl: "/.auth/logout?post_logout_redirect_uri=/" } });
    expect(q(h, "#sign-out").getAttribute("href")).toBe("/.auth/logout?post_logout_redirect_uri=/");
  });
});

describe("adding files", () => {
  it("opens the file chooser on click and uploads each file", async () => {
    const h = await setup();
    const click = vi.spyOn(q<HTMLInputElement>(h, "#file-input"), "click");
    q(h, "#dropzone").click();
    expect(click).toHaveBeenCalledTimes(1);
    await addViaInput(h, "a.pdf", "b.pdf");
    expect(apiOf(h).convert).toHaveBeenCalledTimes(2);
    expect(h.calls.map((c) => [c.id, c.file.name, c.password])).toEqual([
      ["id1", "a.pdf", undefined],
      ["id2", "b.pdf", undefined],
    ]);
    expect(rows(h).map((li) => li.querySelector(".file-name")?.textContent)).toEqual(["a.pdf", "b.pdf"]);
    expect(chips(h)).toEqual(["Uploading 0%", "Uploading 0%"]);
    expect(q(h, "#dropzone").classList.contains("is-compact")).toBe(true);
  });

  it.each(["Enter", " "])("opens the file chooser with the %j key", async (key) => {
    const h = await setup();
    const click = vi.spyOn(q<HTMLInputElement>(h, "#file-input"), "click");
    const ev = new KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });
    q(h, "#dropzone").dispatchEvent(ev);
    expect(ev.defaultPrevented).toBe(true);
    expect(click).toHaveBeenCalledTimes(1);
  });

  it("does nothing when the chooser is cancelled", async () => {
    const h = await setup();
    await addViaInput(h);
    expect(rows(h)).toHaveLength(0);
    expect(apiOf(h).convert).not.toHaveBeenCalled();
  });

  it("ignores a file that is already in the list", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    await addViaInput(h, "a.pdf", "b.pdf");
    expect(rows(h)).toHaveLength(2);
    expect(apiOf(h).convert).toHaveBeenCalledTimes(2);
  });

  it("resets the input so the same file can be added again after removal", async () => {
    const h = await setup();
    const input = q<HTMLInputElement>(h, "#file-input");
    const value = vi.spyOn(input, "value", "set");
    await addViaInput(h, "a.pdf");
    expect(value).toHaveBeenCalledWith("");
    q<HTMLButtonElement>(h, ".file-remove").click();
    await addViaInput(h, "a.pdf");
    expect(rows(h)).toHaveLength(1);
    expect(apiOf(h).convert).toHaveBeenCalledTimes(2);
  });

  it("marks a file as failed when the upload is interrupted", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.done({
      id: "id1",
      ok: false,
      error: {
        code: "upload_failed",
        message: "The upload was interrupted.",
        hint: "Check your connection, then remove the file and add it again.",
      },
    });
    expect(rows(h)[0].dataset.status).toBe("error");
    expect(rows(h)[0].textContent).toContain("The upload was interrupted.");
  });

  it("adds a file over the upload limit as failed and never uploads it", async () => {
    const h = await setup();
    await addViaInput(h, pdf("big.pdf", { size: 2_000_001 }));
    expect(apiOf(h).convert).not.toHaveBeenCalled();
    const li = rows(h)[0];
    expect(li.dataset.status).toBe("error");
    expect(li.querySelector(".chip")?.textContent).toBe("Failed");
    expect(li.querySelector(".file-error")?.textContent).toBe("This PDF is larger than the 1 MB upload limit.");
    expect(li.querySelector(".file-hint")?.textContent).toBe("Split or compress the PDF, then add it again.");
  });

  it("shows name and size as the row tooltip", async () => {
    const h = await setup();
    await addViaInput(h, pdf("report.pdf", { size: 1536 }));
    expect(rows(h)[0].querySelector(".file-main")?.getAttribute("title")).toBe("report.pdf · 1.5 KB");
  });
});

describe("upload scheduling", () => {
  it("runs at most two uploads at once and starts the next when one finishes", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf", "c.pdf");
    expect(h.calls.map((c) => c.id)).toEqual(["id1", "id2"]);
    expect(chips(h)[2]).toBe("Queued");
    h.done(okDone("id1"));
    expect(h.calls.map((c) => c.id)).toEqual(["id1", "id2", "id3"]);
    expect(chips(h)[2]).toBe("Uploading 0%");
  });

  it("keeps a slot busy while the server has the file", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf", "c.pdf");
    h.call("id1").h.onAccepted();
    h.progress("id2", 1, 3);
    expect(apiOf(h).convert).toHaveBeenCalledTimes(2);
  });

  it("honours a lower server limit", async () => {
    const h = await setup({ me: { ...ME, limits: { ...ME.limits, maxParallelUploads: 1 } } });
    await addViaInput(h, "a.pdf", "b.pdf");
    expect(apiOf(h).convert).toHaveBeenCalledTimes(1);
    h.done({ id: "id1", ok: false, error: { code: "corrupt", message: "m", hint: "h" } });
    expect(apiOf(h).convert).toHaveBeenCalledTimes(2);
  });

  it("a removed upload frees its slot", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf", "c.pdf");
    q<HTMLButtonElement>(h, "li[data-id=id1] .file-remove").click();
    expect(h.call("id1").abort).toHaveBeenCalledTimes(1);
    expect(h.calls.map((c) => c.id)).toEqual(["id1", "id2", "id3"]);
  });

  it("retries a busy answer after the delay the server asks for", async () => {
    vi.useFakeTimers();
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.call("id1").h.onRetry(5000);
    expect(chips(h)).toEqual(["Queued"]);
    expect(apiOf(h).convert).toHaveBeenCalledTimes(1);
    vi.advanceTimersByTime(4999);
    expect(apiOf(h).convert).toHaveBeenCalledTimes(1);
    vi.advanceTimersByTime(1);
    expect(apiOf(h).convert).toHaveBeenCalledTimes(2);
    expect(chips(h)).toEqual(["Uploading 0%"]);
    h.done(okDone("id1"));
    expect(rows(h)[0].dataset.status).toBe("ready");
  });

  it("lets other files use the slot while one waits to retry", async () => {
    vi.useFakeTimers();
    const h = await setup({ me: { ...ME, limits: { ...ME.limits, maxParallelUploads: 1 } } });
    await addViaInput(h, "a.pdf", "b.pdf");
    h.call("id1").h.onRetry(5000);
    expect(h.calls.map((c) => c.id)).toEqual(["id1", "id2"]);
    h.done(okDone("id2"));
    expect(apiOf(h).convert).toHaveBeenCalledTimes(2);
    vi.advanceTimersByTime(5000);
    expect(h.calls.map((c) => c.id)).toEqual(["id1", "id2", "id1"]);
  });

  it("gives up with server_busy after too many busy answers in a row", async () => {
    vi.useFakeTimers();
    const h = await setup();
    await addViaInput(h, "a.pdf");
    for (let i = 0; i < MAX_RETRIES; i++) {
      h.call("id1").h.onRetry(1000);
      vi.advanceTimersByTime(1000);
    }
    expect(apiOf(h).convert).toHaveBeenCalledTimes(MAX_RETRIES + 1);
    h.call("id1").h.onRetry(1000);
    vi.advanceTimersByTime(60_000);
    expect(apiOf(h).convert).toHaveBeenCalledTimes(MAX_RETRIES + 1);
    const li = rows(h)[0];
    expect(li.dataset.status).toBe("error");
    expect(li.querySelector(".file-error")?.textContent).toBe("The server is busy converting other files.");
    expect(li.querySelector(".file-hint")?.textContent).toBe(
      "Wait a minute, then remove the file and add it again.",
    );
  });

  it("an accepted upload resets the busy counter", async () => {
    vi.useFakeTimers();
    const h = await setup();
    await addViaInput(h, "a.pdf");
    for (let i = 0; i < MAX_RETRIES; i++) {
      h.call("id1").h.onRetry(1000);
      vi.advanceTimersByTime(1000);
    }
    h.call("id1").h.onAccepted();
    h.call("id1").h.onRetry(1000);
    expect(rows(h)[0].dataset.status).toBe("queued");
  });

  it("a file removed while waiting to retry is not uploaded again", async () => {
    vi.useFakeTimers();
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.call("id1").h.onRetry(5000);
    q<HTMLButtonElement>(h, ".file-remove").click();
    vi.advanceTimersByTime(10_000);
    expect(apiOf(h).convert).toHaveBeenCalledTimes(1);
  });
});

describe("drag and drop", () => {
  it("adds dropped PDFs and rejects the rest by name", async () => {
    const h = await setup();
    drop("a.pdf", new File(["x"], "notes.docx"), new File(["x"], "pic.png"));
    expect(apiOf(h).convert).toHaveBeenCalledTimes(1);
    expect(rows(h)).toHaveLength(1);
    expect(q(h, "#notice").hidden).toBe(false);
    expect(text(h, "#notice-text")).toContain("notes.docx, pic.png");
  });

  it("dropping only non-PDFs starts nothing", async () => {
    const h = await setup();
    drop(new File(["x"], "a.txt"));
    expect(apiOf(h).convert).not.toHaveBeenCalled();
    expect(text(h, "#notice-text")).toContain("a.txt");
    expect(text(h, "#notice-text")).toBe(
      "This file is not a PDF and was skipped: a.txt. Choose files that end in .pdf.",
    );
  });

  it("highlights the drop zone while dragging and clears on leave and drop", async () => {
    const h = await setup();
    const dz = q(h, "#dropzone");
    window.dispatchEvent(dragEvent("dragenter"));
    expect(dz.classList.contains("is-dragging")).toBe(true);
    expect(text(h, "#dz-title")).toBe("Release to add the files");
    window.dispatchEvent(dragEvent("dragleave"));
    expect(dz.classList.contains("is-dragging")).toBe(false);
    window.dispatchEvent(dragEvent("dragenter"));
    drop("a.pdf");
    expect(dz.classList.contains("is-dragging")).toBe(false);
    expect(rows(h)).toHaveLength(1);
  });

  it("stays highlighted while moving over child elements", async () => {
    const h = await setup();
    const dz = q(h, "#dropzone");
    window.dispatchEvent(dragEvent("dragenter"));
    window.dispatchEvent(dragEvent("dragenter"));
    window.dispatchEvent(dragEvent("dragleave"));
    expect(dz.classList.contains("is-dragging")).toBe(true);
    window.dispatchEvent(dragEvent("dragleave"));
    expect(dz.classList.contains("is-dragging")).toBe(false);
  });

  it("ignores drags that carry no files", async () => {
    const h = await setup();
    window.dispatchEvent(dragEvent("dragenter", [], ["text/plain"]));
    expect(q(h, "#dropzone").classList.contains("is-dragging")).toBe(false);
  });

  it("accepts the drop instead of letting the browser open the file", async () => {
    await setup();
    const over = dragEvent("dragover");
    window.dispatchEvent(over);
    expect(over.defaultPrevented).toBe(true);
    expect((over as Event & { dataTransfer: DataTransfer }).dataTransfer.dropEffect).toBe("copy");
    const dropped = dragEvent("drop", []);
    window.dispatchEvent(dropped);
    expect(dropped.defaultPrevented).toBe(true);
  });

  it("stops listening after dispose", async () => {
    const h = await setup();
    h.app.dispose();
    drop("a.pdf");
    expect(rows(h)).toHaveLength(0);
  });

  it("the notice can be dismissed", async () => {
    const h = await setup();
    drop(new File(["x"], "a.txt"));
    q(h, "#notice-dismiss").click();
    expect(q(h, "#notice").hidden).toBe(true);
  });
});

describe("statuses and progress", () => {
  it("shows upload percentage with a small progress bar", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.call("id1").h.onUploadProgress(400, 1000);
    const li = rows(h)[0];
    expect(li.dataset.status).toBe("uploading");
    expect(li.querySelector(".chip")?.textContent).toBe("Uploading 40%");
    expect(li.querySelector<HTMLElement>(".file-extra")?.hidden).toBe(false);
    const bar = li.querySelector(".file-extra [role=progressbar]");
    expect(bar?.getAttribute("aria-label")).toBe("Upload progress for a.pdf");
    expect(bar?.getAttribute("aria-valuenow")).toBe("40");
    expect(text(h, "#pv-state-title")).toBe("Uploading… 40%");
    expect(text(h, "#pv-state-body")).toBe("The preview of a.pdf appears when extraction finishes.");
    expect(text(h, "#progress-text")).toBe("Starting 1 file…");
  });

  it("shows Uploading without a percentage while the size is unknown", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.call("id1").h.onUploadProgress(0, 0);
    expect(chips(h)).toEqual(["Uploading"]);
  });

  it("goes back to Queued once the server has the file", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.call("id1").h.onUploadProgress(1000, 1000);
    h.call("id1").h.onAccepted();
    expect(chips(h)).toEqual(["Queued"]);
    h.progress("id1", 0, 0);
    expect(chips(h)).toEqual(["Extracting"]);
  });

  it("shows extracting percentage per file and overall progress", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf");
    h.progress("id1", 5, 10);
    h.progress("id2", 0, 0);
    expect(rows(h)[0].querySelector(".chip")?.textContent).toBe("Extracting 50%");
    expect(rows(h)[1].querySelector(".chip")?.textContent).toBe("Extracting");
    const bar = rows(h)[0].querySelector(".file-extra [role=progressbar]");
    expect(bar?.getAttribute("aria-valuenow")).toBe("50");
    expect(bar?.getAttribute("aria-label")).toBe("Extraction progress for a.pdf");
    expect(q(h, "#progress").hidden).toBe(false);
    expect(text(h, "#progress-text")).toContain("5 of 10 pages (50%)");
    expect(q(h, "#progress-bar").getAttribute("aria-valuenow")).toBe("50");
    expect(rows(h)[0].querySelector(".file-meta")?.textContent).toBe("10 pages");
  });

  it("turns a file Ready and completes the overall bar", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.progress("id1", 2, 4);
    h.done(okDone("id1", 4));
    await flush();
    expect(rows(h)[0].querySelector(".chip")?.textContent).toBe("Ready");
    expect(text(h, "#progress-text")).toContain("1 file extracted, 4 pages");
    expect(q(h, "#progress-bar").getAttribute("aria-valuenow")).toBe("100");
    expect(text(h, "#bar-status")).toBe("1 of 1 file ready");
  });

  it("shows error message and hint from the backend", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.done({
      id: "id1",
      ok: false,
      error: { code: "no_text_layer", message: "No text found.", hint: "Run OCR first." },
    });
    const li = rows(h)[0];
    expect(li.dataset.status).toBe("error");
    expect(li.querySelector(".chip")?.textContent).toBe("Failed");
    expect(li.querySelector(".file-error")?.textContent).toBe("No text found.");
    expect(li.querySelector(".file-hint")?.textContent).toBe("Run OCR first.");
    expect(text(h, "#pv-state-title")).toBe("No text found.");
    expect(text(h, "#pv-state-body")).toBe("Run OCR first.");
  });

  it("lists warnings in the meta line and preview header", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.done({ id: "id1", ok: true, pages: 2, warnings: ["Page 2: skipped"] });
    expect(rows(h)[0].querySelector(".file-meta")?.textContent).toBe("2 pages · 1 warning");
    expect(q(h, "#pv-meta").getAttribute("title")).toBe("Page 2: skipped");
  });

  it("keeps the row element and its focus across progress updates", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    const main = rows(h)[0].querySelector<HTMLButtonElement>(".file-main");
    main?.focus();
    h.call("id1").h.onUploadProgress(10, 100);
    h.call("id1").h.onUploadProgress(20, 100);
    h.progress("id1", 1, 10);
    h.progress("id1", 2, 10);
    expect(rows(h)[0].querySelector(".file-main")).toBe(main);
    expect(document.activeElement).toBe(main);
  });

  it("shows the session-expired notice when the sign-in has expired", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.done({
      id: "id1",
      ok: false,
      error: {
        code: "session_expired",
        message: "Your sign-in session has expired.",
        hint: "Reload the page to sign in again, then add the file again.",
      },
    });
    expect(rows(h)[0].dataset.status).toBe("error");
    expect(q(h, "#notice").hidden).toBe(false);
    expect(q(h, "#notice").dataset.tone).toBe("error");
    expect(text(h, "#notice-text")).toBe(
      "Your sign-in session has expired. Reload the page to sign in again; files in the list will need to be added again.",
    );
  });
});

describe("password flow", () => {
  const needPassword: DonePayload = {
    id: "id1",
    ok: false,
    error: { code: "password_required", message: "m", hint: "h" },
  };

  async function locked() {
    const h = await setup();
    await addViaInput(h, "secret.pdf");
    h.done(needPassword);
    return h;
  }
  const form = (h: Harness) => q<HTMLFormElement>(h, "#files form");
  const submit = (h: Harness) =>
    form(h).dispatchEvent(new Event("submit", { bubbles: true, cancelable: true }));

  it("shows an inline password field and an Unlock button", async () => {
    const h = await locked();
    expect(rows(h)[0].querySelector(".chip")?.textContent).toBe("Password required");
    expect(form(h).querySelector("input")?.type).toBe("password");
    expect(form(h).querySelector("button")?.textContent).toBe("Unlock");
  });

  it("uploads the file again with the typed password", async () => {
    const h = await locked();
    form(h).querySelector("input")!.value = "s3cret";
    apiOf(h).convert.mockClear();
    submit(h);
    expect(apiOf(h).convert).toHaveBeenCalledTimes(1);
    expect(h.call("id1").file.name).toBe("secret.pdf");
    expect(h.call("id1").password).toBe("s3cret");
    expect(rows(h)[0].dataset.status).toBe("uploading");
    expect(h.root.querySelector("#files form")).toBeNull();
  });

  it("never keeps the password in the store", async () => {
    const h = await locked();
    form(h).querySelector("input")!.value = "s3cret";
    submit(h);
    expect(JSON.stringify(h.app.store.get())).not.toContain("s3cret");
  });

  it("does not call the backend for an empty password", async () => {
    const h = await locked();
    apiOf(h).convert.mockClear();
    submit(h);
    expect(apiOf(h).convert).not.toHaveBeenCalled();
    expect(rows(h)[0].dataset.status).toBe("password");
  });

  it("says so when the password was wrong and puts focus back in the field", async () => {
    const h = await locked();
    form(h).querySelector("input")!.value = "nope";
    submit(h);
    h.done({ id: "id1", ok: false, error: { code: "wrong_password", message: "m", hint: "h" } });
    expect(rows(h)[0].querySelector(".file-note")?.textContent).toContain("incorrect");
    expect(document.activeElement).toBe(form(h).querySelector("input"));
  });

  it("keeps the typed text when unrelated files change", async () => {
    const h = await locked();
    await addViaInput(h, "other.pdf");
    const input = form(h).querySelector("input")!;
    input.value = "half-typed";
    h.progress("id2", 1, 5);
    expect(form(h).querySelector("input")).toBe(input);
    expect(input.value).toBe("half-typed");
  });

  it("becomes ready after the right password", async () => {
    const h = await locked();
    form(h).querySelector("input")!.value = "ok";
    submit(h);
    h.done(okDone("id1"));
    expect(rows(h)[0].dataset.status).toBe("ready");
    expect(convertBtn(h).disabled).toBe(false);
  });

  it("sends the password again when the server was busy", async () => {
    vi.useFakeTimers();
    const h = await locked();
    form(h).querySelector("input")!.value = "s3cret";
    submit(h);
    h.call("id1").h.onRetry(5000);
    expect(rows(h)[0].dataset.status).toBe("queued");
    vi.advanceTimersByTime(5000);
    expect(h.call("id1").password).toBe("s3cret");
    expect(apiOf(h).convert).toHaveBeenCalledTimes(3);
  });
});

describe("selection and preview", () => {
  it("previews the first loaded file by default", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf");
    h.done(okDone("id2"));
    h.done(okDone("id1"));
    await flush();
    expect(rows(h)[0].classList.contains("is-selected")).toBe(true);
    expect(q(h, "#pv-rendered").hidden).toBe(false);
    expect(q(h, "#pv-text").hidden).toBe(true);
    expect(q(h, "#pv-text").textContent).toBe("# Markdown of id1");
    expect(text(h, "#pv-title")).toBe("a.pdf");
    expect(q<HTMLButtonElement>(h, "#copy").disabled).toBe(false);
  });

  it("shows name and size as the preview title tooltip", async () => {
    const h = await setup();
    await addViaInput(h, pdf("a.pdf", { size: 2_411_725 }));
    expect(q(h, "#pv-title").getAttribute("title")).toBe("a.pdf · 2.3 MB");
  });

  it("clicking another file selects and previews it", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf");
    h.done(okDone("id1"));
    h.done(okDone("id2"));
    await flush();
    rows(h)[1].querySelector<HTMLButtonElement>(".file-main")!.click();
    expect(rows(h)[1].classList.contains("is-selected")).toBe(true);
    expect(rows(h)[1].querySelector(".file-main")?.getAttribute("aria-current")).toBe("true");
    expect(rows(h)[0].querySelector(".file-main")?.getAttribute("aria-current")).toBeNull();
    expect(q(h, "#pv-text").hidden).toBe(true);
    expect(text(h, "#pv-state-title")).toBe("Loading preview…");
    await flush();
    expect(q(h, "#pv-text").textContent).toBe("# Markdown of id2");
    expect(text(h, "#pv-title")).toBe("b.pdf");
  });

  it("explains why a file that is not ready has no preview", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.progress("id1", 3, 12);
    expect(text(h, "#pv-state-title")).toBe("Extracting… 25%");
    h.done({ id: "id1", ok: false, error: { code: "password_required", message: "m", hint: "h" } });
    expect(text(h, "#pv-state-title")).toBe("Password required");
  });

  it("ignores a late preview for a file that is no longer selected", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf");
    h.done(okDone("id1"), "# STALE");
    h.done(okDone("id2"));
    rows(h)[1].querySelector<HTMLButtonElement>(".file-main")!.click();
    await flush();
    expect(q(h, "#pv-text").textContent).toBe("# Markdown of id2");
  });

  it("shows an error with a retry when the file has no text", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.call("id1").h.onDone({ ok: true, pages: 1, warnings: [] });
    await flush();
    expect(text(h, "#pv-state-title")).toBe("The preview could not be loaded");
    expect(text(h, "#pv-state-body")).toBe(NO_TEXT_YET);
    const retry = q<HTMLButtonElement>(h, "#pv-retry");
    expect(retry.hidden).toBe(false);
    retry.click();
    expect(text(h, "#pv-state-title")).toBe("Loading preview…");
    await flush();
    expect(text(h, "#pv-state-title")).toBe("The preview could not be loaded");
  });

  it("renders large output as one text node, not a node per line", async () => {
    const h = await setup();
    const big = Array.from({ length: 50_000 }, (_, i) => `line ${i}`).join("\n");
    await addViaInput(h, "a.pdf");
    h.done(okDone("id1"), big);
    await flush();
    const pre = q(h, "#pv-text");
    expect(pre.childNodes).toHaveLength(1);
    expect(pre.childElementCount).toBe(0);
    expect(pre.textContent).toBe(big);
  });

  it("truncates only the display beyond the preview limit", () => {
    const small = truncatePreview("abc");
    expect(small).toEqual({ text: "abc", truncated: false });
    const huge = ("x".repeat(99) + "\n").repeat(Math.ceil(PREVIEW_LIMIT / 100) + 10);
    const t = truncatePreview(huge);
    expect(t.truncated).toBe(true);
    expect(t.text.length).toBeLessThanOrEqual(PREVIEW_LIMIT);
    expect(t.text.endsWith("x")).toBe(true);
  });

  it("copies the full Markdown and confirms", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.done(okDone("id1"));
    await flush();
    q(h, "#copy").click();
    await flush();
    expect(h.copy).toHaveBeenCalledWith("# Markdown of id1");
    expect(text(h, "#copy")).toBe("Copied");
  });

  it("reports a failed copy", async () => {
    const h = await setup();
    h.copy.mockRejectedValueOnce(new Error("blocked"));
    await addViaInput(h, "a.pdf");
    h.done(okDone("id1"));
    await flush();
    q(h, "#copy").click();
    await flush();
    expect(text(h, "#copy")).toBe("Copy");
    expect(text(h, "#notice-text")).toContain("Copy failed");
  });

  it("preview is a read-only monospace region that can be focused", async () => {
    const h = await setup();
    const pre = q(h, "#pv-text");
    expect(pre.tagName).toBe("PRE");
    expect(pre.getAttribute("tabindex")).toBe("0");
    expect(pre.hasAttribute("contenteditable")).toBe(false);
  });
});

describe("raw and rendered views", () => {
  const SAMPLE = "# Title\n\nSome **bold** text.\n";

  async function ready(h: Harness, md = SAMPLE) {
    await addViaInput(h, "a.pdf");
    h.done(okDone("id1"), md);
    await flush();
  }

  it("shows the rendered Markdown first", async () => {
    const h = await setup();
    await ready(h);
    const md = q(h, "#pv-rendered");
    expect(md.hidden).toBe(false);
    expect(md.querySelector("h1")?.textContent).toBe("Title");
    expect(md.querySelector("strong")?.textContent).toBe("bold");
    expect(q(h, "#pv-text").hidden).toBe(true);
    expect(text(h, "#pv-mode")).toBe("Show raw");
    expect(q<HTMLButtonElement>(h, "#pv-mode").disabled).toBe(false);
  });

  it("switches to raw text and back with one button", async () => {
    const h = await setup();
    await ready(h);
    q(h, "#pv-mode").click();
    expect(q(h, "#pv-text").hidden).toBe(false);
    expect(q(h, "#pv-text").textContent).toBe(SAMPLE);
    expect(q(h, "#pv-rendered").hidden).toBe(true);
    expect(text(h, "#pv-mode")).toBe("Show Markdown");
    q(h, "#pv-mode").click();
    expect(q(h, "#pv-rendered").hidden).toBe(false);
    expect(q(h, "#pv-text").hidden).toBe(true);
    expect(text(h, "#pv-mode")).toBe("Show raw");
  });

  it("keeps the chosen view when another file is selected", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf");
    h.done(okDone("id1"));
    h.done(okDone("id2"));
    await flush();
    q(h, "#pv-mode").click();
    rows(h)[1].querySelector<HTMLButtonElement>(".file-main")!.click();
    await flush();
    expect(q(h, "#pv-text").hidden).toBe(false);
    expect(q(h, "#pv-text").textContent).toBe("# Markdown of id2");
  });

  it("re-renders the Markdown view for a new document", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf");
    h.done(okDone("id1"));
    h.done(okDone("id2"));
    await flush();
    expect(q(h, "#pv-rendered h1")?.textContent).toBe("Markdown of id1");
    rows(h)[1].querySelector<HTMLButtonElement>(".file-main")!.click();
    await flush();
    expect(q(h, "#pv-rendered h1")?.textContent).toBe("Markdown of id2");
  });

  it("copies the raw Markdown from either view", async () => {
    const h = await setup();
    await ready(h);
    q(h, "#copy").click();
    await flush();
    expect(h.copy).toHaveBeenLastCalledWith(SAMPLE);
    q(h, "#pv-mode").click();
    q(h, "#copy").click();
    await flush();
    expect(h.copy).toHaveBeenLastCalledWith(SAMPLE);
  });

  it("renders document text as text, never as markup", async () => {
    const h = await setup();
    await ready(h, "<img src=x onerror=alert(1)> [x](javascript:alert(1))\n");
    const md = q(h, "#pv-rendered");
    expect(md.querySelector("img")).toBeNull();
    expect(md.querySelector("[href]")).toBeNull();
    expect(md.textContent).toContain("<img src=x onerror=alert(1)>");
  });

  it("empties both views when the file is removed", async () => {
    const h = await setup();
    await ready(h);
    rows(h)[0].querySelector<HTMLButtonElement>(".file-remove")?.click();
    expect(q(h, "#pv-rendered").hidden).toBe(true);
    expect(q(h, "#pv-rendered").childElementCount).toBe(0);
    expect(q<HTMLButtonElement>(h, "#pv-mode").disabled).toBe(true);
  });
});

describe("removing files", () => {
  it("remove aborts the upload, drops the row and moves the selection", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf");
    h.done(okDone("id2"));
    q<HTMLButtonElement>(h, "li[data-id=id1] .file-remove").click();
    await flush();
    expect(h.call("id1").abort).toHaveBeenCalledTimes(1);
    expect(h.call("id2").abort).not.toHaveBeenCalled();
    expect(rows(h)).toHaveLength(1);
    expect(rows(h)[0].classList.contains("is-selected")).toBe(true);
    expect(q(h, "#pv-text").textContent).toBe("# Markdown of id2");
  });

  it("remove buttons name their file for screen readers", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    expect(q(h, ".file-remove").getAttribute("aria-label")).toBe("Remove a.pdf");
  });

  it("Clear all aborts uploads, removes every file and resets the panels", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf", "c.pdf");
    h.done(okDone("id1"));
    await flush();
    q(h, "#clear-all").click();
    expect(h.call("id1").abort).not.toHaveBeenCalled();
    expect(h.call("id2").abort).toHaveBeenCalledTimes(1);
    expect(h.call("id3").abort).toHaveBeenCalledTimes(1);
    expect(apiOf(h).convert).toHaveBeenCalledTimes(3);
    expect(rows(h)).toHaveLength(0);
    expect(q(h, "#pv-text").hidden).toBe(true);
    expect(q(h, "#pv-text").textContent).toBe("");
    expect(convertBtn(h).disabled).toBe(true);
    expect(q(h, "#list-head").hidden).toBe(true);
  });

  it("events for removed files are ignored", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    q<HTMLButtonElement>(h, ".file-remove").click();
    h.done(okDone("id1"));
    h.progress("id1", 1, 2);
    h.call("id1").h.onUploadProgress(1, 2);
    expect(rows(h)).toHaveLength(0);
  });
});

describe("Convert to Markdown", () => {
  it("is disabled until a file is ready and explains why", async () => {
    const h = await setup();
    expect(convertBtn(h).title).toContain("Add a PDF");
    await addViaInput(h, "a.pdf");
    expect(convertBtn(h).disabled).toBe(true);
    expect(convertBtn(h).title).toContain("finish extracting");
    h.done(okDone("id1"));
    expect(convertBtn(h).disabled).toBe(false);
    expect(convertBtn(h).title).toBe("");
  });

  it("downloads one ready file as a .md file", async () => {
    const h = await setup();
    await addViaInput(h, "report.pdf");
    h.done(okDone("id1"), "# Zażółć gęślą jaźń — 日本語\n");
    convertBtn(h).click();
    expect(text(h, "#bar-status")).toBe("Preparing download…");
    await flush();
    expect(h.download).toHaveBeenCalledTimes(1);
    const [blob, name] = h.download.mock.calls[0];
    expect(name).toBe("report.md");
    expect(blob.type).toBe("text/markdown;charset=utf-8");
    expect(new TextDecoder().decode(await readBlob(blob))).toBe("# Zażółć gęślą jaźń — 日本語\n");
    expect(text(h, "#result-summary")).toBe("report.md downloaded");
    expect(qa(h, "#result-saved-list li").map((l) => l.textContent)).toEqual(["report.md"]);
    expect(text(h, "#result-saved-summary")).toBe("Show saved file");
    expect(convertBtn(h).disabled).toBe(false);
  });

  it("downloads only the ready files, several as one ZIP", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf", "c.pdf");
    h.done(okDone("id1"));
    h.done(okDone("id3"));
    convertBtn(h).click();
    await flush();
    expect(h.download).toHaveBeenCalledTimes(1);
    const [blob, name] = h.download.mock.calls[0];
    expect(name).toBe("pdf2md-20261213-101500.zip");
    expect(blob.type).toBe("application/zip");
    const files = unzipSync(await readBlob(blob));
    expect(Object.keys(files).sort()).toEqual(["a.md", "c.md"]);
    expect(strFromU8(files["a.md"])).toBe("# Markdown of id1");
    expect(strFromU8(files["c.md"])).toBe("# Markdown of id3");
    expect(q(h, "#result").hidden).toBe(false);
    expect(q(h, "#result").dataset.tone).toBe("ok");
    expect(text(h, "#result-summary")).toBe("2 files downloaded as pdf2md-20261213-101500.zip");
    expect(qa(h, "#result-saved-list li").map((l) => l.textContent)).toEqual(["a.md", "c.md"]);
    expect(text(h, "#result-saved-summary")).toBe("Show saved files");
    expect(convertBtn(h).disabled).toBe(false);
  });

  it("never repeats a name inside the ZIP", async () => {
    const h = await setup();
    await addViaInput(
      h,
      pdf("report.pdf", { lastModified: 1 }),
      pdf("report.pdf", { lastModified: 2 }),
      pdf("Report.PDF", { lastModified: 3 }),
    );
    h.done(okDone("id1"), "A");
    h.done(okDone("id2"), "B");
    h.done(okDone("id3"), "C");
    convertBtn(h).click();
    await flush();
    const files = unzipSync(await readBlob(h.download.mock.calls[0][0]));
    expect(Object.keys(files).sort()).toEqual(["Report (2).md", "report (1).md", "report.md"]);
    expect(strFromU8(files["report.md"])).toBe("A");
    expect(strFromU8(files["report (1).md"])).toBe("B");
    expect(strFromU8(files["Report (2).md"])).toBe("C");
    expect(qa(h, "#result-saved-list li").map((l) => l.textContent)).toEqual([
      "report.md",
      "report (1).md",
      "Report (2).md",
    ]);
  });

  it("lists failures with their reasons", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf", "b.pdf");
    h.done(okDone("id1"));
    h.call("id2").h.onDone({ ok: true, pages: 1, warnings: [] });
    convertBtn(h).click();
    await flush();
    expect(h.download.mock.calls[0][1]).toBe("a.md");
    expect(text(h, "#result-summary")).toBe("a.md downloaded. 1 failed.");
    expect(q(h, "#result").dataset.tone).toBe("error");
    const failed = qa(h, "#result-failed li");
    expect(failed).toHaveLength(1);
    expect(failed[0].textContent).toContain("b.pdf");
    expect(failed[0].textContent).toContain(
      "b.pdf has no extracted text to download. Wait for it to finish, or add it again.",
    );
  });

  it("says so when nothing could be downloaded", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.call("id1").h.onDone({ ok: true, pages: 1, warnings: [] });
    convertBtn(h).click();
    await flush();
    expect(h.download).not.toHaveBeenCalled();
    expect(text(h, "#result-summary")).toBe("Nothing was downloaded: 1 file could not be prepared.");
    expect(q(h, "#result-saved").hidden).toBe(true);
  });

  it("reports a failed download as a notice and re-enables the button", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.done(okDone("id1"));
    h.download.mockImplementationOnce(() => {
      throw new Error("disk exploded");
    });
    convertBtn(h).click();
    await flush();
    expect(text(h, "#notice-text")).toBe("Could not prepare the download: disk exploded. Try again.");
    expect(q(h, "#result").hidden).toBe(true);
    expect(convertBtn(h).disabled).toBe(false);
  });

  it("does not run twice on a double click", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.done(okDone("id1"));
    convertBtn(h).click();
    convertBtn(h).click();
    await flush();
    expect(h.download).toHaveBeenCalledTimes(1);
  });

  it("the summary can be dismissed", async () => {
    const h = await setup();
    await addViaInput(h, "a.pdf");
    h.done(okDone("id1"));
    convertBtn(h).click();
    await flush();
    q(h, "#result-dismiss").click();
    expect(q(h, "#result").hidden).toBe(true);
  });
});

describe("accessibility", () => {
  it("has live regions for status that do not announce per-page progress", async () => {
    const h = await setup();
    expect(q(h, "#live").getAttribute("aria-live")).toBe("polite");
    await addViaInput(h, "a.pdf");
    expect(text(h, "#live")).toBe("0 of 1 file ready");
    h.call("id1").h.onUploadProgress(5, 10);
    expect(text(h, "#live")).toBe("0 of 1 file ready");
    h.progress("id1", 1, 9);
    expect(text(h, "#live")).toBe("0 of 1 file ready");
    h.done(okDone("id1"));
    expect(text(h, "#live")).toBe("1 of 1 file ready");
    expect(q(h, "#notice").getAttribute("role")).toBe("alert");
  });

  it("names the controls", async () => {
    const h = await setup();
    expect(q(h, "#dropzone").getAttribute("aria-label")).toContain("Add PDF files");
    expect(q(h, "#progress-bar").getAttribute("role")).toBe("progressbar");
  });
});
