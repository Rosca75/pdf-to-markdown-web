# CLAUDE.md

Guidance for agents working in this repository.

## Rules

- **The engine is vendored verbatim.** Never edit `crates/pdf2md-engine/`, `crates/pdf-fixtures/` or `tests/corpus/`. CI checks them against the SHA-256 list in `ENGINE_SOURCE.md`. If the engine seems to need a change, record it in `docs/engine-followups.md` and work around it in `crates/pdf2md-web`. To take upstream changes, re-copy from a newer pinned commit of `Rosca75/pdf-to-markdown` and regenerate the checksum list.
- **The UI must not change** except via an explicit decision recorded in `docs/decisions.md`. The intended differences from the desktop UI are listed there (section "UI differences").
- **The server stores nothing.** No disk writes, no database, no session state. Never add persistence without a decision in `docs/decisions.md`.
- **Auth fails closed.** In `easyauth` mode, never trust `X-MS-CLIENT-PRINCIPAL*` headers unless `WEBSITE_AUTH_ENABLED` is `true`; without it every path except `/healthz` answers 503 `auth_not_configured`. In `none` mode the headers are ignored entirely.
- **Logs never contain file names, passwords or document content.** `pdf_oxide`/`office_oxide` logs stay forced off (`log_filter` in `crates/pdf2md-web/src/lib.rs`); `tests/log_hygiene.rs` enforces it.
- No secrets or real tenant/client/subscription IDs in the repo. Placeholders only (`00000000-0000-0000-0000-000000000000`, RFC 5737 CIDRs such as `203.0.113.0/24`).
- New dependencies must be MIT, Apache-2.0, BSD or ISC, and get a line in `docs/decisions.md`. Use `cargo build`, never `cargo update`.

## Layout

| Path | What |
|---|---|
| `crates/pdf2md-web/` | Server: `config` (env vars), `auth` (Easy Auth headers), `limits` (admission), `converter` (engine seam), `convert` (NDJSON stream), `static_files`, `security` (headers), `health`, `me` |
| `crates/pdf2md-engine/`, `crates/pdf-fixtures/`, `tests/corpus/` | Vendored engine, fixture generator, corpus (do not edit) |
| `src/` | UI: pure store `state.ts`, views `view/*`, network `api.ts` (only module doing I/O), wiring `app.ts`, `ndjson.ts`, `download.ts`, `format.ts` |
| `e2e/` | Playwright specs, run against the packaged app in both auth modes |
| `scripts/` | `package.sh` (app zip + Cloud Shell bundle), `smoke.sh`, `e2e-server.sh` |
| `deploy/app/startup.sh` | App Service startup command |
| `deploy/cloudshell/` | PowerShell deployment scripts and module; tests in `deploy/tests/` |
| `docs/` | Architecture, API, decisions, security, runbooks |

## Commands

```bash
cargo fmt --all --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace --profile ci
npm ci && npm test && npm run build
bash scripts/package.sh 1.0.0 && bash scripts/smoke.sh out/pdf2md-web-1.0.0.zip
PW_CHROMIUM_PATH=/opt/pw-browsers/chromium npm run e2e   # needs the package from the line above
```

Run locally: `npm run build`, then `PDF2MD_AUTH_MODE=none PDF2MD_STATIC_DIR=dist cargo run -p pdf2md-web` (port 8000); `npm run dev` (port 5173) proxies to it.

Azure scripts: `Invoke-ScriptAnalyzer -Path deploy -Recurse -Settings deploy/PSScriptAnalyzerSettings.psd1` (no Error or Warning allowed) and `Invoke-Pester -Path deploy/tests`. They mock `Invoke-Az`; never run `az` against a real subscription from an agent session.
