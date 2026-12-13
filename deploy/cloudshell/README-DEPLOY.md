# Deploying PDF2MD Web from Azure Cloud Shell

This bundle deploys `pdf-to-markdown-web` to an **existing** Linux Web App with the
**Python 3.12** runtime stack, on the existing App Service plan. Everything runs in
Azure Cloud Shell (**PowerShell**) with the `az` CLI; nothing is deployed from GitHub.

Bundle layout:

```
pdf2md-web-<v>/
  README-DEPLOY.md
  SHA256SUMS.txt                 sha256 of the app zip
  app/pdf2md-web-<v>.zip         the app (binary, startup.sh, static UI, VERSION)
  scripts/                       the PowerShell scripts, lib/ and templates/
```

Detailed, step-by-step runbooks live in the repository under `docs/runbooks/`:
`01-first-deployment.md`, `02-entra-and-easyauth.md`, `03-update-and-rollback.md`,
`04-troubleshooting.md` and `it-admin-entra-setup.md`.

## 1. Upload and expand

In Cloud Shell (PowerShell), use **Upload** to put `pdf2md-web-<v>-cloudshell.zip` in `~`, then:

```powershell
Expand-Archive ~/pdf2md-web-<v>-cloudshell.zip -DestinationPath ~/pdf2md-web-<v>
cd ~/pdf2md-web-<v>/scripts
```

## 2. Settings (once)

```powershell
Copy-Item ~/pdf2md-web-<v>/scripts/pdf2md-web.settings.example.json ~/pdf2md-web.settings.json
code ~/pdf2md-web.settings.json
```

Set `subscriptionId`, `resourceGroup`, `webAppName` and `allowedCidrs` (the corporate
egress ranges from IT, or your own public IP `/32` for a first test). Keep
`"authMode": "none"` for now. The file lives in `~`, so it survives Cloud Shell
restarts and is reused by later bundles.

## 3. Interim protection: IP restriction

```powershell
./Set-InterimIpRestriction.ps1
```

Only the listed IP ranges can reach the app; it shows "Anonymous" in the header.

## 4. Deploy

```powershell
./Deploy-PdfToMarkdownWeb.ps1
```

The script checks the package checksum, refuses to deploy an unprotected app, sets
the app settings and startup command, zip-deploys, and waits for `/healthz` to report
the new version. Add `-WhatIf` to any script to see what it would change.

## 5. Sign-in with Entra ID

```powershell
./Register-EntraApp.ps1
```

- Exit code 0: the app registration is ready. Continue with `./Enable-EasyAuth.ps1`.
- Exit code 2: you lack the rights for some steps. Send
  `~/pdf2md-web-entra-request.md` to your IT admin. When IT returns the
  Directory (tenant) ID and Application (client) ID:

```powershell
./Enable-EasyAuth.ps1 -TenantId <tenant ID> -ClientId <client ID>
./Deploy-PdfToMarkdownWeb.ps1
```

Then open the site, sign in and check that the header shows your name.

## Status and troubleshooting

```powershell
./Get-PdfToMarkdownWebStatus.ps1
az webapp log tail -g <resource group> -n <web app name>
```

See `docs/runbooks/04-troubleshooting.md` in the repository for the symptom table.
