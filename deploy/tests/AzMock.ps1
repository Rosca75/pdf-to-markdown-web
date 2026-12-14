<#
.SYNOPSIS
    Test double for Invoke-Az (and Invoke-WebRequest), loaded into Pdf2MdDeploy.psm1.

.DESCRIPTION
    Pdf2MdDeploy.psm1 dot-sources this file when $env:PDF2MD_DEPLOY_TEST_MOCK is '1'.
    The functions defined here then replace the real ones inside the module, so a
    child pwsh running one of the Cloud Shell scripts never calls the real az CLI
    or the network. Behaviour is controlled with environment variables:

      PDF2MD_AZMOCK_LOG        File to which every call is appended as one JSON line:
                               {"args":[...],"bodies":["<content of each @file argument>"]}
      PDF2MD_AZMOCK_DENY       Semicolon-separated wildcard patterns, matched against the
                               space-joined arguments (e.g. 'ad app create*;ad sp update*').
                               A match fails with Authorization_RequestDenied.
      PDF2MD_AZMOCK_FAIL       Same, but fails with a generic (non-authorization) error.
      PDF2MD_AZMOCK_RESPONSES  Path of a JSON object {"<wildcard pattern>": <response>} checked
                               before the built-in defaults; the first matching pattern wins.
                               A response of {"__error": "<message>"} makes the call fail.
      PDF2MD_AZMOCK_HTTP       Path of a JSON object {"<wildcard url>": {"status":200,
                               "content":"...", "location":"..."}}. When set, Invoke-WebRequest
                               is mocked too; unmatched URLs answer 404.

    Only placeholder identifiers are used: the zero GUID and 1111... test GUIDs.
#>

$script:AzMockDefaults = [ordered]@{
    'account show*'                                = '{"id":"00000000-0000-0000-0000-000000000000","tenantId":"11111111-1111-1111-1111-111111111111","user":{"name":"owner@example.com","type":"user"}}'
    'account set*'                                 = ''
    'webapp show*'                                 = '{"defaultHostName":"app-pdf2md-web-example.azurewebsites.net","httpsOnly":true,"state":"Running"}'
    'webapp config show*'                          = '{"linuxFxVersion":"PYTHON|3.12","appCommandLine":"bash /home/site/wwwroot/startup.sh","alwaysOn":true,"http20Enabled":true,"minTlsVersion":"1.2","ftpsState":"Disabled","healthCheckPath":"/healthz"}'
    'webapp config access-restriction show*'       = '{"ipSecurityRestrictions":[{"name":"pdf2md-interim-01","action":"Allow","ipAddress":"198.51.100.0/24","priority":101},{"name":"Deny all","action":"Deny","ipAddress":"Any","priority":2147483647}],"scmIpSecurityRestrictions":[{"name":"Allow all","action":"Allow","ipAddress":"Any","priority":2147483647}],"scmIpSecurityRestrictionsUseMain":false}'
    'webapp config access-restriction *'           = '[]'
    'webapp config appsettings list*'              = '[{"name":"PDF2MD_AUTH_MODE","value":"none","slotSetting":false},{"name":"WEBSITES_PORT","value":"8000","slotSetting":false},{"name":"SOME_OTHER_SETTING","value":"hidden-value","slotSetting":false}]'
    'webapp config appsettings set*'               = '[]'
    'rest --method get --uri *config/authsettingsV2*' = '{"properties":{"platform":{"enabled":false},"globalValidation":{"requireAuthentication":false}}}'
    'rest *'                                       = '{}'
    'webapp *'                                     = '{}'
    'ad app list*'                                 = '[]'
    'ad app show*'                                 = '{"appId":"11111111-1111-1111-1111-111111111111","id":"11111111-1111-1111-1111-111111111112"}'
    'ad app create*'                               = '{"appId":"11111111-1111-1111-1111-111111111111","id":"11111111-1111-1111-1111-111111111112"}'
    'ad app update*'                               = ''
    'ad sp show*'                                  = '{"__error":"ERROR: Resource ''11111111-1111-1111-1111-111111111111'' does not exist or one of its queried reference-property objects are not present."}'
    'ad sp create*'                                = '{"id":"11111111-1111-1111-1111-111111111113","appId":"11111111-1111-1111-1111-111111111111"}'
    'ad sp update*'                                = ''
    'ad group show*'                               = '{"id":"11111111-1111-1111-1111-111111111114","displayName":"PDF2MD Users"}'
    'ad signed-in-user show*'                      = '{"id":"11111111-1111-1111-1111-111111111115","userPrincipalName":"owner@example.com"}'
}

