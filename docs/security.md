# Security notes

What PDF2MD Web protects against, how, and what IT may want to add. See [architecture.md](architecture.md) for the components and [api.md](api.md) for the endpoints.

## 1. Summary

- Users sign in with Entra ID through App Service authentication (Easy Auth). Only users and groups assigned to the enterprise application can sign in. Until Easy Auth is set up, the app runs without sign-in behind App Service IP access restrictions.
- There is no client secret and no certificate: Easy Auth uses the OpenID Connect ID-token flow.
- Files are converted in memory and never stored. Logs carry no file names, passwords or document content.
- The app calls no downstream API. The only Graph permission is `User.Read` (delegated), used by the sign-in.

## 2. Threat model

| Threat | Mitigation |
|---|---|
| Anonymous internet access | Final state: Easy Auth with `requireAuthentication = true`, `RedirectToLoginPage`, and Assignment required = Yes on the enterprise application. Only `/healthz` is excluded; it returns version and commit only. Interim state: IP access restrictions (`pdf2md-interim-NN` Allow rules, everything else denied). `Deploy-PdfToMarkdownWeb.ps1` refuses to deploy `none` mode without an interim rule, and `easyauth` mode without Easy Auth enabled. |
| Spoofed identity headers | The App Service front end strips client-supplied `X-MS-CLIENT-PRINCIPAL*` headers and injects its own. The server trusts them only in `easyauth` mode and only when `WEBSITE_AUTH_ENABLED` is `true` (read on every request). Otherwise it answers 503 `auth_not_configured` on every path except `/healthz` (fail closed). In `none` mode the headers are never read. |
| Hostile PDFs | The engine runs on a blocking thread inside `catch_unwind`; a panic becomes an `internal` error for that file only. The engine parses on threads with a 16 MiB stack. Each conversion has a timeout (`PDF2MD_CONVERT_TIMEOUT_SECS`, 300 s by default) and is cancelled when it expires. The upload size is capped (250 MiB by default), checked on `Content-Length` and again while reading. Passwords are capped at 1024 bytes. |
| Resource exhaustion | Admission limits: 4 in-flight requests per user (429), 32 queued server-wide (503), 2 conversions at once. Limits are checked before the body is read. Every count is released on drop, including on disconnect. Request bodies are limited to 64 KiB on every route except `/api/convert`. |
| Data exposure | No persistence: no disk writes, no storage, no session state, Easy Auth token store disabled. No file names, passwords or content in logs (section 5). HTTPS only (`httpsOnly`, `requireHttps`, minimum TLS 1.2, HSTS). `Cache-Control: no-store` on API answers. Strict CSP, `X-Frame-Options: DENY`, `frame-ancestors 'none'`, `Referrer-Policy: no-referrer`. The Markdown preview is built with DOM nodes (no `innerHTML`) and links are never clickable (no `href`), as in the desktop app. |
| CSRF | `/api/convert` has no side effect beyond compute: it changes no state and stores nothing. There is no CORS, so a cross-origin page cannot read the response. `/api/me` is read-only. |
| Deployment tampering | The deploy script checks the app zip against `SHA256SUMS.txt` before deploying. FTPS is disabled by the deploy script. The SCM (Kudu) site is not IP-restricted but requires Entra-authenticated access. |

## 3. Secrets

There are none in the application. The Entra Directory (tenant) ID and Application (client) ID are identifiers, not secrets. The repository holds only placeholders (`00000000-0000-0000-0000-000000000000`, RFC 5737 ranges such as `203.0.113.0/24`).

## 4. Recommended hardening for IT (not done by the scripts)

- Disable basic authentication publishing credentials (FTP and SCM basic auth) on the Web App. The deploy script uses `az webapp deploy` with your Entra login and does not need them.
- If policy requires it, use a private endpoint or VNet integration, and restrict the SCM site to the admin network.
- Review the Conditional Access policies that apply to the enterprise application (MFA, compliant device).
- Keep the list of users and groups assigned to the enterprise application short; review it periodically.
- Optionally forward App Service logs to a Log Analytics workspace under the organisation's retention policy. The logs contain no document data (section 5).

## 5. Logging policy

Logs are JSON lines on stdout, visible in the App Service log stream (`az webapp log tail`). There is no Application Insights.

### Logged

| Line | Fields |
|---|---|
| `startup` (once) | `version`, `commit`, `auth_mode`, `max_upload_bytes`, `max_concurrent`, `max_queued`, `max_per_user`, `convert_timeout_secs`, `static_dir`, `addr` |
| `response` (one per HTTP request) | from the request span: `method`, `path` (never the query string), `request_id`; plus `status` and `latency_ms` |
| `conversion` (one per accepted `/api/convert` request) | `request_id`, `user` (first 12 hex characters of the SHA-256 of the user key `oid:<object id>` or `ip:<address>`; never the name, UPN, object ID or IP in clear), `bytes`, `pages` (0 on failure), `duration_ms`, `outcome` (`ok`, an engine error code, `timeout` or `client_gone`) |
| Shutdown and fatal errors | `shutdown requested; finishing in-flight requests`, `shutdown grace period elapsed; exiting`, `server failed` |

A configuration error at startup is printed to stderr as `pdf2md-web: invalid configuration: …` (it names the variable, not secret values).

### Forbidden

- The file name (the multipart file name is read by no code path that logs).
- The password.
- Document content: text, Markdown, metadata, warnings, and the detail text of `corrupt`, `io` or `internal` errors. Those go to the user in the `done` line, never to the log.
- Request and response bodies, query strings.

### Parser crates

The PDF parser crates `pdf_oxide` and `office_oxide` emit debug logs that quote document content. `log_filter` in `crates/pdf2md-web/src/lib.rs` appends `pdf_oxide=off,office_oxide=off` to whatever `RUST_LOG` says, so their output is off at every level, including `RUST_LOG=trace`. If `RUST_LOG` is invalid, the fallback filter is `info` with the same two targets off.

### Test

`crates/pdf2md-web/tests/log_hygiene.rs` captures all logs at `trace` level (through `log_filter`) while converting a password-protected corpus PDF with a wrong password and a normal corpus PDF, both uploaded as `Confidential-Merger-Plan-7731.pdf` with password `Zebra-Horse-Battery-9431`. It asserts that `conversion` lines were written and that neither the file name, the password nor text from the documents appears in the logs. It runs in CI with `cargo test --workspace --profile ci`.
