#Requires -Version 7.2
<#
.SYNOPSIS
    Pester 5 tests for deploy/cloudshell (no Azure access needed).

.DESCRIPTION
    Unit tests mock Invoke-Az / Invoke-WebRequest inside the module. Script-level
    tests run the Cloud Shell scripts in a child pwsh with PDF2MD_DEPLOY_TEST_MOCK=1,
    which makes the module load AzMock.ps1 (see that file for the knobs).
#>

BeforeAll {
    Set-StrictMode -Version Latest
    $script:CloudShell = (Resolve-Path (Join-Path $PSScriptRoot '../cloudshell')).ProviderPath
    $script:ModulePath = Join-Path $script:CloudShell 'lib/Pdf2MdDeploy.psm1'
    $script:ExamplePath = Join-Path $script:CloudShell 'pdf2md-web.settings.example.json'
    $script:TemplatePath = Join-Path $script:CloudShell 'templates/entra-request.md.tmpl'
    $script:Pwsh = (Get-Process -Id $PID).Path
    $script:TenantGuid = '11111111-1111-1111-1111-111111111111'
    $script:ClientGuid = '11111111-1111-1111-1111-111111111111'

    Remove-Item Env:PDF2MD_DEPLOY_TEST_MOCK -ErrorAction SilentlyContinue
    Import-Module $script:ModulePath -Force

    function Write-TestSetting {
        param([string]$Path, [scriptblock]$Edit)
        $obj = Get-Content -LiteralPath $script:ExamplePath -Raw | ConvertFrom-Json
        if ($Edit) { & $Edit $obj }
        ConvertTo-Json -InputObject $obj -Depth 10 | Set-Content -LiteralPath $Path -Encoding utf8NoBOM
        return $Path
    }

    function Invoke-ChildScript {
        param(
            [string]$Name,
            [string[]]$ScriptArgs = @(),
            [hashtable]$Environment = @{}
        )
        $vars = @{
            PDF2MD_DEPLOY_TEST_MOCK = '1'
            PDF2MD_AZMOCK_LOG       = $null
            PDF2MD_AZMOCK_DENY      = $null
            PDF2MD_AZMOCK_FAIL      = $null
            PDF2MD_AZMOCK_RESPONSES = $null
            PDF2MD_AZMOCK_HTTP      = $null
            HOME                    = $env:HOME
        }
        foreach ($k in $Environment.Keys) { $vars[$k] = $Environment[$k] }
        $saved = @{}
        foreach ($k in $vars.Keys) {
            $saved[$k] = [Environment]::GetEnvironmentVariable($k)
            [Environment]::SetEnvironmentVariable($k, $vars[$k])
        }
        try {
            $output = & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:CloudShell $Name) @ScriptArgs 2>&1
            $code = $LASTEXITCODE
        }
        finally {
            foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
        }
        return [pscustomobject]@{ ExitCode = $code; Output = ($output | Out-String) }
    }

    function Read-AzLog {
        param([string]$Path)
        if (-not (Test-Path -LiteralPath $Path)) { return @() }
        return @(Get-Content -LiteralPath $Path | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json } |
                Where-Object { $_.PSObject.Properties['args'] })
    }

    function Build-TestPackage {
        param([string]$Root, [string]$Version = '1.2.3')
        $stage = Join-Path $Root 'stage'
        $app = Join-Path $Root 'app'
        New-Item -ItemType Directory -Path $stage, $app -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $stage 'VERSION') -Value "$Version`nabcdef0" -Encoding utf8NoBOM
        Set-Content -LiteralPath (Join-Path $stage 'startup.sh') -Value '#!/usr/bin/env bash' -Encoding utf8NoBOM
        $zip = Join-Path $app "pdf2md-web-$Version.zip"
        if (Test-Path $zip) { Remove-Item $zip }
        Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip
        $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        Set-Content -LiteralPath (Join-Path $Root 'SHA256SUMS.txt') -Value "$hash  pdf2md-web-$Version.zip" -Encoding utf8NoBOM
        return $zip
    }
}

