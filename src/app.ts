/**
 * Wiring: connects the pure store, the views and the backend API.
 * `mount` takes the API as a parameter so tests can pass a mock.
 */
import {
  CLIENT_ERRORS,
  errorText,
  SESSION_EXPIRED_NOTICE,
  type Api,
  type ConvertHandle,
  type ConvertResult,
  type Me,
} from "./api";
import { archiveName, buildZip, planNames, triggerDownload } from "./download";
import {
  addFiles,
  canConvert,
  clearAll,
  createStore,
  dismissNotice,
  dismissResult,
  fileKey,
  findFile,
  finished,
  previewFailed,
  previewLoaded,
  previewRetry,
  progressed,
  readyFiles,
  removeFile,
  requeued,
  retryWithPassword,
  savingFinished,
  savingStarted,
  selectFile,
  setCopied,
  setDragging,
  setNotice,
  togglePreviewMode,
  uploadAccepted,
  uploadProgress,
  uploadStarted,
  type FileItem,
  type SaveSummary,
  type Store,
} from "./state";
import { copyText } from "./platform";
import { createView, type View } from "./view";
import { renderUser } from "./view/user";

export interface MountOptions {
  api: Api;
  me: Me;
  newId?: () => string;
  copy?: (text: string) => Promise<void>;
  /** Clock for the ZIP name and entry times. */
  now?: () => Date;
  /** Hands a finished file to the browser; tests pass a spy. */
  download?: (blob: Blob, name: string) => void;
}

export interface App {
  store: Store;
  view: View;
  dispose(): void;
}

const COPIED_MS = 1600;
/** Busy answers in a row after which a file is given up on. */
export const MAX_RETRIES = 12;
export const NO_TEXT_YET = "This file has no extracted text yet.";

