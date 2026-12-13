#Requires -Version 7.2
<#
.SYNOPSIS
    Registers the Entra ID application used by App Service authentication (Easy Auth).

.DESCRIPTION
    Tries every step with your own rights. Steps that Entra refuses
    (Authorization_RequestDenied, Insufficient privileges, Forbidden) are recorded
    as denied and the steps that depend on them are skipped:
      1. read the tenant ID;
      2. find or create the single-tenant app registration (Web redirect URI
         https://<host>/.auth/login/aad/callback, ID tokens, Microsoft Graph
         User.Read delegated, no secret);
      3. find or create its service principal (enterprise application);
      4. set Assignment required = Yes;
      5. assign the configured group (entra.assignedGroupName) or yourself;
      6. save tenantId and clientId in the settings file.
    Exit code 0: every step succeeded; next, run Enable-EasyAuth.ps1.
    Exit code 2: a step was denied; ~/pdf2md-web-entra-request.md is written for
    your IT admin, and the app stays in IP-restricted mode meanwhile.
    Any other error stops the script (exit code 1).

.PARAMETER SettingsPath
    Settings file. Default: ~/pdf2md-web.settings.json.

.EXAMPLE
    ./Register-EntraApp.ps1

.EXAMPLE
    ./Register-EntraApp.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$SettingsPath = '~/pdf2md-web.settings.json'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/lib/Pdf2MdDeploy.psm1" -Force

$GraphAppId = '00000003-0000-0000-c000-000000000000'
$GraphUserReadScopeId = 'e1fe6dd8-ba31-4d61-89e7-88639da4683d'
$DefaultAppRoleId = '00000000-0000-0000-0000-000000000000'

$settings = Read-Pdf2MdSettings -Path $SettingsPath
$rg = $settings.resourceGroup
$name = $settings.webAppName
$displayName = [string]$settings.entra.appDisplayName
$groupName = [string]$settings.entra.assignedGroupName

Invoke-Az -Arguments @('account', 'set', '--subscription', $settings.subscriptionId) | Out-Null
$site = Invoke-Az -Arguments @('webapp', 'show', '-g', $rg, '-n', $name)
$hostName = [string](Get-Pdf2MdValue $site 'defaultHostName')
if (-not $hostName) { throw "Could not read the default host name of Web App '$name'." }
$redirectUri = "https://$hostName/.auth/login/aad/callback"

$state = @{
    TenantId     = $null
    Upn          = $null
    AppId        = $null
    SpObjectId   = $null
    PrincipalId  = $null
    AppCreated   = $false
}
$results = [System.Collections.Generic.List[object]]::new()

function Invoke-EntraStep {
    param(
        [int]$Number,
        [string]$Title,
        [int[]]$DependsOn = @(),
        [scriptblock]$Action
    )
    $blockers = @($results | Where-Object { $_.Number -in $DependsOn -and $_.Status -ne 'ok' })
    $status = 'ok'
    $detail = ''
    if ($blockers.Count -gt 0) {
        $status = 'skipped'
        $detail = "needs step $(($blockers | ForEach-Object { $_.Number }) -join ', ')"
        Write-Host "[skip]   $Number. $Title ($detail)"
    }
    else {
        try {
            $out = @(& $Action)
            if ($out -contains 'whatif') {
                $status = 'whatif'
                Write-Host "[whatif] $Number. $Title"
            }
            else {
                Write-Host "[ok]     $Number. $Title"
            }
        }
        catch {
            $message = $_.Exception.Message
            if (Test-AzAuthorizationDenied $message) {
                $status = 'denied'
                $detail = $message
                Write-Host "[denied] $Number. $Title"
                Write-Verbose $message
            }
            else {
                throw
            }
        }
    }
    $results.Add([pscustomobject]@{ Number = $Number; Title = $Title; Status = $status; Detail = $detail })
}

$assignee = if ($groupName) { "the group '$groupName'" } else { 'the requester' }

# 1. Tenant.
Invoke-EntraStep -Number 1 -Title 'Read the tenant ID (az account show)' -Action {
    $account = Invoke-Az -Arguments @('account', 'show')
    $state.TenantId = [string](Get-Pdf2MdValue $account 'tenantId')
    $state.Upn = [string](Get-Pdf2MdValue $account 'user.name')
}

# 2. App registration.
$step2Title = "Create the app registration '$displayName' (single tenant, platform Web, redirect URI $redirectUri, ID tokens enabled, Microsoft Graph User.Read delegated, no secret)"
Invoke-EntraStep -Number 2 -Title $step2Title -DependsOn 1 -Action {
    $existing = @()
    $knownClientId = [string]$settings.entra.clientId
    if ($knownClientId) {
        $existing = @(Invoke-Az -Arguments @('ad', 'app', 'show', '--id', $knownClientId))
    }
    else {
        $existing = @(Invoke-Az -Arguments @('ad', 'app', 'list', '--display-name', $displayName))
    }
    if ($existing.Count -gt 1) {
        throw "Several app registrations are named '$displayName'. Put the right Application (client) ID in entra.clientId in the settings file."
    }
    if ($existing.Count -eq 1) {
        $state.AppId = [string]$existing[0].appId
        if ($PSCmdlet.ShouldProcess($displayName, 'Update app registration redirect URI and ID token issuance')) {
            Invoke-Az -Arguments @('ad', 'app', 'update', '--id', $state.AppId, '--web-redirect-uris', $redirectUri, '--enable-id-token-issuance', 'true') | Out-Null
        }
        else {
            'whatif'
        }
        return
    }
    if (-not $PSCmdlet.ShouldProcess($displayName, 'Create app registration')) { return 'whatif' }
    $access = @(
        [ordered]@{
            resourceAppId  = $GraphAppId
            resourceAccess = @([ordered]@{ id = $GraphUserReadScopeId; type = 'Scope' })
        }
    )
    $file = Write-JsonTempFile -InputObject $access
    try {
        $app = Invoke-Az -Arguments @(
            'ad', 'app', 'create', '--display-name', $displayName, '--sign-in-audience', 'AzureADMyOrg',
            '--web-redirect-uris', $redirectUri, '--enable-id-token-issuance', 'true',
            '--required-resource-accesses', "@$file")
    }
    finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
    $state.AppId = [string](Get-Pdf2MdValue $app 'appId')
    $state.AppCreated = $true
}