Describe 'Read-Pdf2MdSettings' {
    It 'accepts the example settings file' {
        $s = Read-Pdf2MdSettings -Path $script:ExamplePath
        $s.webAppName | Should -Be 'app-pdf2md-web-example'
        $s.authMode | Should -Be 'none'
        @($s.allowedCidrs) | Should -Be @('203.0.113.0/24')
    }

    It 'fails when the file does not exist' {
        { Read-Pdf2MdSettings -Path (Join-Path $TestDrive 'missing.json') } | Should -Throw '*Settings file not found*'
    }

    It 'names the missing key <Key>' -TestCases @(
        @{ Key = 'subscriptionId' }
        @{ Key = 'resourceGroup' }
        @{ Key = 'webAppName' }
        @{ Key = 'authMode' }
        @{ Key = 'allowedCidrs' }
        @{ Key = 'entra' }
        @{ Key = 'limits' }
    ) {
        param($Key)
        $path = Write-TestSetting -Path (Join-Path $TestDrive "missing-$Key.json") -Edit { param($o) $o.PSObject.Properties.Remove($Key) }
        { Read-Pdf2MdSettings -Path $path } | Should -Throw "*'$Key'*"
    }

    It 'rejects a subscriptionId that is not a GUID' {
        $path = Write-TestSetting -Path (Join-Path $TestDrive 'bad-sub.json') -Edit { param($o) $o.subscriptionId = 'not-a-guid' }
        { Read-Pdf2MdSettings -Path $path } | Should -Throw "*'subscriptionId'*GUID*"
    }

    It 'rejects an invalid CIDR <Cidr>' -TestCases @(
        @{ Cidr = '203.0.113.0' }
        @{ Cidr = '203.0.113.0/33' }
        @{ Cidr = '256.0.113.0/24' }
        @{ Cidr = 'example.com/24' }
    ) {
        param($Cidr)
        $path = Write-TestSetting -Path (Join-Path $TestDrive 'bad-cidr.json') -Edit { param($o) $o.allowedCidrs = @($Cidr) }
        { Read-Pdf2MdSettings -Path $path } | Should -Throw "*'allowedCidrs'*$Cidr*"
    }

    It 'accepts IPv4 and IPv6 CIDRs and an empty list' {
        $path = Write-TestSetting -Path (Join-Path $TestDrive 'ok-cidr.json') -Edit { param($o) $o.allowedCidrs = @('198.51.100.7/32', '2001:db8::/32') }
        { Read-Pdf2MdSettings -Path $path } | Should -Not -Throw
        $path = Write-TestSetting -Path (Join-Path $TestDrive 'empty-cidr.json') -Edit { param($o) $o.allowedCidrs = @() }
        { Read-Pdf2MdSettings -Path $path } | Should -Not -Throw
    }

    It 'rejects an unknown authMode' {
        $path = Write-TestSetting -Path (Join-Path $TestDrive 'bad-mode.json') -Edit { param($o) $o.authMode = 'basic' }
        { Read-Pdf2MdSettings -Path $path } | Should -Throw "*'authMode'*"
    }

    It 'requires entra IDs when authMode is easyauth' {
        $path = Write-TestSetting -Path (Join-Path $TestDrive 'easy-noid.json') -Edit { param($o) $o.authMode = 'easyauth' }
        { Read-Pdf2MdSettings -Path $path } | Should -Throw "*'entra.tenantId'*"
        $path = Write-TestSetting -Path (Join-Path $TestDrive 'easy-ok.json') -Edit {
            param($o) $o.authMode = 'easyauth'; $o.entra.tenantId = $script:TenantGuid; $o.entra.clientId = $script:ClientGuid
        }
        { Read-Pdf2MdSettings -Path $path } | Should -Not -Throw
    }

    It 'rejects an entra.clientId that is not a GUID' {
        $path = Write-TestSetting -Path (Join-Path $TestDrive 'bad-client.json') -Edit { param($o) $o.entra.clientId = 'abc' }
        { Read-Pdf2MdSettings -Path $path } | Should -Throw "*'entra.clientId'*"
    }

    It 'rejects limits below their minimum (<Key>)' -TestCases @(
        @{ Key = 'maxUploadBytes'; Value = 0 }
        @{ Key = 'maxConcurrent'; Value = 0 }
        @{ Key = 'maxQueued'; Value = -1 }
        @{ Key = 'maxPerUser'; Value = 0 }
        @{ Key = 'convertTimeoutSecs'; Value = 9 }
    ) {
        param($Key, $Value)
        $Value | Should -BeLessThan 10
        $path = Write-TestSetting -Path (Join-Path $TestDrive "bad-$Key.json") -Edit { param($o) $o.limits.$Key = $Value }
        { Read-Pdf2MdSettings -Path $path } | Should -Throw "*'limits.$Key'*"
    }

    It 'round-trips through Save-Pdf2MdSettings' {
        $s = Read-Pdf2MdSettings -Path $script:ExamplePath
        $s.entra.tenantId = $script:TenantGuid
        $out = Join-Path $TestDrive 'saved.json'
        Save-Pdf2MdSettings -Settings $s -Path $out
        $again = Read-Pdf2MdSettings -Path $out
        $again.entra.tenantId | Should -Be $script:TenantGuid
        $again.limits.maxUploadBytes | Should -Be 262144000
        [System.IO.File]::ReadAllBytes($out)[0] | Should -Be ([byte][char]'{')
    }
}

