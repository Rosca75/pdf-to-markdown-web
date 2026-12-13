#Requires -Version 7.2
<#
.SYNOPSIS
    Deploys the pdf-to-markdown-web app zip to the existing Linux Python Web App.

.DESCRIPTION
    Run from Azure Cloud Shell (PowerShell) inside the expanded bundle. The script:
      1. checks the az login and selects the subscription from the settings file;
      2. verifies the app zip against SHA256SUMS.txt and reads its VERSION;
      3. checks that the Web App is a Linux Web App with the Python runtime stack;
      4. reads the IP access restrictions and the Easy Auth configuration;
      5. refuses to deploy when the app would be unprotected (authMode 'none'
         without a pdf2md-interim-* Allow rule, or 'easyauth' without Easy Auth);
      6. sets the app settings;
      7. sets the startup command and site configuration, and HTTPS only;
      8. zip-deploys the package (clean, restart);
      9. waits for /healthz to report the new version (unless -SkipHealthCheck);
     10. prints a summary and the next steps.

.PARAMETER SettingsPath
    Settings file. Default: ~/pdf2md-web.settings.json.

.PARAMETER PackagePath
    The app zip. Default: the single ../app/pdf2md-web-*.zip next to this script.

.PARAMETER SkipHealthCheck
    Do not wait for /healthz after the deployment.

.EXAMPLE
    ./Deploy-PdfToMarkdownWeb.ps1

.EXAMPLE
    ./Deploy-PdfToMarkdownWeb.ps1 -SettingsPath ~/pdf2md-web.settings.json -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$SettingsPath = '~/pdf2md-web.settings.json',
    [string]$PackagePath,
    [switch]$SkipHealthCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/lib/Pdf2MdDeploy.psm1" -Force

$settings = Read-Pdf2MdSettings -Path $SettingsPath
$rg = $settings.resourceGroup
$name = $settings.webAppName
$siteId = Get-SiteId $settings

# 1. Login and subscription.
$account = Invoke-Az -Arguments @('account', 'show')
Write-Host "Signed in as $(Get-Pdf2MdValue $account 'user.name')."
Invoke-Az -Arguments @('account', 'set', '--subscription', $settings.subscriptionId) | Out-Null

# 2. Package and checksum.
if (-not $PackagePath) {
    $candidates = @(Get-ChildItem -Path (Join-Path $PSScriptRoot '../app') -Filter 'pdf2md-web-*.zip' -File -ErrorAction SilentlyContinue)
    if ($candidates.Count -eq 0) { throw "No app package found in $(Join-Path $PSScriptRoot '../app'). Pass -PackagePath." }
    if ($candidates.Count -gt 1) { throw "Several app packages found in $(Join-Path $PSScriptRoot '../app'): $($candidates.Name -join ', '). Pass -PackagePath." }
    $PackagePath = $candidates[0].FullName
}
$zip = (Resolve-Path -LiteralPath $PackagePath).ProviderPath
$zipDir = Split-Path -Parent $zip
$sumsCandidates = @(
    (Join-Path $PSScriptRoot '../SHA256SUMS.txt')
    (Join-Path $zipDir '../SHA256SUMS.txt')
    (Join-Path $zipDir 'SHA256SUMS.txt')
)
$sums = $sumsCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $sums) { throw "SHA256SUMS.txt not found (looked in: $($sumsCandidates -join ', '))." }
if (-not (Test-PackageChecksum -ZipPath $zip -SumsPath $sums)) {
    throw "Checksum mismatch for $zip (see $sums). Download the bundle again."
}
$version = Get-PackageVersion -ZipPath $zip
Write-Host "Package $([System.IO.Path]::GetFileName($zip)) verified, version $version."