# 3. Service principal.
Invoke-EntraStep -Number 3 -Title 'Create the enterprise application (service principal) for the app registration' -DependsOn 2 -Action {
    $sp = $null
    try {
        $sp = Invoke-Az -Arguments @('ad', 'sp', 'show', '--id', $state.AppId)
    }
    catch {
        if (Test-AzAuthorizationDenied $_.Exception.Message) { throw }
        $sp = $null
    }
    if ($null -eq $sp) {
        if (-not $PSCmdlet.ShouldProcess($state.AppId, 'Create service principal')) { return 'whatif' }
        $sp = Invoke-Az -Arguments @('ad', 'sp', 'create', '--id', $state.AppId)
    }
    $state.SpObjectId = [string](Get-Pdf2MdValue $sp 'id')
}

# 4. Assignment required.
Invoke-EntraStep -Number 4 -Title 'Set Assignment required = Yes on the enterprise application' -DependsOn 3 -Action {
    if (-not $PSCmdlet.ShouldProcess($state.AppId, 'Set appRoleAssignmentRequired=true')) { return 'whatif' }
    Invoke-Az -Arguments @('ad', 'sp', 'update', '--id', $state.AppId, '--set', 'appRoleAssignmentRequired=true') | Out-Null
}

# 5. Assignment.
Invoke-EntraStep -Number 5 -Title "Assign $assignee to the enterprise application (default access)" -DependsOn 3 -Action {
    if ($groupName) {
        $principal = Invoke-Az -Arguments @('ad', 'group', 'show', '--group', $groupName)
    }
    else {
        $principal = Invoke-Az -Arguments @('ad', 'signed-in-user', 'show')
    }
    $state.PrincipalId = [string](Get-Pdf2MdValue $principal 'id')
    if (-not $PSCmdlet.ShouldProcess($state.PrincipalId, 'Assign to the enterprise application')) { return 'whatif' }
    $body = [ordered]@{ principalId = $state.PrincipalId; resourceId = $state.SpObjectId; appRoleId = $DefaultAppRoleId }
    $file = Write-JsonTempFile -InputObject $body
    try {
        Invoke-Az -Arguments @(
            'rest', '--method', 'post',
            '--uri', "https://graph.microsoft.com/v1.0/servicePrincipals/$($state.SpObjectId)/appRoleAssignedTo",
            '--body', "@$file") | Out-Null
    }
    catch {
        if ($_.Exception.Message -notmatch 'already exists') { throw }
        Write-Host '         (the assignment already exists)'
    }
    finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}

# 6. Save what is known.
$settingsChanged = $false
if ($state.TenantId) { $settings.entra.tenantId = $state.TenantId; $settingsChanged = $true }
if ($state.AppId) { $settings.entra.clientId = $state.AppId; $settingsChanged = $true }
if ($settingsChanged -and $PSCmdlet.ShouldProcess($SettingsPath, 'Save tenantId and clientId')) {
    Save-Pdf2MdSettings -Settings $settings -Path $SettingsPath -Confirm:$false
    Write-Host "[ok]     6. Save tenantId and clientId in $SettingsPath"
}

$denied = @($results | Where-Object { $_.Status -eq 'denied' })
if ($denied.Count -gt 0) {
    $todo = [System.Collections.Generic.List[string]]::new()
    foreach ($r in $results) {
        if ($r.Status -eq 'denied') { $todo.Add("Step $($r.Number): $($r.Title) (denied to the requester)") }
        elseif ($r.Status -eq 'skipped') { $todo.Add("Step $($r.Number): $($r.Title) (not attempted: depends on a denied step)") }
    }
    if ($state.AppId -and $todo.Count -gt 0) {
        $todo[0] += " (the app registration already exists with Application (client) ID $($state.AppId): complete the remaining steps on it instead of creating a new one)"
    }
    $requester = if ($state.Upn) { $state.Upn } else { '(the requester)' }
    $groupOrUser = if ($groupName) { "the group '$groupName'" } else { "the user $requester" }
    $outPath = Join-Path $HOME 'pdf2md-web-entra-request.md'
    $doc = New-EntraRequestDocument -Values @{
        HOST          = $hostName
        GROUP_OR_USER = $groupOrUser
        REQUESTER_UPN = $requester
    } -FailedSteps $todo.ToArray() -TemplatePath (Join-Path $PSScriptRoot 'templates/entra-request.md.tmpl') -OutPath $outPath -Confirm:$false
    Write-Host ''
    Write-Host "Request document: $doc"
    Write-Host 'Send this file to your IT admin; the app stays in IP-restricted mode meanwhile'
    exit 2
}

if (@($results | Where-Object { $_.Status -ne 'ok' }).Count -gt 0) {
    Write-Host 'WhatIf: no changes were made.'
    exit 0
}

Write-Host 'Entra app ready. Next: Enable-EasyAuth.ps1'
exit 0
