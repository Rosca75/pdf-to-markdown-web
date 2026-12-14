# HTTP API

The server exposes three API endpoints and serves the static UI. Every response carries the security headers in section 6. See [architecture.md](architecture.md) for the request lifecycle and [security.md](security.md) for the threat model.

## 1. Endpoints

| Method and path | Auth | Purpose |
|---|---|---|
| `GET /healthz` | Never (excluded from Easy Auth and from the server's own check) | Liveness and version |
| `GET /api/me` | Mode-dependent | Signed-in user, auth mode, limits, version |
| `POST /api/convert` | Mode-dependent | One PDF in, NDJSON event stream out |
| `GET`/`HEAD` anything else | Mode-dependent | Static UI from `PDF2MD_STATIC_DIR` |

"Mode-dependent": in `easyauth` mode the request needs the Easy Auth principal headers and `WEBSITE_AUTH_ENABLED=true` (otherwise 401 or 503, see section 3); in `none` mode no check is made.

### `GET /healthz`

```json
{"status":"ok","version":"1.0.0","commit":"0123456789ab"}
```

`Cache-Control: no-store`. No dependencies are checked. App Service uses it as the health check path; the deploy script polls it for the new version.

### `GET /api/me`

```json
{
  "version": "1.0.0",
  "commit": "0123456789ab",
  "authMode": "easyauth",
  "user": { "name": "Test User", "upn": "test.user@example.com" },
  "limits": { "maxUploadBytes": 262144000, "maxParallelUploads": 2, "convertTimeoutSecs": 300 },
  "signOutUrl": "/.auth/logout"
}
```

- `authMode`: `easyauth` or `none`.
- `user`: `null` in `none` mode.
- `maxParallelUploads`: `min(2, PDF2MD_MAX_PER_USER)`.
- `signOutUrl`: `/.auth/logout` in `easyauth` mode, `null` in `none` mode.
- `Cache-Control: no-store`.

### `POST /api/convert`

Request:

- `Content-Type: multipart/form-data`.
- Field `file`: the PDF, exactly once. The file name sent by the browser is ignored and never logged.
- Field `password`: optional, at most 1024 bytes of UTF-8. An empty value counts as absent.
- Any other field, a repeated field or a missing `file`: 400.
- Body limit: `PDF2MD_MAX_UPLOAD_BYTES` for the file, plus 1 MiB for multipart framing.
- The UI sends `X-Requested-With: XMLHttpRequest`, which makes Easy Auth answer 401 rather than a redirect when the session has expired.

Checks before the stream starts, in order: auth (401/503), media type (415), `Content-Length` (413), admission (429/503), body read (413/400). See section 3.

Success response: `200`, `Content-Type: application/x-ndjson; charset=utf-8`, `Cache-Control: no-store`, `X-Accel-Buffering: no`, body = NDJSON events (section 2).

### Static files

- `/` and `/index.html`: `Cache-Control: no-cache`.
- `/assets/*` (hashed file names): `Cache-Control: public, max-age=31536000, immutable`.
- Other files (for example `/favicon.png`): `no-cache`.
- Unknown path under `/api` or `/api/*`: 404 JSON `not_found`.
- Other unknown path: 404 `text/plain` `Not found`. There is no SPA fallback.
- Methods other than GET and HEAD on static paths: 405 `Method not allowed`.
- Request bodies on every route except `/api/convert` are limited to 64 KiB.

## 2. NDJSON event contract

One JSON object per line, each terminated by `\n`. Every object has a `type`.

| `type` | Fields | When |
|---|---|---|
| `accepted` | `bytes` (u64): size of the uploaded file | First line, once the whole file is in memory |
| `ping` | none | Every 10 s while waiting for a slot, and after 10 s without another line during conversion. Clients ignore it. |
| `progress` | `done`, `total` (pages) | `{0,0}` once when the conversion slot is acquired (total not yet known); then engine progress, at most one line per 50 ms, except `done == total` which is always sent |
| `done` | `ok` (bool); on success `pages`, `warnings` (strings), `markdown`; on failure `error` `{code, message, hint}` | Last line; the stream then closes |

Fields that do not apply are omitted, not `null`. Warnings are formatted `Page {n}: {message}` (1-based page) or the bare message when not tied to a page.

Successful conversion:

```
{"type":"accepted","bytes":48213}
{"type":"progress","done":0,"total":0}
{"type":"progress","done":1,"total":3}
{"type":"progress","done":3,"total":3}
{"type":"done","ok":true,"pages":3,"warnings":["Page 2: skipped"],"markdown":"# Title\n\nText...\n"}
```

Waiting in the queue, then a password error:

```
{"type":"accepted","bytes":91022}
{"type":"ping"}
{"type":"progress","done":0,"total":0}
{"type":"done","ok":false,"error":{"code":"password_required","message":"This PDF is protected by a password.","hint":"Enter the document password to unlock it."}}
```

Timeout (with the default 300 s):

```
{"type":"done","ok":false,"error":{"code":"timeout","message":"Converting this PDF took longer than 5 minutes and was stopped.","hint":"Split the PDF into smaller parts and add them again."}}
```

Rules:

- The timeout is `PDF2MD_CONVERT_TIMEOUT_SECS`, measured from slot acquisition. The minutes in the message are the timeout divided by 60, rounded up.
- If the client disconnects, the server cancels the engine; no `done` line is sent.
- If the stream ends without a `done` line, the client reports `connection_lost`.

## 3. HTTP errors (before the stream)

Body: `{"error":{"code":"…","message":"…","hint":"…"}}`, `Content-Type: application/json`, `Cache-Control: no-store`. Wording from `crates/pdf2md-web/src/errors.rs`:

| Status | `code` | `message` | `hint` |
|---|---|---|---|
| 400 | `bad_request` | The upload did not contain exactly one PDF file. | Add the file again. |
| 401 | `unauthenticated` | You are not signed in. | Reload the page to sign in. |
| 413 | `too_large` | This PDF is larger than the {N} MB upload limit. | Split or compress the PDF, then add it again. |
| 415 | `unsupported_media_type` | The upload format was not recognised. | Reload the page and add the file again. |
| 429 | `too_many_requests` | You already have several files converting. | Wait for one to finish; the file will start automatically. |
| 503 | `server_busy` | The server is busy converting other files. | The file will start automatically when a slot frees up. |
| 503 | `auth_not_configured` | Sign-in is not configured on this server yet. | Contact the owner of PDF2MD. |
| 404 | `not_found` | Not found. | Check the address. |

- `{N}` is `PDF2MD_MAX_UPLOAD_BYTES / 1048576`, rounded down (250 by default).
- 429 and 503 `server_busy` carry `Retry-After: 5`.
- In `easyauth` mode, `auth_not_configured` is returned on every path except `/healthz` while `WEBSITE_AUTH_ENABLED` is not `true`.
- The App Service front end can also answer on its own (403 from IP restrictions, 302 to sign-in, 401 for XHR without a session, front-end error pages). Those bodies are not this JSON.

## 4. Engine error codes (in `done`)

Sent in `done.error` with the engine's own wording (`crates/pdf2md-engine/src/error.rs`), unchanged:

| `code` | `message` | `hint` |
|---|---|---|
| `not_a_pdf` | This file is not a PDF document. | Choose a file with the .pdf extension. Renaming another format to .pdf does not convert it. |
| `corrupt` | The PDF is damaged and could not be read ({detail}). | Open the file in a PDF viewer and re-save or print it to a new PDF, then try again. |
| `password_required` | This PDF is protected by a password. | Enter the document password to unlock it. |
| `wrong_password` | The password is incorrect. | Check the password (it is case-sensitive) and try again. |
| `no_text_layer` | This PDF contains no extractable text (it is probably a scanned image). | Run the PDF through an OCR tool first; OCR is not supported by PDF2MD. |
| `io` | The file could not be read ({detail}). | Make sure the file is not open in another program and the drive is available. |
| `internal` | An unexpected error occurred while reading this PDF ({panic text}). | Try again. If it keeps failing, re-save the PDF with a PDF viewer and add the new copy. |
| `timeout` | Converting this PDF took longer than {M} minutes and was stopped. | Split the PDF into smaller parts and add them again. |

`internal` is produced by the server when the engine panics (`converter.rs`); `timeout` by `convert.rs`. The engine's `cancelled` code is never sent (it only happens when the client is gone). The engine's file-path codes (`not_found`, `permission_denied`) cannot occur for in-memory uploads.

The UI turns `password_required` and `wrong_password` into a password prompt.

## 5. Client-side errors

Produced by the browser (`src/api.ts`, `src/state.ts`), shown in the file list:

| `code` | `message` | `hint` | When |
|---|---|---|---|
| `too_large` | This PDF is larger than the {N} MB upload limit. | Split or compress the PDF, then add it again. | File larger than `maxUploadBytes` when added (no upload), or a server 413 |
| `upload_failed` | The upload was interrupted. | Check your connection, then remove the file and add it again. | Network error or status 0 with a valid session; any other non-200 status without our JSON body |
| `connection_lost` | The connection to the server was lost during conversion. | Remove the file and add it again. | The 200 stream ended without a `done` line |
| `session_expired` | Your sign-in session has expired. | Reload the page to sign in again, then add the file again. | 401, or a network error after which `GET /api/me` answers 401 or a redirect |
| `server_busy` | The server is busy converting other files. | Wait a minute, then remove the file and add it again. | The server kept answering 429 or 503 `server_busy`: shown after 12 automatic retries (`MAX_RETRIES` in `src/app.ts`) |
| `timeout` | (server text) | (server text) | `done` with code `timeout` |
| `auth_not_configured` | (server text) | (server text) | 503 `auth_not_configured` |

Status handling in `api.ts`: 429, and 503 with code `server_busy` or a non-JSON body, reschedule the file after `Retry-After` (default 5 s) without showing an error, up to 12 times; then the file shows `server_busy`. Any other error status with our JSON body shows the server's code, message and hint.

## 6. Response headers

Set on every response by `security.rs`:

| Header | Value |
|---|---|
| `Content-Security-Policy` | `default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; font-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'` |
| `X-Content-Type-Options` | `nosniff` |
| `Referrer-Policy` | `no-referrer` |
| `X-Frame-Options` | `DENY` |
| `Permissions-Policy` | `camera=(), microphone=(), geolocation=()` |
| `Strict-Transport-Security` | `max-age=31536000` |

Also: `x-request-id` (taken from the request or generated as a UUID) on every response; `Cache-Control` as described per endpoint. No CORS headers are ever sent.

## 7. Configuration

Read once at startup from environment variables (`config.rs`), except `WEBSITE_AUTH_ENABLED`, which is read on every request. An invalid value stops the server with a message naming the variable on stderr and exit code 2. Startup also fails if `PDF2MD_STATIC_DIR` has no `index.html`.

| Variable | Type | Default | Meaning |
|---|---|---|---|
| `PORT` | u16 | `WEBSITES_PORT` if set, else `8000` | Listen port. The deploy script sets `WEBSITES_PORT=8000`. |
| `PDF2MD_BIND` | IP address | `0.0.0.0` | Listen address |
| `PDF2MD_STATIC_DIR` | path | `<exe dir>/static` | Built UI. `startup.sh` sets it to `<wwwroot>/static`. |
| `PDF2MD_AUTH_MODE` | `easyauth` or `none` (any case) | `easyauth` | See [architecture.md](architecture.md#3-authentication-modes-pdf2md_auth_mode) |
| `WEBSITE_AUTH_ENABLED` | string | unset | Set by App Service when Easy Auth is on. Only `true` (any case) counts. |
| `PDF2MD_MAX_UPLOAD_BYTES` | u64 ≥ 1 | `262144000` (250 MiB) | Per-file cap |
| `PDF2MD_MAX_BUFFERED_BYTES` | u64 ≥ upload cap + 1 MiB | `1073741824` (1 GiB), or the upload cap + 1 MiB if larger | Upload bytes held in memory across all requests, queued or converting; a request that would exceed it gets 503 `server_busy` before its body is read |
| `PDF2MD_MAX_CONCURRENT` | usize ≥ 1 | `2` | Conversions running at once, server-wide |
| `PDF2MD_MAX_QUEUED` | usize | `32` | Accepted requests waiting for a slot; more gives 503 |
| `PDF2MD_MAX_PER_USER` | usize ≥ 1 | `4` | In-flight requests per user (Entra object ID, or client IP in `none` mode); more gives 429 |
| `PDF2MD_CONVERT_TIMEOUT_SECS` | u64 ≥ 10 | `300` | Per conversion, from slot acquisition |
| `PDF2MD_ENGINE_THREADS` | usize ≥ 1 | unset (engine decides) | Engine worker threads per conversion |
| `RUST_LOG` | tracing filter | `info` | Log filter. `pdf_oxide` and `office_oxide` are always forced off. |

The deploy script sets these app settings from the settings file (`limits.*` and `authMode`): `PDF2MD_AUTH_MODE`, `PDF2MD_MAX_UPLOAD_BYTES`, `PDF2MD_MAX_CONCURRENT`, `PDF2MD_MAX_QUEUED`, `PDF2MD_MAX_PER_USER`, `PDF2MD_CONVERT_TIMEOUT_SECS`, plus `RUST_LOG=info`, `WEBSITES_PORT=8000`, `SCM_DO_BUILD_DURING_DEPLOYMENT=false` and `ENABLE_ORYX_BUILD=false`.
