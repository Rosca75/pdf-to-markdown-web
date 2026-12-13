#Requires -Version 7.2
<#
.SYNOPSIS
    Shared helpers for the pdf-to-markdown-web Azure Cloud Shell scripts.

.DESCRIPTION
    Every call to the Azure CLI goes through Invoke-Az, so the Pester tests only
    have to mock that one function. The other functions are pure (they build
    request bodies, validate settings, compare checksums) or wrap a single
    HTTP probe.

    Test hook: when the environment variable PDF2MD_DEPLOY_TEST_MOCK equals '1',
    this module dot-sources ../../tests/AzMock.ps1 (relative to this file), which
    replaces Invoke-Az (and optionally Invoke-WebRequest) with test doubles. The
    hook is inert in the Cloud Shell bundle, which does not ship the tests.
#>

Set-StrictMode -Version Latest

$script:GuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
$script:InterimRulePrefix = 'pdf2md-interim-'
$script:ApiVersion = '2023-12-01'

function Invoke-Az {
    <#
    .SYNOPSIS
        Runs the Azure CLI and returns its parsed JSON output.
    .DESCRIPTION
        Runs "az <Arguments> --only-show-errors --output json". A non-zero exit
        code throws an error that includes the command and its stderr. Otherwise
        the JSON output is parsed and written to the pipeline (arrays are
        enumerated, so wrap calls that return lists in @()).
    .PARAMETER Arguments
        The az arguments, for example @('webapp', 'show', '-g', 'rg', '-n', 'app').
    .PARAMETER Raw
        Return the output text instead of parsed JSON.
    .EXAMPLE
        $site = Invoke-Az -Arguments @('webapp', 'show', '-g', 'rg-example', '-n', 'app-example')
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string[]]$Arguments,

        [switch]$Raw
    )

    $allArgs = @($Arguments) + @('--only-show-errors', '--output', 'json')
    Write-Verbose ("az " + ($Arguments -join ' '))
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $out = & az @allArgs 2> $errFile
        $exitCode = $LASTEXITCODE
        $stderr = (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue)
    }
    finally {
        Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
    }
    if ($exitCode -ne 0) {
        if ([string]::IsNullOrWhiteSpace($stderr)) { $stderr = '(no error output)' }
        throw ("az {0} failed (exit code {1}): {2}" -f ($Arguments -join ' '), $exitCode, $stderr.Trim())
    }
    $text = (@($out) -join "`n")
    if ($Raw) { return $text }
    if ([string]::IsNullOrWhiteSpace($text)) { return }
    $text | ConvertFrom-Json -Depth 64
}

function Get-Pdf2MdValue {
    <#
    .SYNOPSIS
        Reads a dotted property path from a JSON object without tripping StrictMode.
    .DESCRIPTION
        Returns $null when any segment of the path is missing. Works with
        PSCustomObject and dictionaries.
    .PARAMETER InputObject
        The object to read.
    .PARAMETER Path
        A dotted path such as 'properties.platform.enabled'.
    .EXAMPLE
        Get-Pdf2MdValue -InputObject $auth -Path 'properties.platform.enabled'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)]
        [AllowNull()]
        [object]$InputObject,

        [Parameter(Mandatory, Position = 1)]
        [string]$Path
    )

    $current = $InputObject
    foreach ($part in $Path.Split('.')) {
        if ($null -eq $current) { return $null }
        if ($current -is [System.Collections.IDictionary]) {
            if (-not $current.Contains($part)) { return $null }
            $current = $current[$part]
        }
        else {
            $prop = $current.PSObject.Properties[$part]
            if ($null -eq $prop) { return $null }
            $current = $prop.Value
        }
    }
    return $current
}

function Test-Pdf2MdGuid {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Value)
    return ($null -ne $Value) -and ($Value -match $script:GuidPattern)
}