Describe 'Request bodies' {
    It 'New-WebConfigBody produces the exact JSON' {
        $expected = '{"properties":{"appCommandLine":"bash /home/site/wwwroot/startup.sh","alwaysOn":true,"http20Enabled":true,"minTlsVersion":"1.2","ftpsState":"Disabled","healthCheckPath":"/healthz"}}'
        (New-WebConfigBody | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $expected
        (New-WebConfigBody | ConvertTo-Json -Depth 10) | Should -BeExactly ($expected | ConvertFrom-Json | ConvertTo-Json -Depth 10)
    }

    It 'New-AuthSettingsV2Body produces the exact JSON of the plan (10.4)' {
        $planJson = @'
{
  "properties": {
    "platform": { "enabled": true, "runtimeVersion": "~1" },
    "globalValidation": {
      "requireAuthentication": true,
      "unauthenticatedClientAction": "RedirectToLoginPage",
      "redirectToProvider": "azureactivedirectory",
      "excludedPaths": ["/healthz"]
    },
    "identityProviders": {
      "azureActiveDirectory": {
        "enabled": true,
        "registration": {
          "openIdIssuer": "https://login.microsoftonline.com/<tenantId>/v2.0",
          "clientId": "<clientId>"
        },
        "validation": { "allowedAudiences": ["<clientId>"] }
      }
    },
    "login": {
      "tokenStore": { "enabled": false },
      "preserveUrlFragmentsForLogins": false,
      "cookieExpiration": { "convention": "FixedTime", "timeToExpiration": "08:00:00" }
    },
    "httpSettings": { "requireHttps": true, "forwardProxy": { "convention": "NoProxy" } }
  }
}
'@
        $tenant = '00000000-0000-0000-0000-000000000000'
        $client = '11111111-1111-1111-1111-111111111111'
        $expected = $planJson.Replace('<tenantId>', $tenant).Replace('<clientId>', $client) | ConvertFrom-Json | ConvertTo-Json -Depth 10
        $actual = New-AuthSettingsV2Body -TenantId $tenant -ClientId $client | ConvertTo-Json -Depth 10
        $actual | Should -BeExactly $expected
        $actual | Should -Not -Match 'clientSecret'
    }

    It 'New-AuthSettingsV2Body rejects non-GUID IDs' {
        { New-AuthSettingsV2Body -TenantId 'x' -ClientId '11111111-1111-1111-1111-111111111111' } | Should -Throw '*TenantId*'
    }

    It 'Write-JsonTempFile keeps a one-element array an array' {
        $file = Write-JsonTempFile -InputObject @([ordered]@{ resourceAppId = '00000003-0000-0000-c000-000000000000' })
        try {
            (Get-Content -LiteralPath $file -Raw).Trim() | Should -BeLike '`[*'
        }
        finally { Remove-Item -LiteralPath $file }
    }

    It 'Get-SiteId and Get-ArmUri build the ARM paths' {
        $s = Read-Pdf2MdSettings -Path $script:ExamplePath
        Get-SiteId $s | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.Web/sites/app-pdf2md-web-example'
        Get-ArmUri $s 'config/web' | Should -BeExactly 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.Web/sites/app-pdf2md-web-example/config/web?api-version=2023-12-01'
    }
}

Describe 'Get-AppSettingsArgs' {
    It 'returns the K=V app settings in order' {
        $s = Read-Pdf2MdSettings -Path $script:ExamplePath
        Get-AppSettingsArgs $s | Should -Be @(
            'SCM_DO_BUILD_DURING_DEPLOYMENT=false'
            'ENABLE_ORYX_BUILD=false'
            'WEBSITES_PORT=8000'
            'PDF2MD_AUTH_MODE=none'
            'PDF2MD_MAX_UPLOAD_BYTES=262144000'
            'PDF2MD_MAX_CONCURRENT=2'
            'PDF2MD_MAX_QUEUED=32'
            'PDF2MD_MAX_PER_USER=4'
            'PDF2MD_CONVERT_TIMEOUT_SECS=300'
            'RUST_LOG=info'
        )
    }
}

Describe 'Assert-DeploymentSafe' {
    BeforeAll {
        $script:WithRule = [pscustomobject]@{ ipSecurityRestrictions = @(
                [pscustomobject]@{ name = 'pdf2md-interim-01'; action = 'Allow'; ipAddress = '203.0.113.0/24'; priority = 101 }
                [pscustomobject]@{ name = 'Deny all'; action = 'Deny'; ipAddress = 'Any'; priority = 2147483647 }
            )
        }
        $script:WithoutRule = [pscustomobject]@{ ipSecurityRestrictions = @(
                [pscustomobject]@{ name = 'Allow all'; action = 'Allow'; ipAddress = 'Any'; priority = 2147483647 }
                [pscustomobject]@{ name = 'pdf2md-interim-02'; action = 'Deny'; ipAddress = '198.51.100.0/24'; priority = 102 }
            )
        }
        $script:AuthOn = '{"properties":{"platform":{"enabled":true},"globalValidation":{"requireAuthentication":true}}}' | ConvertFrom-Json
        $script:AuthOff = '{"properties":{"platform":{"enabled":false},"globalValidation":{"requireAuthentication":false}}}' | ConvertFrom-Json
    }

    It 'none + interim Allow rule: passes' {
        { Assert-DeploymentSafe -AuthMode none -Restrictions $script:WithRule -AuthSettings $script:AuthOff } | Should -Not -Throw
    }

    It 'none + no interim Allow rule: refuses' {
        { Assert-DeploymentSafe -AuthMode none -Restrictions $script:WithoutRule -AuthSettings $script:AuthOn } | Should -Throw '*Run Set-InterimIpRestriction.ps1 first*'
    }

    It 'easyauth + Easy Auth enabled and required: passes' {
        { Assert-DeploymentSafe -AuthMode easyauth -Restrictions $script:WithoutRule -AuthSettings $script:AuthOn } | Should -Not -Throw
    }

    It 'easyauth + Easy Auth disabled: refuses' {
        { Assert-DeploymentSafe -AuthMode easyauth -Restrictions $script:WithRule -AuthSettings $script:AuthOff } | Should -Throw '*Run Enable-EasyAuth.ps1 first*'
    }

    It 'easyauth + enabled but not required: refuses' {
        $partial = '{"properties":{"platform":{"enabled":true},"globalValidation":{"requireAuthentication":false}}}' | ConvertFrom-Json
        { Assert-DeploymentSafe -AuthMode easyauth -Restrictions $null -AuthSettings $partial } | Should -Throw '*Run Enable-EasyAuth.ps1 first*'
    }

    It 'refuses when nothing could be read' {
        { Assert-DeploymentSafe -AuthMode none -Restrictions $null -AuthSettings $null } | Should -Throw
        { Assert-DeploymentSafe -AuthMode easyauth -Restrictions $null -AuthSettings $null } | Should -Throw
    }
}

Describe 'Test-PackageChecksum and Get-PackageVersion' {
    BeforeAll {
        $script:PkgRoot = Join-Path $TestDrive 'bundle'
        $script:Zip = Build-TestPackage -Root $script:PkgRoot -Version '1.2.3'
        $script:Sums = Join-Path $script:PkgRoot 'SHA256SUMS.txt'
    }

    It 'passes when the hash matches' {
        Test-PackageChecksum -ZipPath $script:Zip -SumsPath $script:Sums | Should -BeTrue
    }

    It 'passes with an upper-case hash and a path prefix' {
        $hash = (Get-FileHash -LiteralPath $script:Zip -Algorithm SHA256).Hash
        $alt = Join-Path $TestDrive 'alt-sums.txt'
        Set-Content -LiteralPath $alt -Value @("$('0' * 64)  other.zip", "$hash *app/pdf2md-web-1.2.3.zip")
        Test-PackageChecksum -ZipPath $script:Zip -SumsPath $alt | Should -BeTrue
    }

    It 'fails when the hash differs' {
        $bad = Join-Path $TestDrive 'bad-sums.txt'
        Set-Content -LiteralPath $bad -Value "$('a' * 64)  pdf2md-web-1.2.3.zip"
        Test-PackageChecksum -ZipPath $script:Zip -SumsPath $bad | Should -BeFalse
    }

    It 'fails when the zip has no entry' {
        $none = Join-Path $TestDrive 'none-sums.txt'
        Set-Content -LiteralPath $none -Value "$('a' * 64)  something-else.zip"
        Test-PackageChecksum -ZipPath $script:Zip -SumsPath $none -WarningAction SilentlyContinue | Should -BeFalse
    }

    It 'throws when the sums file is missing' {
        { Test-PackageChecksum -ZipPath $script:Zip -SumsPath (Join-Path $TestDrive 'nope.txt') } | Should -Throw '*Checksum file not found*'
    }

    It 'reads the version from the VERSION entry' {
        Get-PackageVersion -ZipPath $script:Zip | Should -BeExactly '1.2.3'
    }
}

Describe 'Get-InterimIpRule' {
    It 'names rules pdf2md-interim-NN at priority 100+NN' {
        $rules = @(Get-InterimIpRule -Cidr '203.0.113.0/24', '198.51.100.7/32', '192.0.2.0/28')
        $rules.Name | Should -Be @('pdf2md-interim-01', 'pdf2md-interim-02', 'pdf2md-interim-03')
        $rules.Priority | Should -Be @(101, 102, 103)
        $rules.Cidr | Should -Be @('203.0.113.0/24', '198.51.100.7/32', '192.0.2.0/28')
    }

    It 'rejects an invalid CIDR' {
        { Get-InterimIpRule -Cidr '203.0.113.0' } | Should -Throw '*not a CIDR*'
    }

    It 'rejects more than 99 ranges' {
        $many = 1..100 | ForEach-Object { '203.0.113.{0}/32' -f ($_ % 250) }
        { Get-InterimIpRule -Cidr $many } | Should -Throw '*99*'
    }

    It 'Get-AccessRestrictionRule -InterimOnly keeps only Allow rules with the prefix' {
        $r = [pscustomobject]@{ ipSecurityRestrictions = @(
                [pscustomobject]@{ name = 'pdf2md-interim-01'; action = 'Allow' }
                [pscustomobject]@{ name = 'pdf2md-interim-02'; action = 'Deny' }
                [pscustomobject]@{ name = 'corp'; action = 'Allow' }
            )
        }
        @(Get-AccessRestrictionRule -Restrictions $r -InterimOnly).name | Should -Be @('pdf2md-interim-01')
        @(Get-AccessRestrictionRule -Restrictions $r).Count | Should -Be 3
    }
}

Describe 'Test-AzAuthorizationDenied' {
    It 'detects <Message>' -TestCases @(
        @{ Message = 'Code: Authorization_RequestDenied'; Expected = $true }
        @{ Message = 'Insufficient privileges to complete the operation.'; Expected = $true }
        @{ Message = 'Forbidden'; Expected = $true }
        @{ Message = 'Resource does not exist'; Expected = $false }
    ) {
        param($Message, $Expected)
        Test-AzAuthorizationDenied $Message | Should -Be $Expected
    }
}

Describe 'Invoke-Az' -Skip:($IsWindows) {
    BeforeAll {
        $script:FakeBin = Join-Path $TestDrive 'bin'
        New-Item -ItemType Directory -Path $script:FakeBin -Force | Out-Null
        $fake = @'
#!/usr/bin/env bash
case "$1" in
  ok) echo '{"a": 1, "list": [1, 2]}' ;;
  list) echo '[]' ;;
  fail) echo "ERROR: boom from fake az" >&2; exit 3 ;;
  args) printf '"%s"\n' "$*" ;;
