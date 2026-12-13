# Decisions

Binding decisions for PDF2MD Web 1.0.0, taken from the migration plan (v1.0,
2026-12-13). **Owner** marks answers given by the owner, **Plan** decisions derived
in the plan.

## Decision record

| # | Topic | Decision | Source |
|---|---|---|---|
| D1 | Hosting | A **code-based Linux Web App with the Python runtime stack** (same family as the owner's `pptx-compressor`), on the **existing B3 App Service plan** (4 vCPU, 7 GB, shared with other apps). The Python stack is only the base image: a custom startup command launches our static Rust binary. No container and no ACR. | Owner (zip deploy, Python stack, B3). It supersedes the earlier "Linux container + ACR" answer, which is incompatible with zip deploy. |
| D2 | Deployment | **Manual.** The Azure sandbox cannot connect to GitHub. GitHub Actions builds a release bundle, and the owner downloads it, **uploads it to Azure Cloud Shell (`~`)** and runs a PowerShell script there that calls the `az` CLI. | Owner |
| D3 | Authentication | **App Service built-in authentication (Easy Auth)** with a single-tenant Entra ID app registration. The backend trusts only the platform-injected `X-MS-CLIENT-PRINCIPAL*` headers, and only when the platform reports Easy Auth as enabled. | Owner |
| D4 | Authorization | **Assigned users and groups only**: `appRoleAssignmentRequired = true` on the enterprise application, with access managed in Entra. No role check in code. | Owner |
| D5 | Entra client credential | **No client secret.** Easy Auth uses OpenID Connect with ID tokens only (ID token issuance enabled on the registration), which is enough because the app calls no downstream API. There is no secret to rotate or leak. | Plan |
| D6 | Entra fallback | The owner probably lacks the rights to register apps. Scripts try, and on refusal they generate a filled-in **IT admin request document**. Until IT completes it, the app runs in **interim mode: no login, protected by App Service IP access restrictions** (corporate egress CIDRs) and showing "Anonymous" in the header. | Owner |
| D7 | Server data | **Stateless streaming.** Each upload is one HTTP request. The server converts in memory, streams progress, returns the Markdown in the same response, then forgets everything. No disk writes, no storage account, no session state. The browser keeps the Markdown for preview and download. | Owner |
| D8 | Download | One ready file downloads as `<stem>.md`. Several download as a single ZIP, `pdf2md-YYYYMMDD-HHMMSS.zip` (local time), using the same never-collide naming as today **within the batch**: `report.md`, `report (1).md`, case-insensitive. Same behaviour on every browser. | Owner |
| D9 | Engine reuse | **Copied verbatim** from the pinned commit, with provenance recorded in `ENGINE_SOURCE.md`. | Owner |
| D10 | Upload limit | **250 MiB per PDF** (262 144 000 bytes), configurable. | Owner |
| D11 | UI changes allowed | Only those listed in section 2.3, including a signed-in user badge (name + "Sign out") at the right of the app bar. | Owner |
| D12 | Backend stack | Rust, **axum 0.8 + tokio**, a single binary `pdf2md-web` serving both API and static UI, statically linked for `x86_64-unknown-linux-musl`, using mimalloc as today. | Plan |
| D13 | Frontend stack | The existing framework-free TypeScript + Vite UI, ported. Only `fflate` is added, for ZIP creation. | Plan |
| D14 | Progress transport | Response body streamed as **NDJSON** (`application/x-ndjson`) on the upload request itself, read with `XMLHttpRequest`, which gives both upload progress and incremental response text. | Plan |
| D15 | Concurrency | At most 2 conversions server-wide (`PDF2MD_MAX_CONCURRENT`), at most 32 waiting (`PDF2MD_MAX_QUEUED`), at most 4 in flight per user (`PDF2MD_MAX_PER_USER`), and at most 2 parallel uploads per browser tab. All server values are app settings. | Plan |
| D16 | Observability | JSON logs to stdout, visible in the App Service log stream. No Application Insights. Logs never contain file names, passwords or document content. | Plan |
| D17 | Versioning | Workspace and package version **1.0.0**. Release tags `v1.0.0`, …. The release workflow runs on `v*` tags and on `workflow_dispatch`. | Plan |
| D18 | Product name | It stays **PDF2MD** (title, header and logo unchanged). The repository and binary are `pdf-to-markdown-web` / `pdf2md-web`. | Plan |
| D19 | Browsers | Current Edge, Chrome, Firefox and Safari. Build target `es2022`. | Plan |

## UI differences

The only intended user-visible differences from the desktop UI (anything else is a
regression; changing this list needs a new decision here):

1. **Tagline**: "PDF in, Markdown out. Your files never leave this computer." becomes "PDF in, Markdown out. Files are converted in memory and never stored."
2. **User badge** at the right end of the app bar: the display name and a "Sign out" link (`/.auth/logout`). In interim mode it shows "Anonymous" with no link.
3. **Upload phase**: a file row shows the chip "Uploading NN%" with its small progress bar before "Queued" or "Extracting NN%".
4. **Convert to Markdown** triggers a browser download (D8) instead of a folder picker. The result summary reads "`report.md` downloaded" or "3 files downloaded as `pdf2md-20261213-101500.zip`". The "Show saved files" details list shows output file names instead of absolute paths.
5. **Tooltips** that showed the absolute path (file row `title`, preview title) show `name · size` instead, for example `report.pdf · 2.3 MB`.
6. **Web-specific error messages** (section 6.7): upload too large, upload interrupted, session expired, server busy, conversion timeout.
7. **Wording**: "restart PDF2MD" becomes "reload the page".

Everything else must stay identical: layout, CSS, drop zone texts and states, file list, chips, password-unlock flow, overall progress bar, preview (rendered and raw), Copy, keyboard accessibility, the `aria-live` announcements, and the light and dark themes.

## Dependencies

| Dependency | Licence | Why |
|---|---|---|
| `axum`, `tokio`, `tokio-stream`, `tower`, `tower-http`, `tracing`, `tracing-subscriber`, `base64`, `bytes`, `futures-util`, `http-body-util` | MIT | Web server stack (plan 5.1) |
| `sha2` | MIT/Apache-2.0 | Hash user keys in logs (already in the lockfile via `pdf_oxide`) |
| `uuid` (transitive, via `tower-http` `request-id`) | MIT/Apache-2.0 | Request ids |
| `fflate` | MIT | ZIP creation in the browser (plan 6.1) |
| `@playwright/test` (pinned to the session's preinstalled 1.63.0) | Apache-2.0 | End-to-end tests (plan 6.1) |

No other dependency was added.

## Deviations

Places where the implementation differs from, or goes beyond, the letter of the plan.
None weakens authentication, adds server-side storage, or changes the UI beyond the
list above.

### Server (`crates/pdf2md-web`)

1. **Parser logs forced off.** A log-hygiene test showed that `pdf_oxide` emits debug and trace `log` records that quote document text. `log_filter` appends `pdf_oxide=off,office_oxide=off` to `RUST_LOG`, so no `RUST_LOG` value can surface document content (plan D16, 12.5).
2. **`Config.platform_auth`.** `WEBSITE_AUTH_ENABLED` is read at request time as planned, through a `PlatformAuth` value (`FromEnv` in production, `Fixed(bool)` in tests), so the auth tests can run in parallel without mutating process environment.
3. **Test accessors on `Admission`:** `counts()` and `free_slots()`.
4. **Timeout handling.** On timeout the `done` line with code `timeout` is sent immediately; the conversion slot stays held until the engine has actually stopped (it checks the cancel token), so a stuck engine cannot oversubscribe the CPU.
5. **Malformed multipart framing** (for example a missing boundary) answers 415 `unsupported_media_type`, like a non-multipart body. Non-GET/HEAD requests to static paths answer a plain 405.
6. **Check order.** `/api/convert` checks the media type (415) and `Content-Length` (413) before admission (429/503), as listed in plan 5.4; plan 3.2 lists admission first. Rejecting an oversized declared body before admission costs nothing and never takes a queue place.
7. **Reported version.** `/healthz` and `/api/me` report `PDF2MD_BUILD_VERSION`: the version passed to `scripts/package.sh` (through `PDF2MD_VERSION` at build time), else the crate version. CI packages prerelease versions such as `0.0.0-ci.N`, and the smoke test requires `/healthz` to match the package's `VERSION` file.
8. **Upload memory budget (`PDF2MD_MAX_BUFFERED_BYTES`, default 1 GiB).** Raised in review: with the planned limits, 32 queued and 2 converting requests could each hold a 250 MiB upload, more than 8 GiB on a 7 GB plan shared with other apps. Each request now reserves its declared size (at most the cap + 1 MiB) before its body is read and keeps it until it ends; a request that does not fit gets 503 `server_busy` with `Retry-After: 5`, which the client already retries. The default is raised automatically if the upload cap is larger, and a smaller explicit value is a startup error. Not exposed in the Cloud Shell settings file; set the app setting directly to change it.
9. **Engine panics are isolated twice:** inside `EngineConverter` (as in `jobs.rs`) and again around any `Converter` in the stream producer, so injected converters get the same `internal` mapping.

### Frontend (`src/`)

1. `ConvertHandlers.onDone` receives `ConvertResult` (`DonePayload` without `id`); `app.ts` adds the id back, since the HTTP layer does not know file ids.
2. `mount()` calls `renderUser` itself (the refs exist only after mount); `main.ts` fetches `/api/me` first and keeps the "PDF2MD could not start: …" fallback.
3. **Password retry** starts the upload immediately, even if 2 uploads are running, so the password is never parked anywhere while waiting for a slot. The server's per-user limit (4) still applies. If that retry gets a busy answer, only the retry timer's closure holds the password, never the store or a map.
4. New store transition `requeued(id)` (uploading or extracting back to queued) for busy answers. Consecutive busy answers are counted per file and reset when the server accepts the upload; the 13th busy answer (after 12 retries) fails the file with `server_busy`.
5. A 503 without the server's JSON body (for example from the App Service front end) is retried like `server_busy`; other unexpected statuses report `upload_failed`.
6. On Convert, a ready file without Markdown goes to `failed` before names are planned, so it does not consume a name such as `report.md`.
7. The Convert button keeps its desktop busy label "Saving…" (plan 6.5 changes only the status text, now "Preparing download…"). The handler yields one tick after `savingStarted` so the busy state paints before the ZIP is built.
8. The user name element has a `title` with the UPN, because long names are cut off with an ellipsis.
9. `app.test.ts` had 55 cases at `b055280` (plan estimated 67). All are ported; three desktop-specific ones became their nearest web equivalents ("dialog fails" → "input is reset so the same file can be re-added"; "late getMarkdown" → stale preview race on selection change; "preview fetch fails, then retry" → "ready file has no markdown, then retry").

### Azure scripts (`deploy/`)

1. `Get-PdfToMarkdownWebStatus.ps1` uses `[CmdletBinding()]` without `SupportsShouldProcess`: it is read-only, and declaring the flag without calling ShouldProcess is an analyzer warning.
2. The module exports extra helpers beyond plan 10.1 (`Get-Pdf2MdValue`, `Test-Pdf2MdGuid`, `Test-Pdf2MdCidr`, `Get-ArmUri`, `Get-AccessRestrictionRule`, `Get-PackageVersion`, `Get-InterimIpRule`, `Test-AzAuthorizationDenied`, `Wait-EasyAuthReady`), all covered by Pester. Plural nouns mandated by the plan (`Get-AppSettingsArgs`, `Read-Pdf2MdSettings`, `Save-Pdf2MdSettings`) carry a justified analyzer suppression.
3. `Test-PackageChecksum` returns `$true`/`$false`; the deploy script throws on `$false`.
4. The deploy script looks for `SHA256SUMS.txt` at `../SHA256SUMS.txt` first (the bundle layout), then next to the zip's folder, so `-PackagePath` also works outside the bundle.
5. `Wait-Healthz` accepts a host name or a URL and keeps polling while the previous version still answers; it reports a version mismatch only at the timeout.
6. `Register-EntraApp.ps1` reuses `entra.clientId` from settings when set, stops if several apps share the display name, and saves whatever IDs are known even when later steps are denied (the request document then gives IT the client ID to reuse).
7. `Enable-EasyAuth.ps1` also rejects the all-zero placeholder GUID.

### Toolchain

1. **`rust-version` raised from 1.88 to 1.89** (fallback F8). The lockfile copied from the source at `b055280` already pins `aes 0.9.3` and `uuid 1.28.0`, which require rustc 1.89, so 1.88 never built the workspace with `--locked`. `cargo +1.89 check --workspace --all-targets --locked` passes. CI and releases use the current stable toolchain (`rust-toolchain.toml`).

### Tests, packaging and CI

1. Project-specific Playwright specs (keyboard checks in `none` only; session expiry in `easyauth` only) are selected with title tags and per-project `grepInvert`, so runs show no skipped tests.
2. `scripts/e2e-server.sh` binds the server to `127.0.0.1`.
3. The `vendored-integrity` job also fails on files under the vendored paths that are missing from the checksum list.
4. `testResults.xml` (Pester `-CI`) and `.vitest/` are git-ignored.
5. The local session had no `apt` package for PowerShell; PowerShell 7.4 was run from the official tarball in a scratch directory to run PSScriptAnalyzer and Pester before CI.
