#Requires -Version 7.2
<#
.SYNOPSIS
    Restricts the Web App to the given IP ranges (interim mode, no sign-in).

.DESCRIPTION
    Until Entra ID sign-in is available, the app runs with PDF2MD_AUTH_MODE=none and
    is protected by App Service IP access restrictions. This script:
      1. removes the existing pdf2md-interim-* rules;
      2. adds one Allow rule per CIDR, named pdf2md-interim-NN at priority 100+NN;
      3. sets authMode = none in the settings file and the app setting
         PDF2MD_AUTH_MODE=none.
    The SCM (deployment) site is deliberately not restricted: deployments from
    Cloud Shell must still reach it, and it requires Entra-authenticated az calls.

.PARAMETER SettingsPath
    Settings file. Default: ~/pdf2md-web.settings.json.

.PARAMETER Cidr
    The allowed ranges, for example 203.0.113.0/24. Default: allowedCidrs from the
    settings file. When given, the settings file is updated with these ranges.

.EXAMPLE
    ./Set-InterimIpRestriction.ps1

.EXAMPLE
    ./Set-InterimIpRestriction.ps1 -Cidr 203.0.113.0/24, 198.51.100.7/32
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$SettingsPath = '~/pdf2md-web.settings.json',
    [string[]]$Cidr
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/lib/Pdf2MdDeploy.psm1" -Force

$settings = Read-Pdf2MdSettings -Path $SettingsPath
$rg = $settings.resourceGroup
$name = $settings.webAppName

if ($PSBoundParameters.ContainsKey('Cidr')) {
    $ranges = @($Cidr | ForEach-Object { $_.Split(',') } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
else {
    $ranges = @(@($settings.allowedCidrs) | Where-Object { $_ })
}
if ($ranges.Count -eq 0) {
    throw "No IP ranges: set allowedCidrs in $SettingsPath or pass -Cidr (for example -Cidr 203.0.113.0/24)."
}
$rules = @(Get-InterimIpRule -Cidr $ranges)

Invoke-Az -Arguments @('account', 'set', '--subscription', $settings.subscriptionId) | Out-Null

# 1. Remove the previous interim rules.
$current = Invoke-Az -Arguments @('webapp', 'config', 'access-restriction', 'show', '-g', $rg, '-n', $name)
$existingNames = @(Get-AccessRestrictionRule -Restrictions $current -InterimOnly | ForEach-Object { [string]$_.name } | Sort-Object -Unique)
foreach ($ruleName in $existingNames) {
    if ($PSCmdlet.ShouldProcess("$name rule $ruleName", 'Remove access restriction')) {
        Invoke-Az -Arguments @('webapp', 'config', 'access-restriction', 'remove', '-g', $rg, '-n', $name, '--rule-name', $ruleName) | Out-Null
    }
}

# 2. Add the new rules (main site only, never --scm-site).
foreach ($rule in $rules) {
    if ($PSCmdlet.ShouldProcess("$name rule $($rule.Name) ($($rule.Cidr))", 'Add Allow access restriction')) {
        Invoke-Az -Arguments @(
            'webapp', 'config', 'access-restriction', 'add', '-g', $rg, '-n', $name,
            '--rule-name', $rule.Name, '--action', 'Allow', '--ip-address', $rule.Cidr, '--priority', [string]$rule.Priority
        ) | Out-Null
    }
}

# 3. Interim auth mode in the settings file and on the app.
$settings.authMode = 'none'
if ($PSBoundParameters.ContainsKey('Cidr')) {
    $settings.allowedCidrs = [string[]]$ranges
}
if ($PSCmdlet.ShouldProcess($SettingsPath, 'Save authMode = none')) {
    Save-Pdf2MdSettings -Settings $settings -Path $SettingsPath -Confirm:$false
}
if ($PSCmdlet.ShouldProcess($name, 'Set app setting PDF2MD_AUTH_MODE=none')) {
    Invoke-Az -Arguments @('webapp', 'config', 'appsettings', 'set', '-g', $rg, '-n', $name, '--settings', 'PDF2MD_AUTH_MODE=none') | Out-Null
}

$after = Invoke-Az -Arguments @('webapp', 'config', 'access-restriction', 'show', '-g', $rg, '-n', $name)
Write-Host 'Main site access restrictions:'
foreach ($r in @(Get-AccessRestrictionRule -Restrictions $after)) {
    Write-Host ('  {0,-22} {1,-6} {2,-20} priority {3}' -f (Get-Pdf2MdValue $r 'name'), (Get-Pdf2MdValue $r 'action'), (Get-Pdf2MdValue $r 'ipAddress'), (Get-Pdf2MdValue $r 'priority'))
}
Write-Warning 'Only these IP ranges can reach the app. Ask IT for the corporate egress ranges; for a personal test, use your own public IP /32.'