esac
'@
        $fakePath = Join-Path $script:FakeBin 'az'
        [System.IO.File]::WriteAllText($fakePath, $fake.Replace("`r`n", "`n"))
        & chmod +x $fakePath
        $script:OldPath = $env:PATH
        $env:PATH = $script:FakeBin + [System.IO.Path]::PathSeparator + $env:PATH
    }
    AfterAll {
        $env:PATH = $script:OldPath
    }

    It 'parses JSON output' {
        $r = Invoke-Az -Arguments @('ok')
        $r.a | Should -Be 1
        $r.list | Should -Be @(1, 2)
    }

    It 'returns nothing for an empty list' {
        @(Invoke-Az -Arguments @('list')).Count | Should -Be 0
    }

    It 'appends --only-show-errors --output json' {
        Invoke-Az -Arguments @('args', 'x') | Should -BeExactly 'args x --only-show-errors --output json'
    }

    It 'throws with stderr on a non-zero exit code' {
        { Invoke-Az -Arguments @('fail') } | Should -Throw '*exit code 3*boom from fake az*'
    }

    It 'returns raw text with -Raw' {
        Invoke-Az -Arguments @('list') -Raw | Should -BeExactly '[]'
    }
}

Describe 'Wait-Healthz' {
    BeforeAll {
        Mock -ModuleName Pdf2MdDeploy Start-Sleep {}
    }

    It 'returns ok when the version matches' {
        Mock -ModuleName Pdf2MdDeploy Invoke-WebRequest { [pscustomobject]@{ StatusCode = 200; Content = '{"status":"ok","version":"1.2.3","commit":"abc"}'; Headers = @{} } }
        Wait-Healthz -HostName 'app.example.net' -ExpectedVersion '1.2.3' -TimeoutSeconds 5 | Should -Be 'ok'
        Should -Invoke -ModuleName Pdf2MdDeploy Invoke-WebRequest -ParameterFilter { $Uri -eq 'https://app.example.net/healthz' }
    }

    It 'returns blocked on HTTP 403' {
        Mock -ModuleName Pdf2MdDeploy Invoke-WebRequest { [pscustomobject]@{ StatusCode = 403; Content = ''; Headers = @{} } }
        Wait-Healthz -HostName 'https://app.example.net/healthz' -ExpectedVersion '1.2.3' -TimeoutSeconds 5 | Should -Be 'blocked'
    }

    It 'throws on a version mismatch at the timeout' {
        Mock -ModuleName Pdf2MdDeploy Invoke-WebRequest { [pscustomobject]@{ StatusCode = 200; Content = '{"status":"ok","version":"1.0.0"}'; Headers = @{} } }
        { Wait-Healthz -HostName 'app.example.net' -ExpectedVersion '1.2.3' -TimeoutSeconds 0 } | Should -Throw '*mismatch*1.0.0*'
    }

    It 'throws on timeout' {
        Mock -ModuleName Pdf2MdDeploy Invoke-WebRequest { throw 'connection refused' }
        { Wait-Healthz -HostName 'app.example.net' -ExpectedVersion '1.2.3' -TimeoutSeconds 0 } | Should -Throw '*Timed out*connection refused*'
    }
}

