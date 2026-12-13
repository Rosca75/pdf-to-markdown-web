import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { CLIENT_ERRORS, httpApi, type ConvertHandlers } from "./api";

/* A scripted stand-in for XMLHttpRequest. */
class FakeXHR {
  static last: FakeXHR | null = null;
  method = "";
  url = "";
  headers: Record<string, string> = {};
  body: FormData | null = null;
  status = 0;
  readyState = 0;
  responseText = "";
  responseHeaders: Record<string, string> = {};
  aborted = false;
  upload: { onprogress: ((e: ProgressEvent) => void) | null } = { onprogress: null };
  onprogress: (() => void) | null = null;
  onload: (() => void) | null = null;
  onerror: (() => void) | null = null;

  constructor() {
    FakeXHR.last = this;
  }
  open(method: string, url: string) {
    this.method = method;
    this.url = url;
    this.readyState = 1;
  }
  setRequestHeader(name: string, value: string) {
    this.headers[name] = value;
  }
  send(body: FormData) {
    this.body = body;
  }
  abort() {
    this.aborted = true;
  }
  getResponseHeader(name: string): string | null {
    return this.responseHeaders[name.toLowerCase()] ?? null;
  }

  /* test drivers */
  uploaded(loaded: number, total: number) {
    this.upload.onprogress?.({ loaded, total, lengthComputable: true } as ProgressEvent);
  }
  respond(status: number, headers: Record<string, string> = {}) {
    this.status = status;
    this.responseHeaders = headers;
    this.readyState = 2;
  }
  chunk(text: string) {
    this.readyState = 3;
    this.responseText += text;
    this.onprogress?.();
  }
  finish(text = "") {
    this.responseText += text;
    this.readyState = 4;
    this.onload?.();
  }
  fail() {
    this.readyState = 4;
    this.status = 0;
    this.onerror?.();
  }
}

function handlers() {
  return {
    onUploadProgress: vi.fn<ConvertHandlers["onUploadProgress"]>(),
    onAccepted: vi.fn<ConvertHandlers["onAccepted"]>(),
    onProgress: vi.fn<ConvertHandlers["onProgress"]>(),
    onDone: vi.fn<ConvertHandlers["onDone"]>(),
    onRetry: vi.fn<ConvertHandlers["onRetry"]>(),
  };
}

const file = () => new File(["%PDF-1.7"], "report.pdf", { type: "application/pdf" });
const line = (e: unknown) => `${JSON.stringify(e)}\n`;
const flush = () => new Promise<void>((r) => setTimeout(r, 0));
const xhr = () => {
  if (!FakeXHR.last) throw new Error("no request");
  return FakeXHR.last;
};

let fetchMock: ReturnType<typeof vi.fn>;

