# Runbook 01: first deployment

Goal: PDF2MD Web running on the existing Web App, reachable only from allowed IP ranges, without sign-in ("interim mode"). Sign-in is added in [02-entra-and-easyauth.md](02-entra-and-easyauth.md).

All commands run in **Azure Cloud Shell, PowerShell**. Replace `<v>` with the release version (for example `1.0.0`). Any script accepts `-WhatIf` to show what it would change without changing it.

## Prerequisites

- A Web App that is **Linux**, publish type **Code**, runtime stack **Python 3.12**, on the existing B3 App Service plan.
  If it does not exist yet: Azure portal, **Create**, **Web App**: Publish: **Code**; Runtime stack: **Python 3.12**; Operating System: **Linux**; Pricing plan: the existing B3 plan. Leave everything else at its default.
- Contributor rights on the Web App (or its resource group).
- The IP ranges that may reach the app: the corporate egress CIDRs from IT, or your own public IP as `/32` for a first test.

## Steps

1. Download the release asset `pdf2md-web-<v>-cloudshell.zip` from the GitHub release page (Releases, `v<v>`). Optionally check it on your machine against `SHA256SUMS.txt` from the same release.

2. Open Azure Cloud Shell and select **PowerShell**. Use **Manage files**, **Upload** to upload `pdf2md-web-<v>-cloudshell.zip`. It lands in `~`.

3. Expand the bundle:

   ```powershell
   Expand-Archive ~/pdf2md-web-<v>-cloudshell.zip -DestinationPath ~/pdf2md-web-<v>
   ```

4. Create your settings file (once; later bundles reuse it):

   ```powershell
   Copy-Item ~/pdf2md-web-<v>/scripts/pdf2md-web.settings.example.json ~/pdf2md-web.settings.json
   code ~/pdf2md-web.settings.json
   ```

   Set:
   - `subscriptionId`: the subscription GUID (`az account show --query id -o tsv`).
   - `resourceGroup`: the Web App's resource group.
   - `webAppName`: the Web App name.
   - `allowedCidrs`: the allowed ranges, for example `["203.0.113.0/24"]`.
   - Keep `"authMode": "none"`. Leave `entra.tenantId` and `entra.clientId` empty. Set `entra.assignedGroupName` if a group should get access later (else you are assigned).
   - `limits`: keep the defaults unless you have a reason (see [api.md](../api.md#7-configuration)).

   Save with Ctrl+S and close with Ctrl+Q.

5. Go to the scripts folder:

   ```powershell
   cd ~/pdf2md-web-<v>/scripts
   ```

6. Restrict the app to the allowed ranges:

   ```powershell
   ./Set-InterimIpRestriction.ps1
   ```

   It replaces any `pdf2md-interim-*` rules with one Allow rule per CIDR (`pdf2md-interim-01` at priority 101, and so on) and sets `PDF2MD_AUTH_MODE=none`. To use other ranges without editing the file (this also updates the file):

   ```powershell
   ./Set-InterimIpRestriction.ps1 -Cidr 203.0.113.0/24, 198.51.100.7/32
   ```

7. Deploy:

   ```powershell
   ./Deploy-PdfToMarkdownWeb.ps1
   ```

   The script verifies the package checksum, checks that the Web App uses the Python stack, refuses to deploy an unprotected app, sets the app settings, the startup command (`bash /home/site/wwwroot/startup.sh`), Always On, HTTP/2, TLS 1.2 minimum, FTPS disabled, the health check path `/healthz` and HTTPS only, zip-deploys, then waits up to 5 minutes for `/healthz` to report the new version.

   If Cloud Shell is outside the allowed ranges, it prints: "Deployed. Cloud Shell is outside the allowed IP ranges, so open https://<host>/healthz in your browser and check that version is <v>." That is expected.

8. Verify in a browser on an allowed network:
   1. Open `https://<host>/healthz`. It shows `{"status":"ok","version":"<v>",...}`.
   2. Open `https://<host>/`. The PDF2MD page loads and the header shows "Anonymous".
   3. Add a small PDF. It converts and the preview shows Markdown.
   4. From a network outside the allowed ranges (for example a phone on mobile data), the site answers 403.

9. Check the configuration at any time (read-only):

   ```powershell
   ./Get-PdfToMarkdownWebStatus.ps1
   ```

Next: [02-entra-and-easyauth.md](02-entra-and-easyauth.md). If something fails: [04-troubleshooting.md](04-troubleshooting.md).