Describe 'Wait-EasyAuthReady' {
    BeforeAll {
        Mock -ModuleName Pdf2MdDeploy Start-Sleep {}
    }

    It 'returns ok when / redirects to the Entra login' {
        Mock -ModuleName Pdf2MdDeploy Invoke-WebRequest { [pscustomobject]@{ StatusCode = 200; Content = '{}'; Headers = @{} } } -ParameterFilter { $Uri -like '*/healthz' }
        Mock -ModuleName Pdf2MdDeploy Invoke-WebRequest { [pscustomobject]@{ StatusCode = 302; Content = ''; Headers = @{ Location = @('https://app.example.net/.auth/login/aad?post_login_redirect_uri=/') } } } -ParameterFilter { $Uri -like '*/' }
        Wait-EasyAuthReady -HostName 'app.example.net' -TimeoutSeconds 5 | Should -Be 'ok'
    }

    It 'throws when / is served without sign-in' {
        Mock -ModuleName Pdf2MdDeploy Invoke-WebRequest { [pscustomobject]@{ StatusCode = 200; Content = ''; Headers = @{} } }
        { Wait-EasyAuthReady -HostName 'app.example.net' -TimeoutSeconds 0 } | Should -Throw '*not verified*HTTP 200*'
    }
}

Describe 'New-EntraRequestDocument' {
    It 'fills every placeholder and lists the failed steps' {
        $out = Join-Path $TestDrive 'request.md'
        $path = New-EntraRequestDocument -Values @{ HOST = 'app.example.net'; GROUP_OR_USER = "the group 'PDF2MD Users'"; REQUESTER_UPN = 'owner@example.com'; DATE = '2026-01-02' } -FailedSteps @('Step 2: Create the app registration') -TemplatePath $script:TemplatePath -OutPath $out
        $path | Should -Be $out
        $text = Get-Content -LiteralPath $out -Raw
        $text | Should -Not -Match '\{\{'
        $text | Should -Match ([regex]::Escape('https://app.example.net/.auth/login/aad/callback'))
        $text | Should -Match ([regex]::Escape("- [ ] **To do by IT:** Step 2: Create the app registration"))
        $text | Should -Match '2026-01-02'
        $text | Should -Match 'owner@example.com'
    }

    It 'throws when a placeholder has no value' {
        $tmpl = Join-Path $TestDrive 'extra.tmpl'
        Set-Content -LiteralPath $tmpl -Value 'Hello {{HOST}} {{UNKNOWN}}'
        { New-EntraRequestDocument -Values @{ HOST = 'h' } -FailedSteps @() -TemplatePath $tmpl -OutPath (Join-Path $TestDrive 'x.md') } | Should -Throw '*{{UNKNOWN}}*'
    }

    It 'the shipped template uses only the documented placeholders' {
        $names = [regex]::Matches((Get-Content -LiteralPath $script:TemplatePath -Raw), '\{\{([A-Z_]+)\}\}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
        $names | Should -Be @('DATE', 'DENIED_STEPS', 'GROUP_OR_USER', 'HOST', 'REQUESTER_UPN')
    }
}

Describe 'Register-EntraApp.ps1 (child pwsh, mocked az)' {
    BeforeEach {
        $script:WorkDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:WorkDir | Out-Null
        $script:Settings = Write-TestSetting -Path (Join-Path $script:WorkDir 'settings.json')
        $script:Log = Join-Path $script:WorkDir 'az.log'
        $script:Request = Join-Path $script:WorkDir 'pdf2md-web-entra-request.md'
    }

    It 'exits 2 and writes the request document when app creation is denied' {
        $r = Invoke-ChildScript -Name 'Register-EntraApp.ps1' -ScriptArgs @('-SettingsPath', $script:Settings) -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log; PDF2MD_AZMOCK_DENY = 'ad app create*'
        }
        $r.ExitCode | Should -Be 2 -Because $r.Output
        $r.Output | Should -Match 'Send this file to your IT admin; the app stays in IP-restricted mode meanwhile'
        Test-Path -LiteralPath $script:Request | Should -BeTrue
        $doc = Get-Content -LiteralPath $script:Request -Raw
        $doc | Should -Not -Match '\{\{'
        $doc | Should -Match ([regex]::Escape('https://app-pdf2md-web-example.azurewebsites.net/.auth/login/aad/callback'))
        $doc | Should -Match ([regex]::Escape('**To do by IT:** Step 2: Create the app registration'))
        $doc | Should -Match ([regex]::Escape('**To do by IT:** Step 3:'))
        $doc | Should -Match ([regex]::Escape('**To do by IT:** Step 4:'))
        $doc | Should -Match ([regex]::Escape('**To do by IT:** Step 5:'))
        $doc | Should -Match 'owner@example.com'
        $calls = Read-AzLog $script:Log | ForEach-Object { ($_.args -join ' ') }
        ($calls | Where-Object { $_ -like 'ad sp *' -or $_ -like 'rest *' }) | Should -BeNullOrEmpty
        (Get-Content $script:Settings -Raw | ConvertFrom-Json).entra.tenantId | Should -Be '11111111-1111-1111-1111-111111111111'
    }

    It 'exits 2 with only the assignment steps when the service principal update is denied' {
        $r = Invoke-ChildScript -Name 'Register-EntraApp.ps1' -ScriptArgs @('-SettingsPath', $script:Settings) -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log; PDF2MD_AZMOCK_DENY = 'ad sp update*;rest --method post*'
        }
        $r.ExitCode | Should -Be 2 -Because $r.Output
        $doc = Get-Content -LiteralPath $script:Request -Raw
        $doc | Should -Not -Match ([regex]::Escape('**To do by IT:** Step 2:'))
        $doc | Should -Match ([regex]::Escape('**To do by IT:** Step 4:'))
        $doc | Should -Match ([regex]::Escape('**To do by IT:** Step 5:'))
        $doc | Should -Match '11111111-1111-1111-1111-111111111111'
        (Get-Content $script:Settings -Raw | ConvertFrom-Json).entra.clientId | Should -Be '11111111-1111-1111-1111-111111111111'
    }

    It 'exits 0 and saves the IDs when every step succeeds' {
        $r = Invoke-ChildScript -Name 'Register-EntraApp.ps1' -ScriptArgs @('-SettingsPath', $script:Settings) -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log
        }
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Entra app ready. Next: Enable-EasyAuth.ps1'
        Test-Path -LiteralPath $script:Request | Should -BeFalse
        $saved = Get-Content $script:Settings -Raw | ConvertFrom-Json
        $saved.entra.tenantId | Should -Be '11111111-1111-1111-1111-111111111111'
        $saved.entra.clientId | Should -Be '11111111-1111-1111-1111-111111111111'

        $log = Read-AzLog $script:Log
        $create = $log | Where-Object { ($_.args -join ' ') -like 'ad app create*' }
        $create | Should -Not -BeNullOrEmpty
        $createArgs = ($create.args -join ' ')
        $createArgs | Should -Match '--sign-in-audience AzureADMyOrg'
        $createArgs | Should -Match '--enable-id-token-issuance true'
        ($create.bodies[0] | ConvertFrom-Json -NoEnumerate | ConvertTo-Json -Depth 5 -Compress) | Should -BeExactly '[{"resourceAppId":"00000003-0000-0000-c000-000000000000","resourceAccess":[{"id":"e1fe6dd8-ba31-4d61-89e7-88639da4683d","type":"Scope"}]}]'
        $assign = $log | Where-Object { ($_.args -join ' ') -like 'rest --method post*' }
        ($assign.args -join ' ') | Should -Match 'servicePrincipals/11111111-1111-1111-1111-111111111113/appRoleAssignedTo'
        ($assign.bodies[0] | ConvertFrom-Json | ConvertTo-Json -Compress) | Should -BeExactly '{"principalId":"11111111-1111-1111-1111-111111111115","resourceId":"11111111-1111-1111-1111-111111111113","appRoleId":"00000000-0000-0000-0000-000000000000"}'
        ($log | Where-Object { ($_.args -join ' ') -like 'ad sp update*' }).args -join ' ' | Should -Match 'appRoleAssignmentRequired=true'
    }

    It 'treats an existing assignment as success and uses the configured group' {
        $responses = Join-Path $script:WorkDir 'responses.json'
        '{"rest --method post*": {"__error": "ERROR: Permission being assigned already exists on the object"}}' | Set-Content -LiteralPath $responses
        $settings = Write-TestSetting -Path (Join-Path $script:WorkDir 'group.json') -Edit { param($o) $o.entra.assignedGroupName = 'PDF2MD Users' }
        $r = Invoke-ChildScript -Name 'Register-EntraApp.ps1' -ScriptArgs @('-SettingsPath', $settings) -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log; PDF2MD_AZMOCK_RESPONSES = $responses
        }
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $calls = Read-AzLog $script:Log | ForEach-Object { ($_.args -join ' ') }
        $calls | Should -Contain 'ad group show --group PDF2MD Users'
    }

    It 'rethrows errors that are not authorization denials (exit 1)' {
        $r = Invoke-ChildScript -Name 'Register-EntraApp.ps1' -ScriptArgs @('-SettingsPath', $script:Settings) -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_FAIL = 'ad app create*'
        }
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'simulated failure'
        Test-Path -LiteralPath $script:Request | Should -BeFalse
    }

    It 'changes nothing with -WhatIf' {
        $r = Invoke-ChildScript -Name 'Register-EntraApp.ps1' -ScriptArgs @('-SettingsPath', $script:Settings, '-WhatIf') -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log
        }
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $calls = Read-AzLog $script:Log | ForEach-Object { ($_.args -join ' ') }
        ($calls | Where-Object { $_ -like 'ad app create*' -or $_ -like 'ad sp *' -or $_ -like 'rest *' }) | Should -BeNullOrEmpty
        (Get-Content $script:Settings -Raw | ConvertFrom-Json).entra.tenantId | Should -Be ''
    }
}