beforeEach(() => {
  FakeXHR.last = null;
  vi.stubGlobal("XMLHttpRequest", FakeXHR);
  fetchMock = vi.fn();
  vi.stubGlobal("fetch", fetchMock);
});

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("httpApi.convert", () => {
  it("posts the file and password as multipart with the XHR marker header", () => {
    httpApi.convert(file(), "s3cret", handlers());
    const x = xhr();
    expect(x.method).toBe("POST");
    expect(x.url).toBe("/api/convert");
    expect(x.headers["X-Requested-With"]).toBe("XMLHttpRequest");
    expect((x.body?.get("file") as File).name).toBe("report.pdf");
    expect(x.body?.get("password")).toBe("s3cret");
  });

  it("omits the password field when there is none", () => {
    httpApi.convert(file(), undefined, handlers());
    expect(xhr().body?.has("password")).toBe(false);
  });

  it("dispatches upload progress and every stream event in order", () => {
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    const x = xhr();
    x.uploaded(4, 8);
    expect(h.onUploadProgress).toHaveBeenCalledWith(4, 8);
    x.respond(200);
    const md = "# Zażółć — 日本語 😀\n";
    const body =
      line({ type: "accepted", bytes: 8 }) +
      line({ type: "ping" }) +
      line({ type: "progress", done: 0, total: 0 }) +
      line({ type: "progress", done: 1, total: 2 }) +
      line({ type: "done", ok: true, pages: 2, warnings: ["Page 2: x"], markdown: md });
    // Deliver in awkward slices, including one inside the emoji.
    const cut = body.indexOf("😀") + 1;
    x.chunk(body.slice(0, 10));
    x.chunk(body.slice(10, cut));
    x.chunk(body.slice(cut));
    x.finish();
    expect(h.onAccepted).toHaveBeenCalledTimes(1);
    expect(h.onProgress.mock.calls).toEqual([
      [0, 0],
      [1, 2],
    ]);
    expect(h.onDone).toHaveBeenCalledTimes(1);
    expect(h.onDone).toHaveBeenCalledWith({ ok: true, pages: 2, warnings: ["Page 2: x"] }, md);
    expect(h.onRetry).not.toHaveBeenCalled();
  });

  it("reads a final line that arrives only with the load event", () => {
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().respond(200);
    xhr().finish(line({ type: "accepted", bytes: 1 }) + JSON.stringify({ type: "done", ok: true, pages: 1, markdown: "x" }));
    expect(h.onDone).toHaveBeenCalledWith({ ok: true, pages: 1, warnings: [] }, "x");
  });

  it("passes an engine error through", () => {
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().respond(200);
    const error = { code: "password_required", message: "m", hint: "h" };
    xhr().finish(line({ type: "done", ok: false, error }));
    expect(h.onDone).toHaveBeenCalledWith({ ok: false, error });
  });

  it("reports connection_lost when the stream ends without a result", () => {
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().respond(200);
    xhr().finish(line({ type: "accepted", bytes: 1 }) + line({ type: "progress", done: 1, total: 3 }));
    expect(h.onDone).toHaveBeenCalledWith({ ok: false, error: CLIENT_ERRORS.connection_lost });
  });

  it("reports session_expired on 401", () => {
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().respond(401);
    xhr().finish("");
    expect(h.onDone).toHaveBeenCalledWith({ ok: false, error: CLIENT_ERRORS.session_expired });
  });

  it.each([
    [413, "too_large"],
    [400, "bad_request"],
    [415, "unsupported_media_type"],
    [503, "auth_not_configured"],
  ])("passes the server's error through for %i %s", (status, code) => {
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().respond(status);
    const error = { code, message: `message ${code}`, hint: `hint ${code}` };
    xhr().finish(JSON.stringify({ error }));
    expect(h.onDone).toHaveBeenCalledWith({ ok: false, error });
    expect(h.onRetry).not.toHaveBeenCalled();
  });

  it("asks for a retry on 429 using Retry-After", () => {
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().respond(429, { "retry-after": "7" });
    xhr().finish(JSON.stringify({ error: { code: "too_many_requests", message: "m", hint: "h" } }));
    expect(h.onRetry).toHaveBeenCalledWith(7000);
    expect(h.onDone).not.toHaveBeenCalled();
  });

  it("asks for a retry on 503 server_busy, defaulting to 5 s", () => {
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().respond(503);
    xhr().finish(JSON.stringify({ error: { code: "server_busy", message: "m", hint: "h" } }));
    expect(h.onRetry).toHaveBeenCalledWith(5000);
    expect(h.onDone).not.toHaveBeenCalled();
  });

  it("falls back to upload_failed for an unexpected answer", () => {
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().respond(502);
    xhr().finish("<html>Bad gateway</html>");
    expect(h.onDone).toHaveBeenCalledWith({ ok: false, error: CLIENT_ERRORS.upload_failed });
  });

  it("probes the session after a network error: 401 means session_expired", async () => {
    fetchMock.mockResolvedValue({ status: 401, type: "basic" });
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().fail();
    await flush();
    expect(fetchMock).toHaveBeenCalledWith(
      "/api/me",
      expect.objectContaining({ redirect: "manual", headers: { "X-Requested-With": "XMLHttpRequest" } }),
    );
    expect(h.onDone).toHaveBeenCalledWith({ ok: false, error: CLIENT_ERRORS.session_expired });
  });

  it("probes the session after a network error: a login redirect means session_expired", async () => {
    fetchMock.mockResolvedValue({ status: 0, type: "opaqueredirect" });
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().fail();
    await flush();
    expect(h.onDone).toHaveBeenCalledWith({ ok: false, error: CLIENT_ERRORS.session_expired });
  });

  it.each([
    ["the session is fine", () => fetchMock.mockResolvedValue({ status: 200, type: "basic" })],
    ["the probe fails too", () => fetchMock.mockRejectedValue(new TypeError("offline"))],
  ])("reports upload_failed after a network error when %s", async (_label, arrange) => {
    arrange();
    const h = handlers();
    httpApi.convert(file(), undefined, h);
    xhr().fail();
    await flush();
    expect(h.onDone).toHaveBeenCalledTimes(1);
    expect(h.onDone).toHaveBeenCalledWith({ ok: false, error: CLIENT_ERRORS.upload_failed });
  });

  it("abort cancels the request and silences every callback", async () => {
    const h = handlers();
    const handle = httpApi.convert(file(), undefined, h);
    const x = xhr();
    x.respond(200);
    x.chunk(line({ type: "accepted", bytes: 1 }));
    handle.abort();
    expect(x.aborted).toBe(true);
    x.uploaded(1, 1);
    x.chunk(line({ type: "progress", done: 1, total: 1 }));
    x.finish(line({ type: "done", ok: true, markdown: "x" }));
    x.onerror?.();
    await flush();
    expect(h.onAccepted).toHaveBeenCalledTimes(1);
    expect(h.onProgress).not.toHaveBeenCalled();
    expect(h.onDone).not.toHaveBeenCalled();
    expect(h.onUploadProgress).not.toHaveBeenCalled();
  });
});

describe("httpApi.me", () => {
  it("returns the server's answer", async () => {
    const me = { version: "1.0.0", user: null };
    fetchMock.mockResolvedValue({ status: 200, json: async () => me });
    await expect(httpApi.me()).resolves.toEqual(me);
    expect(fetchMock).toHaveBeenCalledWith(
      "/api/me",
      expect.objectContaining({ cache: "no-store", headers: { "X-Requested-With": "XMLHttpRequest" } }),
    );
  });

  it("throws the server's message on failure", async () => {
    fetchMock.mockResolvedValue({
      status: 503,
      text: async () =>
        JSON.stringify({ error: { code: "auth_not_configured", message: "Sign-in is not configured on this server yet.", hint: "h" } }),
    });
    await expect(httpApi.me()).rejects.toThrow("Sign-in is not configured on this server yet.");
  });

  it("throws a generic message when the body is not JSON", async () => {
    fetchMock.mockResolvedValue({ status: 502, text: async () => "Bad gateway" });
    await expect(httpApi.me()).rejects.toThrow("The server answered 502.");
  });
});