function Test-Pdf2MdCidr {
    <#
    .SYNOPSIS
        Returns $true for an IPv4 or IPv6 CIDR such as 203.0.113.0/24.
    .PARAMETER Value
        The string to check.
    .EXAMPLE
        Test-Pdf2MdCidr -Value '203.0.113.0/24'
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    $parts = $Value.Split('/')
    if ($parts.Count -ne 2) { return $false }
    $prefix = 0
    if (-not [int]::TryParse($parts[1], [ref]$prefix)) { return $false }
    if ($parts[0] -match '^\d{1,3}(\.\d{1,3}){3}$') {
        foreach ($octet in $parts[0].Split('.')) {
            if ([int]$octet -gt 255) { return $false }
        }
        return ($prefix -ge 0 -and $prefix -le 32)
    }
    if ($parts[0].Contains(':')) {
        $ip = $null
        if (-not [System.Net.IPAddress]::TryParse($parts[0], [ref]$ip)) { return $false }
        return ($prefix -ge 0 -and $prefix -le 128)
    }
    return $false
}

function Resolve-Pdf2MdPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Read-Pdf2MdSettings {
    <#
    .SYNOPSIS
        Loads and validates the deployment settings file.
    .DESCRIPTION
        Checks the required keys and their formats (GUIDs, CIDRs, authMode in
        {none, easyauth}, positive limits). All problems are reported together;
        each message names the offending key.
    .PARAMETER Path
        Path of the settings file, for example ~/pdf2md-web.settings.json.
    .EXAMPLE
        $settings = Read-Pdf2MdSettings -Path ~/pdf2md-web.settings.json
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Name mandated by the migration plan (section 10.1); the file holds a set of settings.')]
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][string]$Path)

    $full = Resolve-Pdf2MdPath -Path $Path
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        throw "Settings file not found: $full. Copy pdf2md-web.settings.example.json to ~/pdf2md-web.settings.json and edit it."
    }
    try {
        $settings = Get-Content -LiteralPath $full -Raw | ConvertFrom-Json -Depth 32
    }
    catch {
        throw "Settings file $full is not valid JSON: $($_.Exception.Message)"
    }
    if ($null -eq $settings -or $settings -isnot [System.Management.Automation.PSCustomObject]) {
        throw "Settings file $full must contain a JSON object."
    }

    $problems = [System.Collections.Generic.List[string]]::new()

    $sub = Get-Pdf2MdValue $settings 'subscriptionId'
    if (-not (Test-Pdf2MdGuid ([string]$sub))) {
        $problems.Add("key 'subscriptionId' is required and must be a GUID (got '$sub')")
    }
    foreach ($key in @('resourceGroup', 'webAppName')) {
        $value = Get-Pdf2MdValue $settings $key
        if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) {
            $problems.Add("key '$key' is required and must be a non-empty string")
        }
    }
    $appName = Get-Pdf2MdValue $settings 'webAppName'
    if ($appName -is [string] -and $appName -and $appName -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,58}[A-Za-z0-9]$') {
        $problems.Add("key 'webAppName' must be a valid App Service name (letters, digits and hyphens, 2 to 60 characters)")
    }

    $authMode = Get-Pdf2MdValue $settings 'authMode'
    if ($authMode -notin @('none', 'easyauth')) {
        $problems.Add("key 'authMode' must be 'none' or 'easyauth' (got '$authMode')")
    }

    if ($null -eq $settings.PSObject.Properties['allowedCidrs']) {
        $problems.Add("key 'allowedCidrs' is required (a list of CIDRs, may be empty)")
    }
    else {
        foreach ($cidr in @(Get-Pdf2MdValue $settings 'allowedCidrs')) {
            if ($null -eq $cidr) { continue }
            if (-not (Test-Pdf2MdCidr ([string]$cidr))) {
                $problems.Add("key 'allowedCidrs' contains '$cidr', which is not a CIDR such as 203.0.113.0/24")
            }
        }
    }

    $entra = Get-Pdf2MdValue $settings 'entra'
    if ($null -eq $entra -or $entra -isnot [System.Management.Automation.PSCustomObject]) {
        $problems.Add("key 'entra' is required and must be an object")
    }
    else {
        foreach ($key in @('tenantId', 'clientId')) {
            $value = [string](Get-Pdf2MdValue $entra $key)
            if ($null -eq $entra.PSObject.Properties[$key]) {
                $problems.Add("key 'entra.$key' is required (use an empty string until it is known)")
            }
            elseif ($value -ne '' -and -not (Test-Pdf2MdGuid $value)) {
                $problems.Add("key 'entra.$key' must be empty or a GUID (got '$value')")
            }
            elseif ($authMode -eq 'easyauth' -and $value -eq '') {
                $problems.Add("key 'entra.$key' is required when authMode is 'easyauth'")
            }
        }
        $display = Get-Pdf2MdValue $entra 'appDisplayName'
        if ($display -isnot [string] -or [string]::IsNullOrWhiteSpace($display)) {
            $problems.Add("key 'entra.appDisplayName' is required and must be a non-empty string")
        }
        $group = Get-Pdf2MdValue $entra 'assignedGroupName'
        if ($null -eq $entra.PSObject.Properties['assignedGroupName'] -or $group -isnot [string]) {
            $problems.Add("key 'entra.assignedGroupName' is required (a group name, or an empty string to assign yourself)")
        }
    }

    $limits = Get-Pdf2MdValue $settings 'limits'
    if ($null -eq $limits -or $limits -isnot [System.Management.Automation.PSCustomObject]) {
        $problems.Add("key 'limits' is required and must be an object")
    }
    else {
        $minimums = [ordered]@{
            maxUploadBytes     = 1
            maxConcurrent      = 1
            maxQueued          = 0
            maxPerUser         = 1
            convertTimeoutSecs = 10
        }
        foreach ($key in $minimums.Keys) {
            $value = Get-Pdf2MdValue $limits $key
            $isInt = ($value -is [int] -or $value -is [long])
            if (-not $isInt -or $value -lt $minimums[$key]) {
                $problems.Add("key 'limits.$key' must be an integer >= $($minimums[$key]) (got '$value')")
            }
        }
    }

    if ($problems.Count -gt 0) {
        throw ("Settings file $full is invalid:`n - " + ($problems -join "`n - "))
    }
    return $settings
}