Describe 'Set-InterimIpRestriction.ps1 (child pwsh, mocked az)' {
    BeforeEach {
        $script:WorkDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:WorkDir | Out-Null
        $script:Settings = Write-TestSetting -Path (Join-Path $script:WorkDir 'settings.json') -Edit { param($o) $o.authMode = 'easyauth'; $o.entra.tenantId = $script:TenantGuid; $o.entra.clientId = $script:ClientGuid }
        $script:Log = Join-Path $script:WorkDir 'az.log'
    }

    It 'replaces the interim rules with pdf2md-interim-NN at priority 100+NN' {
        $r = Invoke-ChildScript -Name 'Set-InterimIpRestriction.ps1' -ScriptArgs @('-SettingsPath', $script:Settings, '-Cidr', '203.0.113.0/24,198.51.100.7/32') -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log
        }
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Only these IP ranges can reach the app. Ask IT for the corporate egress ranges; for a personal test, use your own public IP /32.'
        $calls = @(Read-AzLog $script:Log | ForEach-Object { ($_.args -join ' ') })
        $calls | Should -Contain 'webapp config access-restriction remove -g rg-example -n app-pdf2md-web-example --rule-name pdf2md-interim-01'
        $calls | Should -Contain 'webapp config access-restriction add -g rg-example -n app-pdf2md-web-example --rule-name pdf2md-interim-01 --action Allow --ip-address 203.0.113.0/24 --priority 101'
        $calls | Should -Contain 'webapp config access-restriction add -g rg-example -n app-pdf2md-web-example --rule-name pdf2md-interim-02 --action Allow --ip-address 198.51.100.7/32 --priority 102'
        $calls | Should -Contain 'webapp config appsettings set -g rg-example -n app-pdf2md-web-example --settings PDF2MD_AUTH_MODE=none'
        ($calls | Where-Object { $_ -match 'scm' }) | Should -BeNullOrEmpty
        $removeIndex = [array]::IndexOf($calls, 'webapp config access-restriction remove -g rg-example -n app-pdf2md-web-example --rule-name pdf2md-interim-01')
        $addIndex = [array]::IndexOf($calls, 'webapp config access-restriction add -g rg-example -n app-pdf2md-web-example --rule-name pdf2md-interim-01 --action Allow --ip-address 203.0.113.0/24 --priority 101')
        $removeIndex | Should -BeLessThan $addIndex
        $saved = Get-Content $script:Settings -Raw | ConvertFrom-Json
        $saved.authMode | Should -Be 'none'
        @($saved.allowedCidrs) | Should -Be @('203.0.113.0/24', '198.51.100.7/32')
    }

    It 'uses allowedCidrs from the settings file by default' {
        $r = Invoke-ChildScript -Name 'Set-InterimIpRestriction.ps1' -ScriptArgs @('-SettingsPath', $script:Settings) -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log
        }
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $calls = @(Read-AzLog $script:Log | ForEach-Object { ($_.args -join ' ') })
        @($calls | Where-Object { $_ -like 'webapp config access-restriction add*' }) | Should -Be @(
            'webapp config access-restriction add -g rg-example -n app-pdf2md-web-example --rule-name pdf2md-interim-01 --action Allow --ip-address 203.0.113.0/24 --priority 101'
        )
    }
}

