#Requires -Version 7.2
<#
.SYNOPSIS
    Turns on App Service authentication (Easy Auth) with Entra ID sign-in.

.DESCRIPTION
    Uses the Directory (tenant) ID and Application (client) ID from the parameters
    (for example IT's answer to the request document) or from the settings file.
    Both are validated as GUIDs and saved in the settings file. Then the script:
      1. writes config/authsettingsV2 (ID-token flow, no client secret,
         /healthz excluded, unauthenticated requests redirected to sign-in);
      2. sets the app setting PDF2MD_AUTH_MODE=easyauth and authMode = easyauth
         in the settings file;
      3. removes the pdf2md-interim-* IP rules (unless -KeepInterimIpRestriction);
      4. restarts the app;
      5. checks, for up to 3 minutes, that /healthz answers 200 and that /
         redirects to the Entra sign-in page.

.PARAMETER SettingsPath
    Settings file. Default: ~/pdf2md-web.settings.json.

.PARAMETER TenantId
    Directory (tenant) ID. Default: entra.tenantId from the settings file.

.PARAMETER ClientId
    Application (client) ID. Default: entra.clientId from the settings file.

.PARAMETER KeepInterimIpRestriction
    Keep the pdf2md-interim-* IP rules in addition to sign-in.

.EXAMPLE
    ./Enable-EasyAuth.ps1

.EXAMPLE
    ./Enable-EasyAuth.ps1 -TenantId 00000000-0000-0000-0000-000000000000 -ClientId 00000000-0000-0000-0000-000000000000
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$SettingsPath = '~/pdf2md-web.settings.json',
    [string]$TenantId,
    [string]$ClientId,
    [switch]$KeepInterimIpRestriction
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/lib/Pdf2MdDeploy.psm1" -Force

$settings = Read-Pdf2MdSettings -Path $SettingsPath
$rg = $settings.resourceGroup
$name = $settings.webAppName

if (-not $TenantId) { $TenantId = [string]$settings.entra.tenantId }
if (-not $ClientId) { $ClientId = [string]$settings.entra.clientId }
$zeroGuid = '00000000-0000-0000-0000-000000000000'
foreach ($pair in @(@('TenantId', $TenantId), @('ClientId', $ClientId))) {
    if (-not (Test-Pdf2MdGuid $pair[1]) -or $pair[1] -eq $zeroGuid) {
        throw "$($pair[0]) must be a real GUID (got '$($pair[1])'). Pass -$($pair[0]) or run Register-EntraApp.ps1 first."
    }
}
$settings.entra.tenantId = $TenantId
$settings.entra.clientId = $ClientId
if ($PSCmdlet.ShouldProcess($SettingsPath, 'Save tenantId and clientId')) {
    Save-Pdf2MdSettings -Settings $settings -Path $SettingsPath -Confirm:$false
}

Invoke-Az -Arguments @('account', 'set', '--subscription', $settings.subscriptionId) | Out-Null
$site = Invoke-Az -Arguments @('webapp', 'show', '-g', $rg, '-n', $name)
$hostName = [string](Get-Pdf2MdValue $site 'defaultHostName')
if (-not $hostName) { throw "Could not read the default host name of Web App '$name'." }

$changed = $true

# 1. Easy Auth configuration.
if ($PSCmdlet.ShouldProcess($name, 'Enable App Service authentication (Entra ID)')) {
    $bodyFile = Write-JsonTempFile (New-AuthSettingsV2Body -TenantId $TenantId -ClientId $ClientId)
    try {
        Invoke-Az -Arguments @('rest', '--method', 'put', '--uri', (Get-ArmUri $settings 'config/authsettingsV2'), '--body', "@$bodyFile") | Out-Null
    }
    finally {
        Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue
    }
}
else {
    $changed = $false
}

# 2. Auth mode.
if ($PSCmdlet.ShouldProcess($name, 'Set app setting PDF2MD_AUTH_MODE=easyauth')) {
    Invoke-Az -Arguments @('webapp', 'config', 'appsettings', 'set', '-g', $rg, '-n', $name, '--settings', 'PDF2MD_AUTH_MODE=easyauth') | Out-Null
}
$settings.authMode = 'easyauth'
if ($PSCmdlet.ShouldProcess($SettingsPath, 'Save authMode = easyauth')) {
    Save-Pdf2MdSettings -Settings $settings -Path $SettingsPath -Confirm:$false
}

# 3. Interim IP rules.
if (-not $KeepInterimIpRestriction) {
    $current = Invoke-Az -Arguments @('webapp', 'config', 'access-restriction', 'show', '-g', $rg, '-n', $name)
    $names = @(Get-AccessRestrictionRule -Restrictions $current -InterimOnly | ForEach-Object { [string]$_.name } | Sort-Object -Unique)
    foreach ($ruleName in $names) {
        if ($PSCmdlet.ShouldProcess("$name rule $ruleName", 'Remove access restriction')) {
            Invoke-Az -Arguments @('webapp', 'config', 'access-restriction', 'remove', '-g', $rg, '-n', $name, '--rule-name', $ruleName) | Out-Null
        }
    }
}

# 4. Restart.
if ($PSCmdlet.ShouldProcess($name, 'Restart the Web App')) {
    Invoke-Az -Arguments @('webapp', 'restart', '-g', $rg, '-n', $name) | Out-Null
}
else {
    $changed = $false
}

# 5. Verify.
if ($changed) {
    Write-Host "Checking https://$hostName/ (up to 3 minutes)..."
    $result = Wait-EasyAuthReady -HostName $hostName -TimeoutSeconds 180
    if ($result -eq 'blocked') {
        Write-Host 'Cloud Shell is outside the allowed IP ranges, so the sign-in redirect cannot be checked from here.'
    }
    else {
        Write-Host '/healthz answers 200 and / redirects to the Entra sign-in page.'
    }
}
else {
    Write-Host 'WhatIf: nothing was changed.'
}

Write-Host "Open https://$hostName/ in your browser. If you see AADSTS50105, ask IT to assign you; if you see 'Need admin approval', ask IT to grant admin consent (see the request document)."
