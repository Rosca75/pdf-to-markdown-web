# Architecture

PDF2MD Web is one Rust binary, `pdf2md-web`, that serves the browser UI and a small HTTP API. A user uploads a PDF, the server converts it in memory with the vendored `pdf2md-engine`, streams progress back as NDJSON, and returns the Markdown in the same response. The server keeps nothing after the response ends.

Related documents: [API](api.md), [Security](security.md), [runbooks](runbooks/01-first-deployment.md).

## 1. Runtime topology

```
Browser (Edge/Chrome/Firefox/Safari)
   │  HTTPS (TLS terminated by App Service front end)
   ▼
App Service front end ── Easy Auth module ── or, in interim mode, IP access restrictions
   │  injects X-MS-CLIENT-PRINCIPAL, -ID, -NAME, -IDP; strips client-supplied copies
   ▼
Linux Python-stack container (B3 plan), startup command: bash /home/site/wwwroot/startup.sh
   └─ /tmp/pdf2md-web.XXXXXX   (static musl binary, copied out of /home and made executable)
        ├─ GET  /                 → static/index.html  (no-cache)
        ├─ GET  /assets/*         → static/assets/*    (immutable, 1 year)
        ├─ GET  /favicon.png      → static/favicon.png
        ├─ GET  /healthz          → {"status":"ok","version":…,"commit":…}   (excluded from Easy Auth)
        ├─ GET  /api/me           → user, auth mode, limits, version
        └─ POST /api/convert      → multipart upload in, NDJSON stream out
                └─ pdf2md-engine::convert_bytes on a blocking thread (≤ 2 at once by default)
```

Notes:

- The Web App is a code-based Linux Web App with the Python 3.12 runtime stack. Python is only the base image; nothing Python runs. There is no container registry.
- `deploy/app/startup.sh` copies the binary from `/home/site/wwwroot` (a network share without the exec bit) to a temporary file under `/tmp`, makes it executable, sets `PDF2MD_STATIC_DIR` to `<wwwroot>/static` unless already set, and `exec`s it.
- The app zip holds `pdf2md-web`, `startup.sh`, `static/` (the built UI) and `VERSION` (version on line 1, commit on line 2). It is built by `scripts/package.sh` and published by the `release.yml` workflow. Deployment is manual from Azure Cloud Shell (see [01-first-deployment](runbooks/01-first-deployment.md)); GitHub Actions never deploys.

## 2. Request lifecycle of one conversion

This is what the code does, in order (`crates/pdf2md-web/src/lib.rs`, `auth.rs`, `convert.rs`, `limits.rs`).

1. The browser schedules the file (at most `maxParallelUploads` uploads per tab, 2 by default) and opens an `XMLHttpRequest` `POST /api/convert` with the header `X-Requested-With: XMLHttpRequest`. The body is `multipart/form-data` with a `file` field and an optional `password` field.
2. Middleware, outermost first: request id (`x-request-id`, generated as a UUID if absent, echoed in the response), request trace, security headers, then the auth check (section 3).
3. Handler checks:
   1. `Content-Type` is not `multipart/form-data`: 415 `unsupported_media_type`.
   2. `Content-Length` larger than the upload cap + 1 MiB: 413 `too_large`, before any body is read.
   3. Admission (section 5): the user already has `PDF2MD_MAX_PER_USER` requests in flight: 429 `too_many_requests`; the wait queue holds `PDF2MD_MAX_QUEUED` requests: 503 `server_busy`. Both carry `Retry-After: 5`. Then the request reserves its declared size (`Content-Length`, at most the cap + 1 MiB) from the `PDF2MD_MAX_BUFFERED_BYTES` budget, or gets 503 `server_busy`; the reservation is held until the request ends.
   4. The multipart body is read into memory. The `file` field is cut off with 413 as soon as it exceeds the cap. A second `file`, a second `password`, an unknown field, a missing `file`, a password over 1024 bytes or not UTF-8: 400 `bad_request`. An empty password counts as no password.
