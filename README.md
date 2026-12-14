# PDF2MD Web

PDF2MD converts PDFs to clean Markdown in the browser. It is the web edition of the
[PDF2MD desktop app](https://github.com/Rosca75/pdf-to-markdown), running as an
Azure App Service Web App behind Microsoft Entra ID sign-in.

**Files are converted in memory and never stored.** Each upload is one HTTP
request: the server converts the PDF in memory, streams progress back, returns the
Markdown in the same response and then forgets everything. The browser keeps the
Markdown for preview and download (one `.md`, or several in one ZIP).

## Architecture

```
Browser (Edge/Chrome/Firefox/Safari)
   │  HTTPS (TLS terminated by App Service front end)
   ▼
App Service front end ── Easy Auth (Entra ID) ── or, in interim mode, IP access restrictions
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
                └─ pdf2md-engine::convert_bytes on a blocking thread (≤ 2 at once)
```

- `crates/pdf2md-web`: the server (Rust, axum + tokio), one static binary serving the API and the UI.
- `crates/pdf2md-engine`, `crates/pdf-fixtures`, `tests/corpus`: the conversion engine, vendored verbatim (see below).
- `src/`: the framework-free TypeScript UI (Vite).
- `deploy/`: App Service startup script and the Azure Cloud Shell deployment scripts.

More: [architecture](docs/architecture.md), [API and NDJSON contract](docs/api.md),
[security](docs/security.md), [decisions](docs/decisions.md).

## Local development

Requirements: Rust (stable, ≥ 1.89), Node 22 or 24 LTS.

```bash
npm ci
npm run build
```

```bash
PDF2MD_AUTH_MODE=none PDF2MD_STATIC_DIR=dist cargo run -p pdf2md-web
```

The server listens on <http://127.0.0.1:8000>. For UI work with hot reload, keep the
server running and start Vite on port 5173, which proxies `/api` and `/healthz` to 8000:

```bash
npm run dev
```

All settings are environment variables (`PDF2MD_*`, see [docs/api.md](docs/api.md#configuration)).
`PDF2MD_AUTH_MODE=none` disables sign-in for local use; the default, `easyauth`, fails
closed unless App Service Easy Auth is on.

## Tests

```bash
cargo fmt --all --check
```

```bash
cargo clippy --workspace --all-targets -- -D warnings
```

```bash
cargo test --workspace --profile ci
```

```bash
npm ci && npm test && npm run build
```

```bash
bash scripts/package.sh 1.0.0 && bash scripts/smoke.sh out/pdf2md-web-1.0.0.zip
```

```bash
npm run e2e
```

`package.sh` needs `musl-tools` (`musl-gcc`) and the `x86_64-unknown-linux-musl` Rust
target. In a session with a preinstalled Chromium, run the end-to-end tests with
`PW_CHROMIUM_PATH=/opt/pw-browsers/chromium npm run e2e`. The Azure scripts are checked with
PSScriptAnalyzer and Pester (`Invoke-Pester -Path deploy/tests`).

## Release

Push a tag `vX.Y.Z` (matching the version in `Cargo.toml` and `package.json`). The
Release workflow builds and tests everything and publishes a GitHub release with:

- `pdf2md-web-X.Y.Z-cloudshell.zip`: the Azure Cloud Shell bundle (the one to deploy);
- `pdf2md-web-X.Y.Z.zip`: the App Service app zip on its own;
- `SHA256SUMS.txt`.

GitHub Actions only builds; it never deploys.

## Deployment

Deployment is manual, from Azure Cloud Shell, with the scripts in the bundle:

1. [First deployment](docs/runbooks/01-first-deployment.md) (interim IP-restricted mode)
2. [Entra ID and Easy Auth](docs/runbooks/02-entra-and-easyauth.md)
3. [Update and rollback](docs/runbooks/03-update-and-rollback.md)
4. [Troubleshooting](docs/runbooks/04-troubleshooting.md)
5. [IT admin: Entra app registration](docs/runbooks/it-admin-entra-setup.md)

## Limitations

- **No OCR.** Scanned documents with no text layer cannot be converted; the app tells you so.
- **Images, shapes, and diagrams are dropped.** Only text content reaches the Markdown.
- **Tables are best-effort.** Detection works well for ruled and cleanly aligned tables and can miss or mis-split complex layouts (merged cells, nested tables).
- Heading and list detection is heuristic, based on font size, weight, numbering and layout, so unusual documents may need touch-ups.
- A few PDFs position words with raw offsets instead of spaces; the underlying parser (`pdf_oxide`) can then join them (`1Scope`). See [docs/pdf_oxide-evaluation.md](docs/pdf_oxide-evaluation.md).
- Uploads are limited to 250 MB per PDF by default (`PDF2MD_MAX_UPLOAD_BYTES`).

## Engine provenance

The engine, the fixture generator and the test corpus are copied verbatim from
`Rosca75/pdf-to-markdown` at commit `b055280`. They are not edited here; see
[ENGINE_SOURCE.md](ENGINE_SOURCE.md) for the rule, the procedure to take upstream
changes, and the checksums CI verifies.

## License

[MIT](LICENSE)