# 3. Runtime stack.
$config = Invoke-Az -Arguments @('webapp', 'config', 'show', '-g', $rg, '-n', $name)
$fx = [string](Get-Pdf2MdValue $config 'linuxFxVersion')
if (-not $fx.StartsWith('PYTHON|', [StringComparison]::OrdinalIgnoreCase)) {
    throw "The Web App must be a Linux Web App with the Python runtime stack (see docs/runbooks/01-first-deployment.md)"
}

# 4. Current protection state.
$restrictions = Invoke-Az -Arguments @('webapp', 'config', 'access-restriction', 'show', '-g', $rg, '-n', $name)
$authSettings = Invoke-Az -Arguments @('rest', '--method', 'get', '--uri', (Get-ArmUri $settings 'config/authsettingsV2'))

# 5. Refuse unsafe combinations.
Assert-DeploymentSafe -AuthMode $settings.authMode -Restrictions $restrictions -AuthSettings $authSettings

# 6. App settings.
$appSettings = Get-AppSettingsArgs $settings
if ($PSCmdlet.ShouldProcess($name, 'Set app settings')) {
    Invoke-Az -Arguments (@('webapp', 'config', 'appsettings', 'set', '-g', $rg, '-n', $name, '--settings') + $appSettings) | Out-Null
}

# 7. Startup command, site configuration, HTTPS only.
if ($PSCmdlet.ShouldProcess($name, 'Set startup command and site configuration')) {
    $bodyFile = Write-JsonTempFile (New-WebConfigBody)
    try {
        Invoke-Az -Arguments @('rest', '--method', 'patch', '--uri', (Get-ArmUri $settings 'config/web'), '--body', "@$bodyFile") | Out-Null
    }
    finally {
        Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue
    }
}
if ($PSCmdlet.ShouldProcess($name, 'Enable HTTPS only')) {
    Invoke-Az -Arguments @('webapp', 'update', '-g', $rg, '-n', $name, '--https-only', 'true') | Out-Null
}

# 8. Zip deploy.
$deployed = $false
if ($PSCmdlet.ShouldProcess($name, "Deploy $([System.IO.Path]::GetFileName($zip))")) {
    Write-Host 'Deploying the package (this takes a minute or two)...'
    Invoke-Az -Arguments @('webapp', 'deploy', '-g', $rg, '-n', $name, '--src-path', $zip, '--type', 'zip', '--clean', 'true', '--restart', 'true') | Out-Null
    $deployed = $true
}

# 9. Health check.
$site = Invoke-Az -Arguments @('webapp', 'show', '-g', $rg, '-n', $name)
$hostName = [string](Get-Pdf2MdValue $site 'defaultHostName')
if ($deployed -and -not $SkipHealthCheck) {
    Write-Host "Waiting for https://$hostName/healthz to report version $version..."
    $health = Wait-Healthz -HostName $hostName -ExpectedVersion $version
    if ($health -eq 'blocked') {
        Write-Host "Deployed. Cloud Shell is outside the allowed IP ranges, so open https://$hostName/healthz in your browser and check that version is $version."
    }
    else {
        Write-Host "Health check passed: version $version is live."
    }
}

# 10. Summary.
Write-Host ''
Write-Host 'Summary'
Write-Host "  Site:      https://$hostName/"
Write-Host "  Resource:  $siteId"
Write-Host "  Version:   $version"
Write-Host "  Auth mode: $($settings.authMode)"
if (-not $deployed) {
    Write-Host '  (WhatIf: nothing was changed.)'
}
Write-Host ''
Write-Host 'Next steps'
if ($settings.authMode -eq 'none') {
    Write-Host "  - Open https://$hostName/ from an allowed network; the header shows 'Anonymous'."
    Write-Host '  - Set up sign-in: run Register-EntraApp.ps1 (docs/runbooks/02-entra-and-easyauth.md).'
}
else {
    Write-Host "  - Open https://$hostName/ and sign in; the header shows your name."
    Write-Host '  - Manage who can sign in through the enterprise application in Entra ID.'
}