4. The server answers `200` with `Content-Type: application/x-ndjson; charset=utf-8` and streams events. The first line is `{"type":"accepted","bytes":N}`.
5. While waiting for a conversion slot, `{"type":"ping"}` every 10 s.
6. When a slot is acquired: `{"type":"progress","done":0,"total":0}` (the "left the queue" signal).
7. The engine runs on a blocking thread. Progress lines `{"type":"progress","done":d,"total":t}` are throttled to one per 50 ms, except that `done == total` is always sent. A `ping` is sent after 10 s without any other line.
8. The terminal line, then the stream closes: `{"type":"done","ok":true,"pages":n,"warnings":[…],"markdown":"…"}` or `{"type":"done","ok":false,"error":{"code","message","hint"}}`.
9. Timeout: `PDF2MD_CONVERT_TIMEOUT_SECS` after the slot was acquired, the engine is cancelled and the client immediately receives `done` with code `timeout`. The slot is held until the engine thread actually stops.
10. If the client disconnects at any point, the producer task cancels the engine and drops the upload, the ticket and the slot. Nothing persists.
11. One `conversion` log line is written per accepted request (see [security.md](security.md#5-logging-policy)).

Shutdown: on SIGTERM or Ctrl-C the server stops accepting connections and gives in-flight streams up to 20 s before exiting.

## 3. Authentication modes (`PDF2MD_AUTH_MODE`)

| Mode | When | Server behaviour | Azure-side protection |
|---|---|---|---|
| `easyauth` (default) | Final state | Every path except `/healthz` requires a non-empty `X-MS-CLIENT-PRINCIPAL-ID`, otherwise `401 unauthenticated`. The headers are trusted only if the environment variable `WEBSITE_AUTH_ENABLED` equals `true` (case-insensitive), which the platform sets when Easy Auth is on. It is read on every request. If it is not `true`, every path except `/healthz` returns `503 auth_not_configured` (fail closed). | Easy Auth: `RedirectToLoginPage`, `excludedPaths=["/healthz"]`, plus Assignment required on the enterprise application |
| `none` | Interim, local development, tests | Principal headers are never read. `/api/me` returns `user: null` and the UI shows "Anonymous". Per-user limits are keyed by client IP (`X-Client-IP`, else the peer address). | IP access restrictions: Allow rules `pdf2md-interim-NN` for the corporate CIDRs; everything else denied |

User identity in `easyauth` mode (`auth.rs`, `principal_from_headers`):

- `oid`: `X-MS-CLIENT-PRINCIPAL-ID` (required).
- `name`: the `name` claim from the base64 JSON in `X-MS-CLIENT-PRINCIPAL`, else `X-MS-CLIENT-PRINCIPAL-NAME`, else `Signed-in user`. Malformed base64 or JSON falls back silently.
- `upn`: `X-MS-CLIENT-PRINCIPAL-NAME`, else empty.

There is no role check in code. Who may sign in is decided in Entra ID (Assignment required = Yes).

`Deploy-PdfToMarkdownWeb.ps1` refuses to deploy `none` without at least one `pdf2md-interim-*` Allow rule, and refuses `easyauth` unless Easy Auth is enabled with authentication required.

## 4. Module map

### Backend: `crates/pdf2md-web/src`

| File | Responsibility |
|---|---|
| `main.rs` | mimalloc global allocator; reads `Config` (exit code 2 on an invalid value or a missing `index.html`); JSON tracing to stdout; logs the `startup` line; `axum::serve` with connect info and graceful shutdown (20 s grace). |
| `lib.rs` | `AppState` (config, admission, converter); `app()` builds the router and middleware stack; `log_filter()` forces `pdf_oxide` and `office_oxide` logs off; body limits (64 KiB everywhere, cap + 1 MiB on `/api/convert`). |
| `config.rs` | `Config::from_lookup` (pure) and `from_env`: parses and validates every environment variable (see [api.md](api.md#7-configuration)). `PlatformAuth` reads `WEBSITE_AUTH_ENABLED` at request time. |
| `auth.rs` | `AuthMode`, `Principal`, `principal_from_headers`, the `require_auth` middleware and `user_key` (`oid:<oid>` or `ip:<address>`). |
| `limits.rs` | `Admission`: per-user counter, queue counter, slot semaphore; RAII `Ticket`. |
| `convert.rs` | `POST /api/convert`: request checks, multipart reading, the NDJSON `Event` type, the producer task (ping, progress throttle, timeout, cancellation), `hash_key` and the per-conversion log line. |
| `converter.rs` | `Converter` trait (tests inject fakes); `EngineConverter` calls `pdf2md_engine::convert_bytes` inside `catch_unwind`; `Failure` (engine code, message, hint); a panic becomes code `internal`; warnings formatted `Page {n}: {message}`. |
| `errors.rs` | `ApiError`: the HTTP error catalogue and its JSON body, `Cache-Control: no-store`, `Retry-After`. |
| `me.rs` | `GET /api/me`. |
| `health.rs` | `GET /healthz`. |
| `static_files.rs` | Fallback route: serves `PDF2MD_STATIC_DIR` with cache headers; JSON 404 for `/api/*`, plain-text 404 otherwise; 405 for methods other than GET and HEAD. No SPA fallback. |
| `security.rs` | Security headers on every response. |

Tests live in `crates/pdf2md-web/tests/` (`api.rs`, `auth.rs`, `limits.rs`, `stream.rs`, `static_files.rs`, `log_hygiene.rs`).

### Frontend: `src/`

| File | Responsibility |
|---|---|
| `main.ts` | Entry point. |
| `app.ts` | Wiring: loads `/api/me`, schedules uploads, applies events to the state, renders. |
| `api.ts` | The only module that does network I/O: `me()` and `convert()` over `XMLHttpRequest`, NDJSON dispatch, HTTP status handling, client-side error codes (see [api.md](api.md#5-client-side-errors)). |
| `ndjson.ts` | Incremental NDJSON line reader. |
| `state.ts` | Pure state transitions for the file list, including the pre-upload size check (`tooLargeError`) and mapping of `done` errors (password prompts for `password_required` and `wrong_password`). |
| `download.ts` | `.md` download for one file; ZIP (`fflate`) for several, with never-collide names. |
| `format.ts` | Display formatting helpers. |
| `platform.ts` | Browser platform helpers. |
| `view/*.ts` | DOM views: shell, input panel, file list, preview, Markdown renderer (no `innerHTML`, links never clickable), user badge, footer. |

## 5. Admission and concurrency

`limits.rs` enforces three limits, all set by app settings:

| Limit | Default | Effect when reached |
|---|---|---|
| `PDF2MD_MAX_PER_USER` | 4 | New request from that user: 429 `too_many_requests`, `Retry-After: 5` |
| `PDF2MD_MAX_QUEUED` | 32 | New request from anyone: 503 `server_busy`, `Retry-After: 5` |
| `PDF2MD_MAX_BUFFERED_BYTES` | 1 GiB | New request whose declared size (`Content-Length`, else the cap + 1 MiB) does not fit the remaining upload memory: 503 `server_busy`, `Retry-After: 5` |
| `PDF2MD_MAX_CONCURRENT` | 2 | Further accepted requests wait in the queue (with pings) |

- Admission happens after the auth, media type and `Content-Length` checks and before the body is read, so a refused request costs no upload memory beyond what is in flight.
- An admitted request holds a `Ticket`. It counts toward the queue until it gets a slot, and toward its user until it ends. The ticket gives both counts back on drop, whatever the reason (success, error, client gone, panic).
- The slot is a `tokio` semaphore permit, held for the whole engine run (including after a timeout, until the engine stops).
- The browser runs at most `min(2, PDF2MD_MAX_PER_USER)` uploads per tab (`maxParallelUploads` in `/api/me`). On 429, or 503 `server_busy`, the client reschedules the file after `Retry-After`.
- `PDF2MD_ENGINE_THREADS` caps the engine's worker threads per conversion (default: engine decides).

## 6. What is stored

Nothing.

- The upload is held in memory for the duration of the request only. The producer task owns it; it is dropped when the conversion ends or the client disconnects.
- The Markdown is sent in the terminal `done` line and then dropped. The browser keeps it for preview and download.
- No disk writes, no database, no storage account, no session state, no cache of results. The only file written at runtime is the copy of the binary that `startup.sh` places under `/tmp`.
- Logs contain no file names, passwords or document content (see [security.md](security.md#5-logging-policy)).
- Easy Auth's token store is disabled (`tokenStore.enabled = false`).