function Save-Pdf2MdSettings {
    <#
    .SYNOPSIS
        Writes the settings object back to its JSON file (UTF-8, no BOM).
    .PARAMETER Settings
        The settings object returned by Read-Pdf2MdSettings.
    .PARAMETER Path
        Destination path.
    .EXAMPLE
        Save-Pdf2MdSettings -Settings $settings -Path ~/pdf2md-web.settings.json
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Name mandated by the migration plan (section 10.1); the file holds a set of settings.')]
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)][object]$Settings,
        [Parameter(Mandatory, Position = 1)][string]$Path
    )
    $full = Resolve-Pdf2MdPath -Path $Path
    if ($PSCmdlet.ShouldProcess($full, 'Save settings')) {
        $json = ConvertTo-Json -InputObject $Settings -Depth 10
        Set-Content -LiteralPath $full -Value $json -Encoding utf8NoBOM -WhatIf:$false
    }
}

function Write-JsonTempFile {
    <#
    .SYNOPSIS
        Serializes an object to a new temporary JSON file and returns its path.
    .DESCRIPTION
        Every "az rest --body" and "--required-resource-accesses" argument uses
        @<file> instead of inline JSON, which avoids PowerShell quoting issues.
        The caller deletes the file when done.
    .PARAMETER InputObject
        The object to serialize (arrays stay arrays).
    .EXAMPLE
        $file = Write-JsonTempFile -InputObject (New-WebConfigBody)
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][object]$InputObject)

    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("pdf2md-" + [guid]::NewGuid().ToString('N') + '.json')
    $json = ConvertTo-Json -InputObject $InputObject -Depth 20
    [System.IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
    return $path
}

function Get-SiteId {
    <#
    .SYNOPSIS
        Returns the ARM resource ID of the Web App.
    .PARAMETER Settings
        The settings object.
    .EXAMPLE
        Get-SiteId -Settings $settings
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][object]$Settings)
    return "/subscriptions/$($Settings.subscriptionId)/resourceGroups/$($Settings.resourceGroup)/providers/Microsoft.Web/sites/$($Settings.webAppName)"
}

