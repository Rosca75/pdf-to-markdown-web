# Changelog

## 1.0.0 (2026-12-13)

First web release, migrated from the PDF2MD desktop app (`Rosca75/pdf-to-markdown` at `b055280`).

- Azure App Service Web App (Linux, Python stack as base image) running one static Rust binary, `pdf2md-web`, that serves the UI and the API.
- Sign-in with Microsoft Entra ID through App Service Easy Auth, assigned users and groups only; an interim IP-restricted mode until the Entra app registration exists.
- Stateless streaming conversion: `POST /api/convert` takes one PDF and streams NDJSON progress and the Markdown back. Nothing is stored server-side.
- Admission control: 2 conversions at once, 32 waiting, 4 in flight per user, 5-minute timeout, 250 MB per PDF (all configurable).
- The desktop UI ported to the browser: file input and HTML5 drag and drop, upload progress, browser downloads (`.md` or one ZIP with collision-safe names), signed-in user badge.
- Engine, fixtures and corpus vendored verbatim, with checksums verified in CI.
- Release bundle for Azure Cloud Shell with PowerShell scripts for deployment, IP restrictions, Entra registration (with an IT request document when rights are missing) and Easy Auth.