export async function mount(root: HTMLElement, opts: MountOptions): Promise<App> {
  const { api, me } = opts;
  const copy = opts.copy ?? copyText;
  const now = opts.now ?? (() => new Date());
  const download = opts.download ?? ((blob: Blob, name: string) => triggerDownload(blob, name));
  const maxParallel = Math.max(1, me.limits.maxParallelUploads);
  let counter = 0;
  const newId =
    opts.newId ?? (() => `f${++counter}-${Math.random().toString(36).slice(2, 8)}`);

  const store = createStore();
  const view = createView(root);
  const { refs } = view;
  const disposers: (() => void)[] = [];
  let copiedTimer: ReturnType<typeof setTimeout> | undefined;
  let lastPreviewSeq = 0;
  let disposed = false;

  /* Client-side data kept outside the pure store. */
  const blobs = new Map<string, File>();
  const markdown = new Map<string, string>();
  const inflight = new Map<string, ConvertHandle>();
  const retryAt = new Map<string, number>();
  const retries = new Map<string, number>();
  const timers = new Set<ReturnType<typeof setTimeout>>();

  renderUser(refs, me);

  const unsubscribe = store.subscribe((s) => {
    view.render(s);
    requestPreview();
  });
  disposers.push(unsubscribe);

  /* ----- preview loading ----- */

  function requestPreview(): void {
    const p = store.get().preview;
    if (p.kind !== "loading" || p.seq <= lastPreviewSeq) return;
    lastPreviewSeq = p.seq;
    const text = markdown.get(p.id);
    void Promise.resolve().then(() =>
      store.update((s) =>
        text === undefined ? previewFailed(s, p.id, p.seq, NO_TEXT_YET) : previewLoaded(s, p.id, p.seq, text),
      ),
    );
  }

  /* ----- conversions ----- */

  function later(fn: () => void, ms: number): void {
    const t = setTimeout(() => {
      timers.delete(t);
      if (!disposed) fn();
    }, ms);
    timers.add(t);
  }

  function forget(id: string): void {
    inflight.get(id)?.abort();
    inflight.delete(id);
    blobs.delete(id);
    markdown.delete(id);
    retryAt.delete(id);
    retries.delete(id);
  }

  function complete(id: string, d: ConvertResult, md?: string): void {
    inflight.delete(id);
    retryAt.delete(id);
    retries.delete(id);
    if (d.ok && md !== undefined) markdown.set(id, md);
    store.update((s) => finished(s, { ...d, id }));
    if (!d.ok && d.error?.code === "session_expired") {
      store.update((s) => setNotice(s, "error", SESSION_EXPIRED_NOTICE));
    }
  }

  /** Upload one queued file. The password is passed once and never stored. */
  function start(file: FileItem, password?: string): void {
    const id = file.id;
    const blob = blobs.get(id);
    if (!blob) {
      complete(id, { ok: false, error: { ...CLIENT_ERRORS.upload_failed } });
      return;
    }
    store.update((s) => uploadStarted(s, id));
    let handle: ConvertHandle | undefined;
    const live = () => handle !== undefined && inflight.get(id) === handle;
    handle = api.convert(blob, password, {
      onUploadProgress(sent, total) {
        if (live()) store.update((s) => uploadProgress(s, id, sent, total));
      },
      onAccepted() {
        if (!live()) return;
        retries.delete(id);
        store.update((s) => uploadAccepted(s, id));
      },
      onProgress(done, total) {
        if (live()) store.update((s) => progressed(s, id, done, total));
      },
      onDone(d, md) {
        if (!live()) return;
        complete(id, d, md);
        pump();
      },
      onRetry(ms) {
        if (!live()) return;
        inflight.delete(id);
        const n = (retries.get(id) ?? 0) + 1;
        if (n > MAX_RETRIES) {
          complete(id, { ok: false, error: { ...CLIENT_ERRORS.server_busy } });
          pump();
          return;
        }
        retries.set(id, n);
        store.update((s) => requeued(s, id));
        if (password === undefined) {
          retryAt.set(id, Date.now() + ms);
          later(pump, ms);
        } else {
          // Keep the scheduler away from it: only this timer knows the password.
          retryAt.set(id, Number.POSITIVE_INFINITY);
          later(() => {
            const f = findFile(store.get(), id);
            if (f && f.status.kind === "queued" && !inflight.has(id) && retryAt.has(id)) {
              retryAt.delete(id);
              start(f, password);
            }
            pump();
          }, ms);
        }
        pump();
      },
    });
    inflight.set(id, handle);
  }

  /** Start queued files in list order, at most `maxParallel` at once. */
  function pump(): void {
    if (disposed) return;
    for (const f of store.get().files) {
      if (inflight.size >= maxParallel) break;
      if (f.status.kind !== "queued" || inflight.has(f.id)) continue;
      const at = retryAt.get(f.id);
      if (at !== undefined && at > Date.now()) continue;
      retryAt.delete(f.id);
      start(f);
    }
  }

  /* ----- adding files ----- */

  function add(files: File[]): void {
    const byKey = new Map(files.map((f) => [fileKey(f), f]));
    let added: FileItem[] = [];
    store.update((s) => {
      const r = addFiles(s, files, newId, me.limits.maxUploadBytes);
      added = r.added;
      return r.state;
    });
    for (const f of added) {
      const blob = byKey.get(f.key);
      if (blob && f.status.kind === "queued") blobs.set(f.id, blob);
    }
    pump();
  }

  function browse(): void {
    refs.fileInput.click();
  }

  refs.dropzone.addEventListener("click", browse);
  refs.dropzone.addEventListener("keydown", (e) => {
    if (e.key === "Enter" || e.key === " " || e.key === "Spacebar") {
      e.preventDefault();
      browse();
    }
  });
  refs.fileInput.addEventListener("change", () => {
    const files = [...(refs.fileInput.files ?? [])];
    refs.fileInput.value = "";
    if (files.length > 0) add(files);
  });

  /* ----- file list (delegated) ----- */

  function rowId(target: EventTarget | null): string | null {
    const li = (target as HTMLElement | null)?.closest?.("li[data-id]");
    return li ? li.getAttribute("data-id") : null;
  }

  refs.files.addEventListener("click", (e) => {
    const target = e.target as HTMLElement;
    const actionEl = target.closest("[data-action]");
    const id = rowId(target);
    if (!actionEl || !id) return;
    const action = actionEl.getAttribute("data-action");
    if (action === "select") {
      store.update((s) => selectFile(s, id));
    } else if (action === "remove") {
      forget(id);
      store.update((s) => removeFile(s, id));
      pump();
    }
  });

  refs.files.addEventListener("submit", (e) => {
    e.preventDefault();
    const form = e.target as HTMLFormElement;
    const id = rowId(form);
    if (!id) return;
    const input = form.querySelector<HTMLInputElement>("input");
    const password = input?.value ?? "";
    if (!input || password === "") {
      input?.focus();
      return;
    }
    if (findFile(store.get(), id)?.status.kind !== "password") return;
    store.update((s) => retryWithPassword(s, id));
    const file = findFile(store.get(), id);
    if (file && !inflight.has(id)) {
      retryAt.delete(id);
      start(file, password);
    }
  });

  refs.clearAll.addEventListener("click", () => {
    for (const f of store.get().files) forget(f.id);
    store.update(clearAll);
    pump();
  });

  /* ----- notices, result, preview actions ----- */

  refs.noticeDismiss.addEventListener("click", () => store.update(dismissNotice));
  refs.resultDismiss.addEventListener("click", () => store.update(dismissResult));
  refs.pvRetry.addEventListener("click", () => store.update(previewRetry));
  refs.pvMode.addEventListener("click", () => store.update(togglePreviewMode));

  refs.copy.addEventListener("click", () => {
    const p = store.get().preview;
    if (p.kind !== "ready") return;
    copy(p.text).then(
      () => {
        store.update((s) => setCopied(s, true));
        clearTimeout(copiedTimer);
        copiedTimer = setTimeout(() => store.update((s) => setCopied(s, false)), COPIED_MS);
      },
      () =>
        store.update((s) =>
          setNotice(s, "error", "Copy failed. Click into the preview, press Ctrl+A then Ctrl+C (Cmd+A, Cmd+C on a Mac)."),
        ),
    );
  });

  /* ----- convert (download) ----- */

  refs.convert.addEventListener("click", async () => {
    if (!canConvert(store.get())) return;
    const snapshot = readyFiles(store.get()).map((f) => ({ id: f.id, name: f.name }));
    store.update(savingStarted);
    // Let the busy state paint before a potentially large ZIP is built.
    await new Promise<void>((r) => setTimeout(r, 0));
    try {
      const summary: SaveSummary = { archive: null, saved: [], failed: [] };
      const withText = snapshot.filter((item) => {
        if (markdown.has(item.id)) return true;
        summary.failed.push({
          id: item.id,
          name: item.name,
          error: `${item.name} has no extracted text to download. Wait for it to finish, or add it again.`,
        });
        return false;
      });
      const names = new Map(planNames(withText).map((p) => [p.id, p.output]));
      const entries = withText.map((item) => ({
        ...item,
        output: names.get(item.id) ?? "document.md",
        markdown: markdown.get(item.id) ?? "",
      }));
      if (entries.length === 1) {
        const [only] = entries;
        download(new Blob([only.markdown], { type: "text/markdown;charset=utf-8" }), only.output);
      } else if (entries.length > 1) {
        const at = now();
        const zip = buildZip(entries, at);
        summary.archive = archiveName(at);
        download(new Blob([zip as Uint8Array<ArrayBuffer>], { type: "application/zip" }), summary.archive);
      }
      summary.saved = entries.map((e) => ({ id: e.id, name: e.name, output: e.output }));
      store.update((s) => savingFinished(s, summary));
    } catch (e) {
      store.update((s) =>
        setNotice(savingFinished(s, null), "error", `Could not prepare the download: ${errorText(e)}. Try again.`),
      );
    }
  });

  /* ----- window-level drag and drop ----- */

  let dragDepth = 0;
  const hasFiles = (e: DragEvent) => {
    const types = e.dataTransfer?.types;
    return !!types && Array.from(types).includes("Files");
  };
  const onDragEnter = (e: DragEvent) => {
    if (!hasFiles(e)) return;
    dragDepth++;
    store.update((s) => setDragging(s, true));
  };
  const onDragLeave = () => {
    if (dragDepth === 0) return;
    dragDepth--;
    if (dragDepth === 0) store.update((s) => setDragging(s, false));
  };
  const onDragOver = (e: DragEvent) => {
    e.preventDefault();
    if (e.dataTransfer) e.dataTransfer.dropEffect = "copy";
  };
  const onDrop = (e: DragEvent) => {
    e.preventDefault();
    dragDepth = 0;
    store.update((s) => setDragging(s, false));
    const files = [...(e.dataTransfer?.files ?? [])];
    if (files.length > 0) add(files);
  };
  window.addEventListener("dragenter", onDragEnter);
  window.addEventListener("dragleave", onDragLeave);
  window.addEventListener("dragover", onDragOver);
  window.addEventListener("drop", onDrop);
  disposers.push(() => {
    window.removeEventListener("dragenter", onDragEnter);
    window.removeEventListener("dragleave", onDragLeave);
    window.removeEventListener("dragover", onDragOver);
    window.removeEventListener("drop", onDrop);
  });

  view.render(store.get());

  return {
    store,
    view,
    dispose() {
      disposed = true;
      clearTimeout(copiedTimer);
      for (const t of timers) clearTimeout(t);
      timers.clear();
      for (const h of inflight.values()) h.abort();
      inflight.clear();
      for (const d of disposers) d();
    },
  };
}