function Get-ArmUri {
    <#
    .SYNOPSIS
        Returns https://management.azure.com<siteId>/<Suffix>?api-version=2023-12-01.
    .PARAMETER Settings
        The settings object.
    .PARAMETER Suffix
        For example 'config/web' or 'config/authsettingsV2'.
    .EXAMPLE
        Get-ArmUri -Settings $settings -Suffix 'config/web'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][object]$Settings,
        [Parameter(Mandatory, Position = 1)][string]$Suffix
    )
    return "https://management.azure.com$(Get-SiteId $Settings)/$($Suffix)?api-version=$($script:ApiVersion)"
}

function New-WebConfigBody {
    <#
    .SYNOPSIS
        Builds the PATCH body for the site's config/web resource.
    .DESCRIPTION
        Pure function: it only returns a hashtable.
    .EXAMPLE
        New-WebConfigBody | ConvertTo-Json -Depth 10
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Pure function: builds an object, changes no state.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()
    return [ordered]@{
        properties = [ordered]@{
            appCommandLine = 'bash /home/site/wwwroot/startup.sh'
            alwaysOn       = $true
            http20Enabled  = $true
            minTlsVersion  = '1.2'
            ftpsState      = 'Disabled'
            healthCheckPath = '/healthz'
        }
    }
}

function New-AuthSettingsV2Body {
    <#
    .SYNOPSIS
        Builds the PUT body for config/authsettingsV2 (Easy Auth, Entra ID, ID tokens only).
    .DESCRIPTION
        Pure function. There is deliberately no clientSecretSettingName: without a
        secret, Easy Auth uses the OpenID Connect ID-token flow.
    .PARAMETER TenantId
        Directory (tenant) ID.
    .PARAMETER ClientId
        Application (client) ID of the app registration.
    .EXAMPLE
        New-AuthSettingsV2Body -TenantId $tenant -ClientId $client
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Pure function: builds an object, changes no state.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$TenantId,
        [Parameter(Mandatory, Position = 1)][string]$ClientId
    )
    if (-not (Test-Pdf2MdGuid $TenantId)) { throw "TenantId must be a GUID (got '$TenantId')." }
    if (-not (Test-Pdf2MdGuid $ClientId)) { throw "ClientId must be a GUID (got '$ClientId')." }

    return [ordered]@{
        properties = [ordered]@{
            platform          = [ordered]@{ enabled = $true; runtimeVersion = '~1' }
            globalValidation  = [ordered]@{
                requireAuthentication       = $true
                unauthenticatedClientAction = 'RedirectToLoginPage'
                redirectToProvider          = 'azureactivedirectory'
                excludedPaths               = @('/healthz')
            }
            identityProviders = [ordered]@{
                azureActiveDirectory = [ordered]@{
                    enabled      = $true
                    registration = [ordered]@{
                        openIdIssuer = "https://login.microsoftonline.com/$TenantId/v2.0"
                        clientId     = $ClientId
                    }
                    validation   = [ordered]@{ allowedAudiences = @($ClientId) }
                }
            }
            login             = [ordered]@{
                tokenStore                    = [ordered]@{ enabled = $false }
                preserveUrlFragmentsForLogins = $false
                cookieExpiration              = [ordered]@{ convention = 'FixedTime'; timeToExpiration = '08:00:00' }
            }
            httpSettings      = [ordered]@{ requireHttps = $true; forwardProxy = [ordered]@{ convention = 'NoProxy' } }
        }
    }
}

function Get-AppSettingsArgs {
    <#
    .SYNOPSIS
        Returns the app settings as K=V strings for "az webapp config appsettings set --settings".
    .PARAMETER Settings
        The settings object.
    .EXAMPLE
        Get-AppSettingsArgs -Settings $settings
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Name mandated by the migration plan (section 10.1).')]
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory, Position = 0)][object]$Settings)

    $limits = $Settings.limits
    return [string[]]@(
        'SCM_DO_BUILD_DURING_DEPLOYMENT=false'
        'ENABLE_ORYX_BUILD=false'
        'WEBSITES_PORT=8000'
        "PDF2MD_AUTH_MODE=$($Settings.authMode)"
        "PDF2MD_MAX_UPLOAD_BYTES=$($limits.maxUploadBytes)"
        "PDF2MD_MAX_CONCURRENT=$($limits.maxConcurrent)"
        "PDF2MD_MAX_QUEUED=$($limits.maxQueued)"
        "PDF2MD_MAX_PER_USER=$($limits.maxPerUser)"
        "PDF2MD_CONVERT_TIMEOUT_SECS=$($limits.convertTimeoutSecs)"
        'RUST_LOG=info'
    )
}

