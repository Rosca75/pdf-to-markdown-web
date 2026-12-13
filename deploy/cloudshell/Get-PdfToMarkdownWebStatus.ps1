#Requires -Version 7.2
<#
.SYNOPSIS
    Prints a read-only status report of the pdf-to-markdown-web Web App.

.DESCRIPTION
    Shows the runtime stack, startup command and site configuration, the app
    settings (values of PDF2MD_* and the platform keys set by the deploy script;
    other values are hidden), the main-site IP access restrictions, whether
    App Service authentication (Easy Auth) is enabled, and the /healthz answer.
    The script changes nothing.

.PARAMETER SettingsPath
    Settings file. Default: ~/pdf2md-web.settings.json.

.EXAMPLE
    ./Get-PdfToMarkdownWebStatus.ps1
#>
[CmdletBinding()]
param(
    [string]$SettingsPath = '~/pdf2md-web.settings.json'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/lib/Pdf2MdDeploy.psm1" -Force

$settings = Read-Pdf2MdSettings -Path $SettingsPath
$rg = $settings.resourceGroup
$name = $settings.webAppName
$visibleKeys = @('SCM_DO_BUILD_DURING_DEPLOYMENT', 'ENABLE_ORYX_BUILD', 'WEBSITES_PORT', 'RUST_LOG')

Invoke-Az -Arguments @('account', 'set', '--subscription', $settings.subscriptionId) | Out-Null
$site = Invoke-Az -Arguments @('webapp', 'show', '-g', $rg, '-n', $name)
$config = Invoke-Az -Arguments @('webapp', 'config', 'show', '-g', $rg, '-n', $name)
$appSettings = @(Invoke-Az -Arguments @('webapp', 'config', 'appsettings', 'list', '-g', $rg, '-n', $name))
$restrictions = Invoke-Az -Arguments @('webapp', 'config', 'access-restriction', 'show', '-g', $rg, '-n', $name)
$auth = Invoke-Az -Arguments @('rest', '--method', 'get', '--uri', (Get-ArmUri $settings 'config/authsettingsV2'))
$hostName = [string](Get-Pdf2MdValue $site 'defaultHostName')

Write-Host "Web App:          $name ($rg)"
Write-Host "Host:             https://$hostName/"
Write-Host "State:            $(Get-Pdf2MdValue $site 'state')"
Write-Host "HTTPS only:       $(Get-Pdf2MdValue $site 'httpsOnly')"
Write-Host "Runtime stack:    $(Get-Pdf2MdValue $config 'linuxFxVersion')"
Write-Host "Startup command:  $(Get-Pdf2MdValue $config 'appCommandLine')"
Write-Host "Always on:        $(Get-Pdf2MdValue $config 'alwaysOn')"
Write-Host "Health check:     $(Get-Pdf2MdValue $config 'healthCheckPath')"
Write-Host "Minimum TLS:      $(Get-Pdf2MdValue $config 'minTlsVersion')"
Write-Host "FTPS:             $(Get-Pdf2MdValue $config 'ftpsState')"
Write-Host "Auth mode (file): $($settings.authMode)"

Write-Host ''
Write-Host 'App settings:'
foreach ($s in ($appSettings | Sort-Object -Property name)) {
    $key = [string](Get-Pdf2MdValue $s 'name')
    $value = if ($key.StartsWith('PDF2MD_') -or $key -in $visibleKeys) { [string](Get-Pdf2MdValue $s 'value') } else { '(hidden)' }
    Write-Host "  $key = $value"
}

Write-Host ''
Write-Host 'IP access restrictions (main site):'
$rules = @(Get-AccessRestrictionRule -Restrictions $restrictions)
if ($rules.Count -eq 0) { Write-Host '  (none: the site is reachable from any address)' }
foreach ($r in $rules) {
    Write-Host ('  {0,-22} {1,-6} {2,-20} priority {3}' -f (Get-Pdf2MdValue $r 'name'), (Get-Pdf2MdValue $r 'action'), (Get-Pdf2MdValue $r 'ipAddress'), (Get-Pdf2MdValue $r 'priority'))
}
$interim = @(Get-AccessRestrictionRule -Restrictions $restrictions -InterimOnly)
Write-Host "  Interim pdf2md rules: $($interim.Count)"

Write-Host ''
$enabled = (Get-Pdf2MdValue $auth 'properties.platform.enabled') -eq $true
$required = (Get-Pdf2MdValue $auth 'properties.globalValidation.requireAuthentication') -eq $true
$client = Get-Pdf2MdValue $auth 'properties.identityProviders.azureActiveDirectory.registration.clientId'
Write-Host "Easy Auth enabled:          $enabled"
Write-Host "Authentication required:    $required"
Write-Host "Entra client ID configured: $(if ($client) { $client } else { '(none)' })"

Write-Host ''
Write-Host "GET https://$hostName/healthz"
try {
    $response = Invoke-WebRequest -Uri "https://$hostName/healthz" -Method Get -SkipHttpErrorCheck -MaximumRedirection 0 -TimeoutSec 15
    $code = [int]$response.StatusCode
    if ($code -eq 403) {
        Write-Host '  HTTP 403: Cloud Shell is outside the allowed IP ranges; open the URL in your browser instead.'
    }
    else {
        Write-Host "  HTTP $code $([string]$response.Content)"
    }
}
catch {
    Write-Host "  No answer: $($_.Exception.Message)"
}
