# Runbook 04: troubleshooting

All commands run in Azure Cloud Shell, PowerShell. Replace `<rg>` and `<app>` with `resourceGroup` and `webAppName` from `~/pdf2md-web.settings.json`, and `<host>` with the app's host name (`<app>.azurewebsites.net` or as shown by the status script).

## First checks

1. Status report (read-only: runtime stack, startup command, app settings, IP rules, Easy Auth, `/healthz`):

   ```powershell
   cd ~/pdf2md-web-<v>/scripts
   ./Get-PdfToMarkdownWebStatus.ps1
   ```

2. Turn on container logging to the file system (once):

   ```powershell
   az webapp log config -g <rg> -n <app> --docker-container-logging filesystem
   ```

3. Follow the live log (Ctrl+C to stop):

   ```powershell
   az webapp log tail -g <rg> -n <app>
   ```

   The app writes one JSON line per request (`"message":"response"`, with `status` and `request_id`) and one per conversion (`"message":"conversion"`, with `outcome`). A healthy start shows a `"message":"startup"` line with the version, auth mode and limits. A line `pdf2md-web: invalid configuration: …` names the app setting that is wrong; fix it in the settings file and redeploy.

4. Restart the app if a setting changed outside the scripts:

   ```powershell
   az webapp restart -g <rg> -n <app>
   ```

## Symptom table

| Symptom | Likely cause | Fix |
|---|---|---|
| The site shows the default App Service Python page | The startup command is not set, or the deploy did not finish | Re-run `./Deploy-PdfToMarkdownWeb.ps1`. Check that the status report shows `Startup command: bash /home/site/wwwroot/startup.sh`. See F3 below. |
| 403 "Forbidden" / "Ip Forbidden" | Your IP is not in the allowed ranges (interim mode, or `-KeepInterimIpRestriction`) | Use an allowed network, or add your range: `./Set-InterimIpRestriction.ps1 -Cidr 203.0.113.0/24, <your IP>/32` |
| 401, or a sign-in loop | Session cookie blocked or stale, or Easy Auth misconfigured | Try a private window; allow cookies for `<host>`; sign out at `https://<host>/.auth/logout`. Check that the status report shows Easy Auth enabled, authentication required and the right client ID. Re-run `./Enable-EasyAuth.ps1`. |
| Error "Sign-in is not configured on this server yet." (503 `auth_not_configured`) | Auth mode is `easyauth` but Easy Auth is off, or the app has not restarted since it was turned on | Run `./Enable-EasyAuth.ps1`, then `az webapp restart -g <rg> -n <app>`. See F6 below. |
| AADSTS50105 | Your account is not assigned to the enterprise application | IT (or an owner of the enterprise application) adds you or your group under Users and groups |
| AADSTS65001, or "Need admin approval" | Consent for `User.Read` is missing and user consent is restricted | IT grants admin consent ([it-admin-entra-setup.md](it-admin-entra-setup.md), section 3) |
| AADSTS700054 | ID token issuance is not enabled on the app registration | IT enables **ID tokens** under Authentication on the app registration, or run `az ad app update --id <client ID> --enable-id-token-issuance true` |
| Uploads fail above a certain size ("The upload was interrupted.") | The App Service front end cut a long upload (see F5) | Lower `limits.maxUploadBytes` in the settings file and redeploy |
| Progress arrives only at the end, all at once | A proxy between the browser and Azure buffers the stream (see F4) | Nothing to fix; the result still arrives |
| "The server is busy converting other files." | All conversion slots and the queue are in use for a long time | Wait; if frequent, raise `limits.maxQueued` or `limits.maxConcurrent` carefully (the B3 plan has 4 vCPUs shared with other apps) and redeploy |
| "Converting this PDF took longer than N minutes and was stopped." | The PDF is very large or complex | Split the PDF; or raise `limits.convertTimeoutSecs` and redeploy |
| Deploy script: "The Web App must be a Linux Web App with the Python runtime stack" | The Web App uses another stack | Change the stack to Python 3.12 in the portal (Configuration, General settings) or create a new Web App ([01-first-deployment.md](01-first-deployment.md)) |
| Deploy script: "Refusing to deploy with authMode 'none'" | No `pdf2md-interim-*` Allow rule exists | `./Set-InterimIpRestriction.ps1` |
| Deploy script: "Refusing to deploy with authMode 'easyauth'" | Easy Auth is not enabled with authentication required | `./Enable-EasyAuth.ps1` |
| Deploy script: "Checksum mismatch" | The bundle is incomplete or altered | Download and expand the bundle again |
| Deploy script: "Version mismatch ... the site still reports" | The new package did not start; the old one is still running | Follow the log tail; check the startup command; re-run the deploy |

## F3: the app does not start or shows the default Python page

`startup.sh` copies the binary from `/home/site/wwwroot` to `/tmp` and runs it from there, because `/home` cannot execute files. If the app still does not start:

1. Run `./Get-PdfToMarkdownWebStatus.ps1`. Check `Runtime stack: PYTHON|3.12`, `Startup command: bash /home/site/wwwroot/startup.sh`, `WEBSITES_PORT = 8000`, `SCM_DO_BUILD_DURING_DEPLOYMENT = false`, `ENABLE_ORYX_BUILD = false`.
2. Run `az webapp log tail -g <rg> -n <app>` and restart the app in another tab (`az webapp restart -g <rg> -n <app>`). Look for `startup.sh` errors, `invalid configuration`, or the `startup` line.
3. Re-run `./Deploy-PdfToMarkdownWeb.ps1`. It sets the startup command and settings again.

## F4: a corporate proxy buffers the stream

Conversion progress is streamed on the upload request as NDJSON. Some proxies hold the response until it is complete. The file then jumps from "uploading" to "done". The conversion still works; no change is needed.

## F5: large uploads fail

The App Service front end can end a request that sends no response bytes for about 230 seconds. A very large file on a slow connection can hit this during the upload. The browser shows "The upload was interrupted." for large files only.

Fix: lower the upload cap, for example to 100 MB (104857600 bytes), then redeploy:

```powershell
code ~/pdf2md-web.settings.json      # set "maxUploadBytes": 104857600
cd ~/pdf2md-web-<v>/scripts
./Deploy-PdfToMarkdownWeb.ps1
```

Users then see "This PDF is larger than the 100 MB upload limit." before uploading.

## F6: `auth_not_configured` after Enable-EasyAuth.ps1

The server trusts sign-in headers only when App Service sets `WEBSITE_AUTH_ENABLED=True`, which it does when Easy Auth is on. This check is deliberate and must not be weakened.

1. Restart the app:

   ```powershell
   az webapp restart -g <rg> -n <app>
   ```

2. Check that Easy Auth is enabled with authentication required: `./Get-PdfToMarkdownWebStatus.ps1`.
3. Check the environment the app sees: open Kudu at `https://<app>.scm.azurewebsites.net` (portal: Web App, **Advanced Tools**, **Go**), then **Environment**, and look for `WEBSITE_AUTH_ENABLED`. It must be `True`.
4. If it is missing, re-run `./Enable-EasyAuth.ps1`, then restart again.

## Still stuck

Collect the output of `./Get-PdfToMarkdownWebStatus.ps1` and the log lines around the failure (with their `request_id`). Logs contain no file names, passwords or document content, so they are safe to share with the maintainer.