function Get-AccessRestrictionRule {
    <#
    .SYNOPSIS
        Returns the main-site IP rules from "az webapp config access-restriction show" output.
    .DESCRIPTION
        Accepts either the full show output (with ipSecurityRestrictions) or an
        array of rules. With -InterimOnly, returns only Allow rules whose name
        starts with pdf2md-interim-.
    .PARAMETER Restrictions
        The show output or a rule list.
    .PARAMETER InterimOnly
        Only return the interim Allow rules created by Set-InterimIpRestriction.ps1.
    .EXAMPLE
        Get-AccessRestrictionRule -Restrictions $r -InterimOnly
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][AllowNull()][object]$Restrictions,
        [switch]$InterimOnly
    )
    if ($null -eq $Restrictions) { return }
    $rules = $Restrictions
    $nested = $null
    if ($Restrictions -isnot [array]) {
        $nested = Get-Pdf2MdValue $Restrictions 'ipSecurityRestrictions'
        if ($null -ne $nested -or $null -ne $Restrictions.PSObject.Properties['ipSecurityRestrictions']) {
            $rules = $nested
        }
    }
    foreach ($rule in @($rules)) {
        if ($null -eq $rule) { continue }
        if ($InterimOnly) {
            $name = [string](Get-Pdf2MdValue $rule 'name')
            $action = [string](Get-Pdf2MdValue $rule 'action')
            if (-not ($name.StartsWith($script:InterimRulePrefix, [StringComparison]::OrdinalIgnoreCase) -and $action -eq 'Allow')) {
                continue
            }
        }
        $rule
    }
}

function Assert-DeploymentSafe {
    <#
    .SYNOPSIS
        Refuses a deployment that would leave the app unprotected.
    .DESCRIPTION
        Pure function. 'none' requires at least one Allow rule named
        pdf2md-interim-*; 'easyauth' requires Easy Auth enabled with
        authentication required. Throws with remediation text otherwise.
    .PARAMETER AuthMode
        'none' or 'easyauth'.
    .PARAMETER Restrictions
        Output of "az webapp config access-restriction show".
    .PARAMETER AuthSettings
        The config/authsettingsV2 resource.
    .EXAMPLE
        Assert-DeploymentSafe -AuthMode none -Restrictions $r -AuthSettings $a
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$AuthMode,
        [Parameter(Position = 1)][AllowNull()][object]$Restrictions,
        [Parameter(Position = 2)][AllowNull()][object]$AuthSettings
    )
    switch ($AuthMode) {
        'none' {
            $interim = @(Get-AccessRestrictionRule -Restrictions $Restrictions -InterimOnly)
            if ($interim.Count -lt 1) {
                throw ("Refusing to deploy with authMode 'none': the Web App has no IP access restriction " +
                    "Allow rule named pdf2md-interim-*, so the app would be open to the internet. " +
                    "Run Set-InterimIpRestriction.ps1 first.")
            }
        }
        'easyauth' {
            $enabled = Get-Pdf2MdValue $AuthSettings 'properties.platform.enabled'
            $required = Get-Pdf2MdValue $AuthSettings 'properties.globalValidation.requireAuthentication'
            if (-not ($enabled -eq $true -and $required -eq $true)) {
                throw ("Refusing to deploy with authMode 'easyauth': App Service authentication (Easy Auth) is not " +
                    "enabled with authentication required on the Web App, so the app would answer 503 auth_not_configured. " +
                    "Run Enable-EasyAuth.ps1 first.")
            }
        }
        default { throw "Unknown authMode '$AuthMode' (expected 'none' or 'easyauth')." }
    }
}

