# Runbook 02: Entra ID sign-in (Easy Auth)

Goal: users sign in with their Entra ID account, only assigned users and groups get in, and the IP restriction is removed.

Prerequisite: [01-first-deployment.md](01-first-deployment.md) is done. All commands run in Azure Cloud Shell, PowerShell, from the bundle's scripts folder:

```powershell
cd ~/pdf2md-web-<v>/scripts
```

## Steps

1. Try to register the Entra application with your own rights:

   ```powershell
   ./Register-EntraApp.ps1
   ```

   It runs six steps and prints `[ok]`, `[denied]` or `[skip]` for each:
   1. read the tenant ID;
   2. find or create the single-tenant app registration (`entra.appDisplayName`, default `PDF2MD Web`) with the Web redirect URI `https://<host>/.auth/login/aad/callback`, ID tokens enabled, Microsoft Graph `User.Read` delegated, no secret;
   3. find or create its service principal (enterprise application);
   4. set Assignment required = Yes;
   5. assign the group `entra.assignedGroupName`, or yourself if it is empty;
   6. save `tenantId` and `clientId` in `~/pdf2md-web.settings.json`.

2. Read the exit code:

   ```powershell
   $LASTEXITCODE
   ```

   - `0`: "Entra app ready. Next: Enable-EasyAuth.ps1". Go to step 4.
   - `2`: some steps were denied. The script wrote `~/pdf2md-web-entra-request.md`. Go to step 3. The app stays in IP-restricted mode meanwhile.
   - Any other value: an unexpected error is shown. Fix it (see [04-troubleshooting.md](04-troubleshooting.md)) and run the script again. It is safe to re-run.

3. Only after exit code 2: send the request to IT.
   1. Download the file: Cloud Shell, **Manage files**, **Download**, path `pdf2md-web-entra-request.md`. Or view it:

      ```powershell
      Get-Content ~/pdf2md-web-entra-request.md
      ```

   2. Send it to your Entra administrator. It describes exactly what to configure and lists the steps the script could not perform. The generic version is [it-admin-entra-setup.md](it-admin-entra-setup.md).
   3. Wait for IT to return the **Directory (tenant) ID** and the **Application (client) ID**.

4. Enable Easy Auth. After exit code 0 the IDs are already in the settings file:

   ```powershell
   ./Enable-EasyAuth.ps1
   ```

   With IDs from IT:

   ```powershell
   ./Enable-EasyAuth.ps1 -TenantId <tenant ID> -ClientId <client ID>
   ```

   It saves the IDs, writes the Easy Auth configuration (ID-token flow, no secret, `/healthz` excluded, unauthenticated users redirected to sign-in, 8-hour session cookie), sets `PDF2MD_AUTH_MODE=easyauth`, removes the `pdf2md-interim-*` IP rules, restarts the app, and checks for up to 3 minutes that `/healthz` answers 200 and `/` redirects to the Microsoft sign-in page.

   To keep the IP rules in addition to sign-in:

   ```powershell
   ./Enable-EasyAuth.ps1 -KeepInterimIpRestriction
   ```

5. Redeploy, so the app settings and the deploy safety check match the new mode:

   ```powershell
   ./Deploy-PdfToMarkdownWeb.ps1
   ```

   It refuses to continue if Easy Auth is not enabled with authentication required ("Run Enable-EasyAuth.ps1 first").

6. Check in a browser (a private window is best):
   1. Open `https://<host>/`. You are sent to the Microsoft sign-in page.
   2. Sign in. The PDF2MD page loads and the header shows your name and "Sign out".
   3. Convert a test PDF.
   4. If you see AADSTS50105, you are not assigned: ask IT to assign you. If you see "Need admin approval", ask IT to grant admin consent (section 3 of the request document).

7. Give more people access: in the Entra admin center, **Enterprise applications**, `PDF2MD Web`, **Users and groups**, **Add user/group**. This needs IT, or you if IT made you an owner of the enterprise application. Prefer one group over many individual users.

## Going back to interim mode

Only if sign-in must be switched off (for example a broken Entra configuration):

1. In the Azure portal, Web App, **Authentication**, disable App Service authentication. The scripts never disable it.
2. Restore the IP rules and the `none` mode, then redeploy:

   ```powershell
   ./Set-InterimIpRestriction.ps1
   ./Deploy-PdfToMarkdownWeb.ps1
   ```

To return to sign-in, run steps 4 to 6 again.
