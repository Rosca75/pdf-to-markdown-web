# Runbook 03: update and rollback

Goal: deploy a newer release, and go back to the previous one if needed.

Each release is a self-contained bundle folder in `~` (`~/pdf2md-web-<v>`). Your settings stay in `~/pdf2md-web.settings.json` and are shared by all bundles. Rolling back means running the deploy script from an older bundle folder, so **keep the last 3 bundle folders**.

All commands run in Azure Cloud Shell, PowerShell. `<v>` is the new version, `<previous>` the one to roll back to.

## Update

1. Download `pdf2md-web-<v>-cloudshell.zip` from the GitHub release `v<v>`.

2. Upload it to Cloud Shell (**Manage files**, **Upload**). It lands in `~`.

3. Expand it into its own folder:

   ```powershell
   Expand-Archive ~/pdf2md-web-<v>-cloudshell.zip -DestinationPath ~/pdf2md-web-<v>
   ```

4. Read the release notes on GitHub for any new setting. Compare the example with your file if needed:

   ```powershell
   Get-Content ~/pdf2md-web-<v>/scripts/pdf2md-web.settings.example.json
   code ~/pdf2md-web.settings.json
   ```

5. Deploy:

   ```powershell
   cd ~/pdf2md-web-<v>/scripts
   ./Deploy-PdfToMarkdownWeb.ps1
   ```

   The script uses the auth mode from your settings file and refuses to deploy if the matching protection (IP rules or Easy Auth) is missing. It waits for `/healthz` to report `<v>`.

6. Check in the browser: open `https://<host>/`, convert a test PDF. The version is shown by `https://<host>/healthz`.

7. Clean up: keep the last 3 bundle folders and delete older ones and the uploaded zips:

   ```powershell
   Get-ChildItem ~ -Directory -Filter 'pdf2md-web-*' | Sort-Object LastWriteTime -Descending
   Remove-Item -Recurse -Force ~/pdf2md-web-<oldest>
   Remove-Item ~/pdf2md-web-*-cloudshell.zip
   ```

## Rollback

1. List the bundle folders you still have:

   ```powershell
   Get-ChildItem ~ -Directory -Filter 'pdf2md-web-*'
   ```

2. Deploy the previous one:

   ```powershell
   cd ~/pdf2md-web-<previous>/scripts
   ./Deploy-PdfToMarkdownWeb.ps1
   ```

   The previous app zip replaces the current one (`--clean true`) and the app restarts.

3. Check that `https://<host>/healthz` reports `<previous>`.

4. If the previous bundle folder was deleted, download `pdf2md-web-<previous>-cloudshell.zip` again from its GitHub release and follow the update steps 2, 3 and 5.

## Changing a limit or the auth mode without a new release

Edit `~/pdf2md-web.settings.json` (for example `limits.maxUploadBytes`), then re-run the deploy script from the current bundle folder:

```powershell
code ~/pdf2md-web.settings.json
cd ~/pdf2md-web-<v>/scripts
./Deploy-PdfToMarkdownWeb.ps1
```

Changing the allowed IP ranges: `./Set-InterimIpRestriction.ps1 -Cidr <cidr>, <cidr>` (no redeploy needed). Switching to sign-in: [02-entra-and-easyauth.md](02-entra-and-easyauth.md).