function Test-PackageChecksum {
    <#
    .SYNOPSIS
        Checks the app zip against its line in SHA256SUMS.txt.
    .DESCRIPTION
        Returns $true when the SHA-256 of the zip matches the entry whose file
        name (leaf) equals the zip's file name, $false on a mismatch or a missing
        entry. Throws when either file does not exist.
    .PARAMETER ZipPath
        The app zip.
    .PARAMETER SumsPath
        A sha256sum-format file.
    .EXAMPLE
        Test-PackageChecksum -ZipPath ../app/pdf2md-web-1.0.0.zip -SumsPath ../SHA256SUMS.txt
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ZipPath,
        [Parameter(Mandatory, Position = 1)][string]$SumsPath
    )
    $zip = Resolve-Pdf2MdPath -Path $ZipPath
    $sums = Resolve-Pdf2MdPath -Path $SumsPath
    if (-not (Test-Path -LiteralPath $zip -PathType Leaf)) { throw "Package not found: $zip" }
    if (-not (Test-Path -LiteralPath $sums -PathType Leaf)) { throw "Checksum file not found: $sums" }

    $name = [System.IO.Path]::GetFileName($zip)
    $expected = $null
    foreach ($line in Get-Content -LiteralPath $sums) {
        if ($line -match '^\s*([0-9A-Fa-f]{64})\s+\*?(.+?)\s*$') {
            $entry = [System.IO.Path]::GetFileName(($Matches[2] -replace '\\', '/'))
            if ($entry -eq $name) { $expected = $Matches[1]; break }
        }
    }
    if ($null -eq $expected) {
        Write-Warning "$sums has no entry for $name."
        return $false
    }
    $actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    return ($actual -eq $expected)
}

function Get-PackageVersion {
    <#
    .SYNOPSIS
        Reads the version (first line of the VERSION entry) from the app zip.
    .PARAMETER ZipPath
        The app zip.
    .EXAMPLE
        Get-PackageVersion -ZipPath ../app/pdf2md-web-1.0.0.zip
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][string]$ZipPath)

    $full = Resolve-Pdf2MdPath -Path $ZipPath
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($full)
    try {
        $entry = $archive.Entries | Where-Object { $_.FullName -in @('VERSION', './VERSION') } | Select-Object -First 1
        if ($null -eq $entry) { throw "The package $full has no VERSION file at its root." }
        $reader = [System.IO.StreamReader]::new($entry.Open())
        try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
    }
    finally {
        $archive.Dispose()
    }
    $version = (($text -split "`r?`n")[0]).Trim()
    if (-not $version) { throw "The VERSION file in $full is empty." }
    return $version
}

function Get-InterimIpRule {
    <#
    .SYNOPSIS
        Computes the interim Allow rules: pdf2md-interim-NN at priority 100+NN.
    .PARAMETER Cidr
        One to 99 CIDRs, in order.
    .EXAMPLE
        Get-InterimIpRule -Cidr '203.0.113.0/24', '198.51.100.7/32'
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][string[]]$Cidr)

    if ($Cidr.Count -lt 1 -or $Cidr.Count -gt 99) { throw "Between 1 and 99 CIDRs are required (got $($Cidr.Count))." }
    $i = 0
    foreach ($c in $Cidr) {
        $i++
        if (-not (Test-Pdf2MdCidr $c)) { throw "'$c' is not a CIDR such as 203.0.113.0/24." }
        [pscustomobject]@{
            Name     = '{0}{1:D2}' -f $script:InterimRulePrefix, $i
            Priority = 100 + $i
            Cidr     = $c
        }
    }
}

function Test-AzAuthorizationDenied {
    <#
    .SYNOPSIS
        Returns $true when an error message means the caller lacks directory rights.
    .PARAMETER Message
        The error message.
    .EXAMPLE
        Test-AzAuthorizationDenied -Message $_.Exception.Message
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Message)
    return ($Message -match 'Authorization_RequestDenied|Insufficient privileges|Forbidden')
}

function Get-HealthzUri {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$HostName)
    if ($HostName -match '^https?://') { return $HostName }
    return "https://$HostName/healthz"
}

function Get-HeaderValue {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Headers, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Headers) { return $null }
    foreach ($key in @($Headers.Keys)) {
        if ([string]$key -eq $Name) { return [string](@($Headers[$key])[0]) }
    }
    return $null
}

