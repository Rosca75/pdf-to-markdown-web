/**
 * The ONLY module that does network I/O. Everything else talks to the
 * backend through the `Api` interface, so tests can pass a mock.
 */
import { NdjsonReader } from "./ndjson";
import type { DonePayload } from "./state";

export type { DonePayload };

/** `GET /api/me`: who is signed in and what the server allows. */
export interface Me {
  version: string;
  commit: string;
  authMode: "easyauth" | "none";
  user: { name: string; upn: string } | null;
  limits: { maxUploadBytes: number; maxParallelUploads: number; convertTimeoutSecs: number };
  signOutUrl: string | null;
}

/** Terminal result of one conversion; the caller knows which file it was for. */
export type ConvertResult = Omit<DonePayload, "id">;

export interface ConvertHandlers {
  onUploadProgress(sent: number, total: number): void;
  /** The server has the whole file. */
  onAccepted(): void;
  /** Same semantics as the desktop app's `extract://progress`. */
  onProgress(done: number, total: number): void;
  /** Exactly once, unless aborted or retried. */
  onDone(d: ConvertResult, markdown?: string): void;
  /** 429 or 503 `server_busy`: the caller reschedules the file. */
  onRetry(afterMs: number): void;
}

export interface ConvertHandle {
  abort(): void;
}

export interface Api {
  me(): Promise<Me>;
  convert(file: File, password: string | undefined, h: ConvertHandlers): ConvertHandle;
}

export interface ErrorInfo {
  code: string;
  message: string;
  hint: string;
}

/** Client-side error wording (binding; see the migration plan, section 6.7). */
export const CLIENT_ERRORS = {
  upload_failed: {
    code: "upload_failed",
    message: "The upload was interrupted.",
    hint: "Check your connection, then remove the file and add it again.",
  },
  connection_lost: {
    code: "connection_lost",
    message: "The connection to the server was lost during conversion.",
    hint: "Remove the file and add it again.",
  },
  session_expired: {
    code: "session_expired",
    message: "Your sign-in session has expired.",
    hint: "Reload the page to sign in again, then add the file again.",
  },
  server_busy: {
    code: "server_busy",
    message: "The server is busy converting other files.",
    hint: "Wait a minute, then remove the file and add it again.",
  },
} as const satisfies Record<string, ErrorInfo>;

/** Global notice shown once a sign-in session is found to have expired. */
export const SESSION_EXPIRED_NOTICE =
  "Your sign-in session has expired. Reload the page to sign in again; files in the list will need to be added again.";

/** Flatten anything thrown or rejected into a message. */
export function errorText(e: unknown): string {
  if (typeof e === "string") return e;
  if (e instanceof Error) return e.message;
  try {
    return JSON.stringify(e);
  } catch {
    return String(e);
  }
}

const XHR_HEADER = { "X-Requested-With": "XMLHttpRequest" };
const DEFAULT_RETRY_MS = 5000;

function parseError(body: string): ErrorInfo | null {
  try {
    const e = (JSON.parse(body) as { error?: Partial<ErrorInfo> }).error;
    if (e && typeof e.code === "string") {
      return { code: e.code, message: e.message ?? "", hint: e.hint ?? "" };
    }
  } catch {
    /* not our JSON (for example a front-end error page) */
  }
  return null;
}

function retryAfterMs(xhr: XMLHttpRequest): number {
  const secs = Number.parseInt(xhr.getResponseHeader("Retry-After") ?? "", 10);
  return Number.isFinite(secs) && secs > 0 ? secs * 1000 : DEFAULT_RETRY_MS;
}

/** After a network error: was it an expired sign-in or a broken connection? */
async function probeSession(): Promise<ErrorInfo> {
  try {
    const res = await fetch("/api/me", { redirect: "manual", headers: XHR_HEADER, cache: "no-store" });
    if (res.status === 401 || res.type === "opaqueredirect") return CLIENT_ERRORS.session_expired;
  } catch {
    /* the network itself is down */
  }
  return CLIENT_ERRORS.upload_failed;
}

interface StreamEvent {
  type?: string;
  done?: number;
  total?: number;
  ok?: boolean;
  pages?: number;
  warnings?: string[];
  markdown?: string;
  error?: ErrorInfo;
}

export const httpApi: Api = {
  async me() {
    const res = await fetch("/api/me", { headers: XHR_HEADER, cache: "no-store" });
    if (res.status !== 200) {
      const info = parseError(await res.text().catch(() => ""));
      throw new Error(info?.message || `The server answered ${res.status}.`);
    }
    return (await res.json()) as Me;
  },

  convert(file, password, h) {
    const xhr = new XMLHttpRequest();
    const reader = new NdjsonReader();
    let consumed = 0;
    /** Set once a terminal callback (onDone or onRetry) ran, or on abort. */
    let closed = false;

    const finish = (d: ConvertResult, markdown?: string) => {
      if (closed) return;
      closed = true;
      if (markdown === undefined) h.onDone(d);
      else h.onDone(d, markdown);
    };
    const fail = (error: ErrorInfo) => finish({ ok: false, error: { ...error } });

    const dispatch = (raw: unknown) => {
      if (closed || typeof raw !== "object" || raw === null) return;
      const ev = raw as StreamEvent;
      switch (ev.type) {
        case "accepted":
          h.onAccepted();
          break;
        case "progress":
          h.onProgress(ev.done ?? 0, ev.total ?? 0);
          break;
        case "done":
          if (ev.ok) finish({ ok: true, pages: ev.pages, warnings: ev.warnings ?? [] }, ev.markdown ?? "");
          else finish({ ok: false, error: ev.error });
          break;
        default:
          // `ping` keeps the connection alive; unknown or invalid lines are ignored.
          break;
      }
    };

    const feed = (atEnd: boolean) => {
      if (closed || xhr.status !== 200) return;
      const text = xhr.responseText;
      const chunk = text.slice(consumed);
      consumed = text.length;
      for (const ev of reader.push(chunk)) dispatch(ev);
      if (atEnd) for (const ev of reader.end()) dispatch(ev);
    };

    xhr.open("POST", "/api/convert");
    xhr.setRequestHeader("X-Requested-With", "XMLHttpRequest");

    xhr.upload.onprogress = (e) => {
      if (!closed) h.onUploadProgress(e.loaded, e.lengthComputable ? e.total : file.size);
    };
    xhr.onprogress = () => feed(false);
    xhr.onload = () => {
      if (closed) return;
      const status = xhr.status;
      if (status === 200) {
        feed(true);
        if (!closed) fail(CLIENT_ERRORS.connection_lost);
        return;
      }
      const info = parseError(xhr.responseText);
      if (status === 401) {
        fail(CLIENT_ERRORS.session_expired);
      } else if (status === 429 || (status === 503 && (info === null || info.code === "server_busy"))) {
        closed = true;
        h.onRetry(retryAfterMs(xhr));
      } else if (status === 0) {
        void probeSession().then(fail);
      } else {
        fail(info ?? CLIENT_ERRORS.upload_failed);
      }
    };
    xhr.onerror = () => {
      if (closed) return;
      void probeSession().then(fail);
    };

    const form = new FormData();
    form.append("file", file, file.name);
    if (password !== undefined) form.append("password", password);
    xhr.send(form);

    return {
      abort() {
        if (closed) return;
        closed = true;
        xhr.abort();
      },
    };
  },
};