Describe 'Deploy-PdfToMarkdownWeb.ps1 (child pwsh, mocked az)' {
    BeforeEach {
        $script:WorkDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:WorkDir | Out-Null
        $script:Settings = Write-TestSetting -Path (Join-Path $script:WorkDir 'settings.json')
        $script:Log = Join-Path $script:WorkDir 'az.log'
        $script:Zip = Build-TestPackage -Root $script:WorkDir -Version '1.2.3'
    }

    It 'deploys in interim mode when an interim rule exists' {
        $r = Invoke-ChildScript -Name 'Deploy-PdfToMarkdownWeb.ps1' -ScriptArgs @('-SettingsPath', $script:Settings, '-PackagePath', $script:Zip, '-SkipHealthCheck') -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log
        }
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $log = Read-AzLog $script:Log
        $calls = @($log | ForEach-Object { ($_.args -join ' ') })
        $calls | Should -Contain ('webapp deploy -g rg-example -n app-pdf2md-web-example --src-path ' + $script:Zip + ' --type zip --clean true --restart true')
        $calls | Should -Contain 'webapp update -g rg-example -n app-pdf2md-web-example --https-only true'
        $calls | Should -Contain ('webapp config appsettings set -g rg-example -n app-pdf2md-web-example --settings ' + ((Get-AppSettingsArgs (Read-Pdf2MdSettings $script:Settings)) -join ' '))
        $patch = $log | Where-Object { ($_.args -join ' ') -like 'rest --method patch*' }
        ($patch.args -join ' ') | Should -Match 'config/web\?api-version=2023-12-01'
        ($patch.bodies[0] | ConvertFrom-Json).properties.appCommandLine | Should -Be 'bash /home/site/wwwroot/startup.sh'
        $r.Output | Should -Match 'Version:\s+1\.2\.3'
    }

    It 'refuses authMode none without an interim rule' {
        $responses = Join-Path $script:WorkDir 'responses.json'
        '{"webapp config access-restriction show*": {"ipSecurityRestrictions": []}}' | Set-Content -LiteralPath $responses
        $r = Invoke-ChildScript -Name 'Deploy-PdfToMarkdownWeb.ps1' -ScriptArgs @('-SettingsPath', $script:Settings, '-PackagePath', $script:Zip, '-SkipHealthCheck') -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log; PDF2MD_AZMOCK_RESPONSES = $responses
        }
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Run Set-InterimIpRestriction.ps1 first'
        $calls = @(Read-AzLog $script:Log | ForEach-Object { ($_.args -join ' ') })
        ($calls | Where-Object { $_ -like 'webapp deploy*' -or $_ -like 'webapp config appsettings set*' }) | Should -BeNullOrEmpty
    }

    It 'refuses a Web App without the Python stack' {
        $responses = Join-Path $script:WorkDir 'responses.json'
        '{"webapp config show*": {"linuxFxVersion": "NODE|22-lts"}}' | Set-Content -LiteralPath $responses
        $r = Invoke-ChildScript -Name 'Deploy-PdfToMarkdownWeb.ps1' -ScriptArgs @('-SettingsPath', $script:Settings, '-PackagePath', $script:Zip, '-SkipHealthCheck') -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_RESPONSES = $responses
        }
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'The Web App must be a Linux Web App with the Python runtime stack'
    }

    It 'refuses a package whose checksum does not match' {
        Set-Content -LiteralPath (Join-Path $script:WorkDir 'SHA256SUMS.txt') -Value "$('a' * 64)  pdf2md-web-1.2.3.zip"
        $r = Invoke-ChildScript -Name 'Deploy-PdfToMarkdownWeb.ps1' -ScriptArgs @('-SettingsPath', $script:Settings, '-PackagePath', $script:Zip, '-SkipHealthCheck') -Environment @{
            HOME = $script:WorkDir
        }
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Checksum mismatch'
    }

    It 'waits for /healthz and reports blocked when Cloud Shell is not allowed' {
        $http = Join-Path $script:WorkDir 'http.json'
        '{"*/healthz": {"status": 403}}' | Set-Content -LiteralPath $http
        $r = Invoke-ChildScript -Name 'Deploy-PdfToMarkdownWeb.ps1' -ScriptArgs @('-SettingsPath', $script:Settings, '-PackagePath', $script:Zip) -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_HTTP = $http
        }
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match ([regex]::Escape('Deployed. Cloud Shell is outside the allowed IP ranges, so open https://app-pdf2md-web-example.azurewebsites.net/healthz in your browser and check that version is 1.2.3.'))
    }
}