function Wait-Healthz {
    <#
    .SYNOPSIS
        Polls /healthz until it reports the expected version.
    .DESCRIPTION
        Returns 'ok' when the version matches, 'blocked' on HTTP 403 (the IP
        restriction does not allow Cloud Shell). Throws when the timeout expires,
        naming the version seen if the site answered with another one.
    .PARAMETER HostName
        The default host name, or the full healthz URL.
    .PARAMETER ExpectedVersion
        The version from the package's VERSION file.
    .PARAMETER TimeoutSeconds
        Give up after this many seconds (default 300).
    .PARAMETER IntervalSeconds
        Wait between attempts (default 5).
    .EXAMPLE
        Wait-Healthz -HostName app-example.azurewebsites.net -ExpectedVersion 1.0.0
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$HostName,
        [Parameter(Mandatory, Position = 1)][string]$ExpectedVersion,
        [int]$TimeoutSeconds = 300,
        [int]$IntervalSeconds = 5
    )
    $uri = Get-HealthzUri -HostName $HostName
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $last = 'no response'
    $seenVersion = $null
    while ($true) {
        try {
            $response = Invoke-WebRequest -Uri $uri -Method Get -SkipHttpErrorCheck -MaximumRedirection 0 -TimeoutSec 15 -ErrorAction Stop
            $code = [int]$response.StatusCode
            if ($code -eq 403) { return 'blocked' }
            if ($code -eq 200) {
                $body = [string]$response.Content | ConvertFrom-Json
                $seenVersion = [string](Get-Pdf2MdValue $body 'version')
                if ($seenVersion -eq $ExpectedVersion) { return 'ok' }
                $last = "version $seenVersion"
            }
            else {
                $last = "HTTP $code"
            }
        }
        catch {
            $last = $_.Exception.Message
        }
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Seconds $IntervalSeconds
    }
    if ($seenVersion) {
        throw "Version mismatch on ${uri}: expected $ExpectedVersion, the site still reports $seenVersion after $TimeoutSeconds s. Check the deployment log (az webapp log tail)."
    }
    throw "Timed out after $TimeoutSeconds s waiting for $uri (last result: $last). See docs/runbooks/04-troubleshooting.md."
}

function Wait-EasyAuthReady {
    <#
    .SYNOPSIS
        Waits until /healthz answers 200 and / redirects to the Entra sign-in.
    .DESCRIPTION
        Returns 'ok', or 'blocked' when /healthz answers 403 (IP restriction kept
        and Cloud Shell outside the allowed ranges). Throws on timeout.
    .PARAMETER HostName
        The site's default host name.
    .PARAMETER TimeoutSeconds
        Give up after this many seconds (default 180).
    .PARAMETER IntervalSeconds
        Wait between attempts (default 10).
    .EXAMPLE
        Wait-EasyAuthReady -HostName app-example.azurewebsites.net
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$HostName,
        [int]$TimeoutSeconds = 180,
        [int]$IntervalSeconds = 10
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $last = 'no response'
    while ($true) {
        try {
            $health = Invoke-WebRequest -Uri "https://$HostName/healthz" -Method Get -SkipHttpErrorCheck -MaximumRedirection 0 -TimeoutSec 15 -ErrorAction Stop
            $healthCode = [int]$health.StatusCode
            if ($healthCode -eq 403) { return 'blocked' }
            if ($healthCode -ne 200) {
                $last = "/healthz answered HTTP $healthCode"
            }
            else {
                $root = Invoke-WebRequest -Uri "https://$HostName/" -Method Get -SkipHttpErrorCheck -MaximumRedirection 0 -TimeoutSec 15 -ErrorAction Stop
                $rootCode = [int]$root.StatusCode
                $location = Get-HeaderValue -Headers $root.Headers -Name 'Location'
                $okLocation = $location -and (
                    $location.StartsWith("https://$HostName/.auth/login/aad", [StringComparison]::OrdinalIgnoreCase) -or
                    $location.StartsWith('https://login.microsoftonline.com/', [StringComparison]::OrdinalIgnoreCase))
                if ($rootCode -eq 302 -and $okLocation) { return 'ok' }
                $last = "/ answered HTTP $rootCode (Location: $location)"
            }
        }
        catch {
            $last = $_.Exception.Message
        }
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Seconds $IntervalSeconds
    }
    throw "Easy Auth not verified after $TimeoutSeconds s on https://$HostName/ (last result: $last). See docs/runbooks/04-troubleshooting.md."
}