function Get-AzMockPattern {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return @() }
    return @($Value.Split(';') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Write-AzMockLog {
    param([string[]]$Arguments)
    if (-not $env:PDF2MD_AZMOCK_LOG) { return }
    $bodies = @(foreach ($a in $Arguments) {
            if ($a.StartsWith('@') -and (Test-Path -LiteralPath $a.Substring(1) -PathType Leaf)) {
                Get-Content -LiteralPath $a.Substring(1) -Raw
            }
        })
    $line = ConvertTo-Json -InputObject ([ordered]@{ args = @($Arguments); bodies = $bodies }) -Compress -Depth 5
    Add-Content -LiteralPath $env:PDF2MD_AZMOCK_LOG -Value $line -Encoding utf8NoBOM
}

function Invoke-Az {
    [CmdletBinding()]
    [OutputType([string], [psobject])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string[]]$Arguments,

        [switch]$Raw
    )
    Write-AzMockLog -Arguments $Arguments
    $joined = $Arguments -join ' '
    $prefix = "az $joined failed (exit code 1): "

    foreach ($pattern in Get-AzMockPattern $env:PDF2MD_AZMOCK_DENY) {
        if ($joined -like $pattern) {
            throw ($prefix + 'ERROR: Insufficient privileges to complete the operation. Code: Authorization_RequestDenied')
        }
    }
    foreach ($pattern in Get-AzMockPattern $env:PDF2MD_AZMOCK_FAIL) {
        if ($joined -like $pattern) {
            throw ($prefix + 'ERROR: simulated failure from AzMock')
        }
    }

    $responseJson = $null
    $found = $false
    if ($env:PDF2MD_AZMOCK_RESPONSES -and (Test-Path -LiteralPath $env:PDF2MD_AZMOCK_RESPONSES)) {
        $overrides = Get-Content -LiteralPath $env:PDF2MD_AZMOCK_RESPONSES -Raw | ConvertFrom-Json -AsHashtable
        foreach ($key in $overrides.Keys) {
            if ($joined -like $key) {
                $responseJson = ConvertTo-Json -InputObject $overrides[$key] -Depth 20 -Compress
                $found = $true
                break
            }
        }
    }
    if (-not $found) {
        foreach ($key in $script:AzMockDefaults.Keys) {
            if ($joined -like $key) {
                $responseJson = $script:AzMockDefaults[$key]
                $found = $true
                break
            }
        }
    }
    if (-not $found) { $responseJson = '{}' }

    if ($responseJson -and $responseJson.StartsWith('{"__error"')) {
        $err = ($responseJson | ConvertFrom-Json).__error
        throw ($prefix + $err)
    }
    if ($Raw) { return [string]$responseJson }
    if ([string]::IsNullOrWhiteSpace($responseJson) -or $responseJson -eq 'null') { return }
    $responseJson | ConvertFrom-Json -Depth 64
}

if ($env:PDF2MD_AZMOCK_HTTP) {
    function Invoke-WebRequest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Test double, loaded only when PDF2MD_AZMOCK_HTTP is set.')]
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Uri,
            [string]$Method = 'Get',
            [switch]$SkipHttpErrorCheck,
            [int]$MaximumRedirection = 5,
            [int]$TimeoutSec = 0
        )
        $null = $Method, $SkipHttpErrorCheck, $MaximumRedirection, $TimeoutSec
        $table = Get-Content -LiteralPath $env:PDF2MD_AZMOCK_HTTP -Raw | ConvertFrom-Json -AsHashtable
        if ($env:PDF2MD_AZMOCK_LOG) {
            Add-Content -LiteralPath $env:PDF2MD_AZMOCK_LOG -Value (ConvertTo-Json -InputObject ([ordered]@{ http = $Uri }) -Compress) -Encoding utf8NoBOM
        }
        foreach ($key in $table.Keys) {
            if ($Uri -like $key) {
                $entry = $table[$key]
                $headers = @{}
                if ($entry.ContainsKey('location')) { $headers['Location'] = @([string]$entry['location']) }
                $content = ''
                if ($entry.ContainsKey('content')) { $content = [string]$entry['content'] }
                return [pscustomobject]@{ StatusCode = [int]$entry['status']; Content = $content; Headers = $headers }
            }
        }
        return [pscustomobject]@{ StatusCode = 404; Content = ''; Headers = @{} }
    }
}