Describe 'Enable-EasyAuth.ps1 (child pwsh, mocked az and HTTP)' {
    BeforeEach {
        $script:WorkDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:WorkDir | Out-Null
        $script:Settings = Write-TestSetting -Path (Join-Path $script:WorkDir 'settings.json')
        $script:Log = Join-Path $script:WorkDir 'az.log'
        $script:Http = Join-Path $script:WorkDir 'http.json'
        @'
{
  "*/healthz": {"status": 200, "content": "{\"status\":\"ok\",\"version\":\"1.2.3\"}"},
  "https://app-pdf2md-web-example.azurewebsites.net/": {"status": 302, "location": "https://app-pdf2md-web-example.azurewebsites.net/.auth/login/aad?post_login_redirect_uri=/"}
}
'@ | Set-Content -LiteralPath $script:Http
    }

    It 'configures Easy Auth, switches the auth mode and removes the interim rules' {
        $tenant = '11111111-1111-1111-1111-111111111111'
        $client = '11111111-1111-1111-1111-111111111112'
        $r = Invoke-ChildScript -Name 'Enable-EasyAuth.ps1' -ScriptArgs @('-SettingsPath', $script:Settings, '-TenantId', $tenant, '-ClientId', $client) -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log; PDF2MD_AZMOCK_HTTP = $script:Http
        }
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'AADSTS50105'
        $log = Read-AzLog $script:Log
        $calls = @($log | ForEach-Object { ($_.args -join ' ') })
        $put = $log | Where-Object { ($_.args -join ' ') -like 'rest --method put*' }
        ($put.args -join ' ') | Should -Match 'config/authsettingsV2\?api-version=2023-12-01'
        ($put.bodies[0] | ConvertFrom-Json | ConvertTo-Json -Depth 10) | Should -BeExactly (New-AuthSettingsV2Body -TenantId $tenant -ClientId $client | ConvertTo-Json -Depth 10)
        $calls | Should -Contain 'webapp config appsettings set -g rg-example -n app-pdf2md-web-example --settings PDF2MD_AUTH_MODE=easyauth'
        $calls | Should -Contain 'webapp config access-restriction remove -g rg-example -n app-pdf2md-web-example --rule-name pdf2md-interim-01'
        $calls | Should -Contain 'webapp restart -g rg-example -n app-pdf2md-web-example'
        $saved = Get-Content $script:Settings -Raw | ConvertFrom-Json
        $saved.authMode | Should -Be 'easyauth'
        $saved.entra.clientId | Should -Be $client
    }

    It 'keeps the interim rules with -KeepInterimIpRestriction' {
        $r = Invoke-ChildScript -Name 'Enable-EasyAuth.ps1' -ScriptArgs @('-SettingsPath', $script:Settings, '-TenantId', $script:TenantGuid, '-ClientId', $script:ClientGuid, '-KeepInterimIpRestriction') -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log; PDF2MD_AZMOCK_HTTP = $script:Http
        }
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $calls = @(Read-AzLog $script:Log | ForEach-Object { ($_.args -join ' ') })
        ($calls | Where-Object { $_ -like 'webapp config access-restriction remove*' }) | Should -BeNullOrEmpty
    }

    It 'rejects IDs that are not GUIDs' {
        $r = Invoke-ChildScript -Name 'Enable-EasyAuth.ps1' -ScriptArgs @('-SettingsPath', $script:Settings, '-TenantId', 'contoso', '-ClientId', $script:ClientGuid) -Environment @{
            HOME = $script:WorkDir; PDF2MD_AZMOCK_LOG = $script:Log
        }
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'TenantId must be a real GUID'
        Test-Path -LiteralPath $script:Log | Should -BeFalse
    }
}

Describe 'Repository hygiene for deploy/' {
    It 'every file is pure ASCII' {
        $files = Get-ChildItem -Path (Join-Path $PSScriptRoot '..') -Recurse -File
        foreach ($f in $files) {
            $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
            @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0 -Because "$($f.Name) must be ASCII"
        }
    }

    It 'contains no GUID other than the zero GUID, the Graph IDs and 1111... test IDs' {
        $allowed = @('00000000-0000-0000-0000-000000000000', '00000003-0000-0000-c000-000000000000', 'e1fe6dd8-ba31-4d61-89e7-88639da4683d')
        $files = Get-ChildItem -Path (Join-Path $PSScriptRoot '..') -Recurse -File
        foreach ($f in $files) {
            $found = [regex]::Matches((Get-Content -LiteralPath $f.FullName -Raw), '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') | ForEach-Object { $_.Value }
            foreach ($g in $found) {
                ($g -in $allowed -or $g -like '11111111-1111-1111-1111-11111111111?') | Should -BeTrue -Because "$g in $($f.Name)"
            }
        }
    }
}
