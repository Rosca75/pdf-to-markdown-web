# IT admin: Entra ID setup for PDF2MD Web

Audience: an Entra ID administrator. This is the generic version of the request document that `Register-EntraApp.ps1` writes to `~/pdf2md-web-entra-request.md` when the requester lacks the rights for some steps (template: `deploy/cloudshell/templates/entra-request.md.tmpl`). The generated document has the placeholders below filled in and lists the exact steps still to do.

## Placeholders

| Placeholder | Meaning | Example |
|---|---|---|
| `{{HOST}}` | Default host name of the Web App | `app-pdf2md-web-example.azurewebsites.net` |
| `{{GROUP_OR_USER}}` | Who gets access: the group `entra.assignedGroupName` from the requester's settings, else the requester | `the group 'PDF2MD Users'` |
| `{{REQUESTER_UPN}}` | The requester's sign-in name, from `az account show` | `test.user@example.com` |
| `{{DENIED_STEPS}}` | Checklist of the script steps that were denied, or skipped because they depend on a denied step | `- [ ] **To do by IT:** Step 2: Create the app registration ...` |
| `{{DATE}}` | Date the document was written (`yyyy-MM-dd`) | `2026-01-31` |

## Purpose

PDF2MD Web is an internal tool that converts PDF files to Markdown in the browser. It runs on Azure App Service, and App Service authentication (Easy Auth) signs users in with Entra ID. The registration is used for **sign-in only**:

- no API permissions beyond Microsoft Graph **User.Read** (delegated);
- **no client secret** and **no certificate**: Easy Auth uses the OpenID Connect ID-token flow, so there is nothing to rotate or leak;
- only users and groups assigned to the enterprise application can sign in.

Until the setup is complete, the app is reachable only from the IP ranges allowed on the Web App, without sign-in.

## 1. App registration (exact values)

| Setting | Value |
|---|---|
| Name | `PDF2MD Web` |
| Supported account types | Accounts in this organizational directory only (single tenant) |
| Platform | **Web** |
| Redirect URI | `https://{{HOST}}/.auth/login/aad/callback` |
| Implicit grant and hybrid flows | **ID tokens**: enabled (access tokens: not needed) |
| API permissions | Microsoft Graph, `User.Read`, delegated |
| Certificates and secrets | none (no client secret, no certificate) |

## 2. Enterprise application

- Properties: **Assignment required? = Yes**.
- Users and groups: assign **{{GROUP_OR_USER}}** (default access).

## 3. Consent

If user consent is restricted in the tenant, grant **admin consent** for Microsoft Graph `User.Read` on the app registration (API permissions, then "Grant admin consent").

## 4. Ownership (optional)

Make **{{REQUESTER_UPN}}** an owner of the app registration and of the enterprise application, so that user and group assignments can be managed without IT.

## 5. Equivalent az commands

These match what `Register-EntraApp.ps1` runs. An administrator can run them in Azure Cloud Shell (Bash). Replace `{{HOST}}` and the group name.

```bash
# Microsoft Graph (00000003-...) User.Read delegated scope (e1fe6dd8-...)
cat > graph-user-read.json <<'EOF'
[{"resourceAppId":"00000003-0000-0000-c000-000000000000","resourceAccess":[{"id":"e1fe6dd8-ba31-4d61-89e7-88639da4683d","type":"Scope"}]}]
EOF

# 1. Tenant
TENANT_ID=$(az account show --query tenantId -o tsv)

# 2. App registration (if it already exists, see the note below)
APP_ID=$(az ad app create --display-name "PDF2MD Web" --sign-in-audience AzureADMyOrg \
  --web-redirect-uris "https://{{HOST}}/.auth/login/aad/callback" \
  --enable-id-token-issuance true \
  --required-resource-accesses @graph-user-read.json --query appId -o tsv)

# 3. Service principal (enterprise application)
SP_ID=$(az ad sp create --id "$APP_ID" --query id -o tsv)

# 4. Assignment required = Yes
az ad sp update --id "$APP_ID" --set appRoleAssignmentRequired=true

# 5. Assign a group (for a user: az ad user show --id <upn> --query id -o tsv)
PRINCIPAL_ID=$(az ad group show --group "<group name>" --query id -o tsv)
cat > assignment.json <<EOF
{"principalId":"$PRINCIPAL_ID","resourceId":"$SP_ID","appRoleId":"00000000-0000-0000-0000-000000000000"}
EOF
az rest --method post \
  --uri "https://graph.microsoft.com/v1.0/servicePrincipals/$SP_ID/appRoleAssignedTo" \
  --body @assignment.json

# Admin consent for User.Read (only if user consent is restricted)
az ad app permission admin-consent --id "$APP_ID"

# Values to send back
echo "Directory (tenant) ID:      $TENANT_ID"
echo "Application (client) ID:    $APP_ID"
```

Notes:

- `appRoleId` `00000000-0000-0000-0000-000000000000` is the built-in "Default Access" role.
- If the app registration already exists (the request document then names its Application (client) ID), do not create a second one. Update it instead and continue from step 3:

  ```bash
  az ad app update --id "<client ID>" \
    --web-redirect-uris "https://{{HOST}}/.auth/login/aad/callback" \
    --enable-id-token-issuance true
  ```

  If the service principal also exists, get its object ID with `az ad sp show --id "<client ID>" --query id -o tsv`.
- An "already exists" answer to the assignment call means the assignment is already in place.
- Owners (step 4 of the previous section) can be added with `az ad app owner add --id "$APP_ID" --owner-object-id <user object ID>`; enterprise application owners are added in the Entra admin center (Enterprise applications, the app, Owners).

## 6. What to send back

Reply to {{REQUESTER_UPN}} with:

- **Directory (tenant) ID**
- **Application (client) ID**

These are identifiers, not secrets. The requester then runs:

```powershell
./Enable-EasyAuth.ps1 -TenantId <tenant ID> -ClientId <client ID>
./Deploy-PdfToMarkdownWeb.ps1
```

See [02-entra-and-easyauth.md](02-entra-and-easyauth.md).

## 7. Steps the script could not perform

In the generated document, `{{DENIED_STEPS}}` is replaced by one checklist line per denied or skipped step, for example:

- [ ] **To do by IT:** Step 2: Create the app registration 'PDF2MD Web' (single tenant, platform Web, redirect URI https://{{HOST}}/.auth/login/aad/callback, ID tokens enabled, Microsoft Graph User.Read delegated, no secret) (denied to the requester)
- [ ] **To do by IT:** Step 3: Create the enterprise application (service principal) for the app registration (not attempted: depends on a denied step)
- [ ] **To do by IT:** Step 4: Set Assignment required = Yes on the enterprise application (not attempted: depends on a denied step)
- [ ] **To do by IT:** Step 5: Assign the group '<group name>' to the enterprise application (default access) (not attempted: depends on a denied step)

It is always followed by:

- [ ] Grant admin consent for Microsoft Graph `User.Read` (if user consent is restricted)
- [ ] Optional: make {{REQUESTER_UPN}} an owner of the app registration and the enterprise application
- [ ] Send back the Directory (tenant) ID and the Application (client) ID

For the security design (what is logged, what is stored, hardening suggestions), see [../security.md](../security.md).