function New-EntraRequestDocument {
    <#
    .SYNOPSIS
        Fills in the IT admin request template and writes it to OutPath.
    .DESCRIPTION
        Replaces {{KEY}} placeholders with the matching entries of Values and
        {{DENIED_STEPS}} with a checklist built from FailedSteps. {{DATE}}
        defaults to today. Throws if a placeholder is left unfilled.
    .PARAMETER Values
        Hashtable with HOST, GROUP_OR_USER, REQUESTER_UPN and optionally DATE.
    .PARAMETER FailedSteps
        The steps the script could not perform, one string each.
    .PARAMETER TemplatePath
        The template file (templates/entra-request.md.tmpl).
    .PARAMETER OutPath
        The document to write.
    .EXAMPLE
        New-EntraRequestDocument -Values @{ HOST = 'app.azurewebsites.net'; GROUP_OR_USER = 'g'; REQUESTER_UPN = 'me@example.com' } -FailedSteps @('Create the app registration') -TemplatePath ./templates/entra-request.md.tmpl -OutPath ~/pdf2md-web-entra-request.md
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$Values,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$FailedSteps,
        [Parameter(Mandatory, Position = 2)][string]$TemplatePath,
        [Parameter(Mandatory, Position = 3)][string]$OutPath
    )
    $template = Resolve-Pdf2MdPath -Path $TemplatePath
    if (-not (Test-Path -LiteralPath $template -PathType Leaf)) { throw "Template not found: $template" }
    $text = Get-Content -LiteralPath $template -Raw

    $map = @{}
    foreach ($key in $Values.Keys) { $map[[string]$key] = [string]$Values[$key] }
    if (-not $map.ContainsKey('DATE')) { $map['DATE'] = (Get-Date -Format 'yyyy-MM-dd') }
    if ($FailedSteps.Count -gt 0) {
        $map['DENIED_STEPS'] = (($FailedSteps | ForEach-Object { "- [ ] **To do by IT:** $_" }) -join "`n")
    }
    else {
        $map['DENIED_STEPS'] = '- (none: the script completed every step)'
    }
    foreach ($key in $map.Keys) {
        $text = $text.Replace('{{' + $key + '}}', $map[$key])
    }
    $left = @([regex]::Matches($text, '\{\{[A-Z_]+\}\}') | ForEach-Object { $_.Value } | Sort-Object -Unique)
    if ($left.Count -gt 0) { throw "Template placeholders without a value: $($left -join ', ')" }

    $out = Resolve-Pdf2MdPath -Path $OutPath
    if ($PSCmdlet.ShouldProcess($out, 'Write the Entra request document')) {
        [System.IO.File]::WriteAllText($out, $text, [System.Text.UTF8Encoding]::new($false))
    }
    return $out
}

# Test hook (section 10.5 of the migration plan): replace Invoke-Az with the mock.
if ($env:PDF2MD_DEPLOY_TEST_MOCK -eq '1') {
    $azMockPath = Join-Path $PSScriptRoot '../../tests/AzMock.ps1'
    if (-not (Test-Path -LiteralPath $azMockPath -PathType Leaf)) {
        throw "PDF2MD_DEPLOY_TEST_MOCK=1 but $azMockPath does not exist."
    }
    . $azMockPath
}

Export-ModuleMember -Function @(
    'Invoke-Az'
    'Get-Pdf2MdValue'
    'Test-Pdf2MdGuid'
    'Test-Pdf2MdCidr'
    'Read-Pdf2MdSettings'
    'Save-Pdf2MdSettings'
    'Write-JsonTempFile'
    'Get-SiteId'
    'Get-ArmUri'
    'New-WebConfigBody'
    'New-AuthSettingsV2Body'
    'Get-AppSettingsArgs'
    'Get-AccessRestrictionRule'
    'Assert-DeploymentSafe'
    'Test-PackageChecksum'
    'Get-PackageVersion'
    'Get-InterimIpRule'
    'Test-AzAuthorizationDenied'
    'Wait-Healthz'
    'Wait-EasyAuthReady'
    'New-EntraRequestDocument'
)
