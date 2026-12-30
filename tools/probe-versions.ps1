#requires -Version 7
<#
probe-versions.ps1 - build the ENV v1 version probe JSON for one OS from apps.csv.

Usage:
  pwsh ./tools/probe-versions.ps1 -AppsCsv <path> -Os <win|macos> -OutputPath <path>

The target list is projected at runtime from apps.csv (enabled=y rows for the selected OS);
there is no hand-maintained app list in this repository.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$AppsCsv,
    [Parameter(Mandatory = $true)]
    [ValidateSet('win', 'macos')]
    [string]$Os,
    [Parameter(Mandatory = $true)]
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$AppsHeader = 'app_id,name,os,manager,package,bucket,scope,enabled,version,selfupdate,note'
$UtcFormat = 'yyyy-MM-ddTHH:mm:ssZ'
$VersionFormatRegex = '^[A-Za-z0-9][A-Za-z0-9._+-]*$'
$RequestTimeoutSec = 20
$script:Token = if ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } elseif ($env:GH_TOKEN) { $env:GH_TOKEN } else { $null }
$script:GhHeaders = @{ 'User-Agent' = 'scoop-custom-probe'; 'Accept' = 'application/vnd.github+json' }
if ($script:Token) { $script:GhHeaders.Authorization = "Bearer $($script:Token)" }
$script:PlainHeaders = @{ 'User-Agent' = 'scoop-custom-probe' }
$script:HtmlHeaders = @{ 'User-Agent' = 'scoop-custom-probe'; 'Accept' = 'text/html,application/xhtml+xml' }

$BucketSources = @{
    'main'   = @{ Owner = 'ScoopInstaller'; Repo = 'Main'; Branches = @('master', 'main') }
    'extras' = @{ Owner = 'ScoopInstaller'; Repo = 'Extras'; Branches = @('master', 'main') }
    'arke'   = @{ Owner = 'Koimsurai'; Repo = 'scoop-bucket'; Branches = @('master', 'main') }
    'custom' = @{ Owner = 'MarkqjlQ'; Repo = 'scoop-custom'; Branches = @('main', 'master') }
    'extras-plus' = @{ Owner = 'Scoopforge'; Repo = 'Extras-Plus'; Branches = @('master', 'main') }
}

# Official stable-channel resolvers for apps whose homepage is not a GitHub repository.
# Each entry only pins the official endpoint and extraction rule; versions are always fetched live.
$UpstreamResolvers = @{
    'opencode'          = @{ Kind = 'json'; Url = 'https://opencode.ai/update/api/latest/cli/opencode'; JsonPath = '$.version'; Note = 'app_upstream via official opencode update API' }
    'opencode-desktop'  = @{ Kind = 'json'; Url = 'https://opencode.ai/update/api/latest/desktop/opencode'; JsonPath = '$.version'; Note = 'app_upstream via official opencode update API' }
    'tinymediamanager'  = @{ Kind = 'text'; Url = 'https://release.tinymediamanager.org/download_v5.html'; Regex = 'tinyMediaManager-(\d+(?:\.\d+)+)-Setup\.exe'; Note = 'app_upstream via official tinyMediaManager release site' }
    'zspace'            = @{ Kind = 'json'; Url = 'https://upgrade.zenithspace.net/upgrade_server/v2/check_upgrade?app_id=APP_ZSPACE_DESKTOP_WIN&app_version=V0.0.0&nas_id=&plat=app&channel=zspace&skip_app_sync_upgrade=1'; JsonPath = '$.data.app_version'; Note = 'app_upstream via official zspace check_upgrade API' }
    'geekuninstaller'   = @{ Kind = 'text'; Url = 'https://geekuninstaller.com/download'; Regex = '<b>(\d+(?:\.\d+)+)'; Note = 'app_upstream via official geekuninstaller download page' }
    'obsidian'          = @{ Kind = 'github'; Repo = 'obsidianmd/obsidian-releases'; Note = 'app_upstream via official obsidian-releases repository' }
    'letos'             = @{ Kind = 'github'; Repo = 'pawelsalawa/letos'; Note = 'app_upstream via official letos GitHub releases' }
    'beekeeper-studio'  = @{ Kind = 'github'; Repo = 'beekeeper-studio/beekeeper-studio'; Note = 'app_upstream via official Beekeeper Studio GitHub releases' }
    'everything'        = @{ Kind = 'text'; Url = 'https://www.voidtools.com/downloads/'; Regex = '<h2[^>]*>\s*Download Everything\s+(\d+(?:\.\d+)+)\s*</h2>'; Note = 'app_upstream via official voidtools downloads page' }
    'vscode'            = @{ Kind = 'json'; Url = 'https://update.code.visualstudio.com/api/update/win32-x64/stable/latest'; JsonPath = '$.productVersion'; Note = 'app_upstream via official VS Code stable update API' }
    'vscode@macos'      = @{ Kind = 'json'; Url = 'https://update.code.visualstudio.com/api/update/darwin/stable/latest'; JsonPath = '$.productVersion'; Note = 'app_upstream via official VS Code macOS stable update API' }
    'sumatrapdf'        = @{ Kind = 'github'; Repo = 'sumatrapdfreader/sumatrapdf'; VersionRegex = '^v?(\d+(?:\.\d+)*)'; Note = 'app_upstream via official SumatraPDF GitHub releases' }
    'pdfgear'           = @{ Kind = 'text'; Url = 'https://www.pdfgear.com/download/'; Regex = 'pdfgear_setup_v(\d+(?:\.\d+)+)\.exe'; Note = 'app_upstream via official PDFgear download page' }
    'python312'         = @{ Kind = 'text'; Url = 'https://www.python.org/ftp/python/'; Regex = 'href="(3\.12\.\d+)/"'; PickMax = $true; Note = 'app_upstream via official python.org FTP releases' }
    'keepassxc'         = @{ Kind = 'github'; Repo = 'keepassxreboot/keepassxc'; Note = 'app_upstream via official KeePassXC GitHub releases' }
    'steam'             = @{ Kind = 'no-source'; Note = 'no comparable official client version published by Steam (steam_client_win64 manifest only exposes a client build number, not a version comparable with winget)' }
    'git'               = @{ Kind = 'github'; Repo = 'git-for-windows/git'; VersionRegex = '^v?(\d+)\.(\d+)\.(\d+)\.windows\.(\d+)$'; Replacement = '$1.$2.$3.$4'; Note = 'app_upstream via official Git for Windows GitHub releases' }
    'git@macos'         = @{ Kind = 'text'; Url = 'https://git-scm.com/install/mac'; Regex = 'Latest version:\s*([0-9]+(?:\.[0-9]+)+)'; Note = 'app_upstream via official Git for macOS install page' }
    'gitcomet'          = @{ Kind = 'github'; Repo = 'Auto-Explore/GitComet'; Note = 'app_upstream via official GitComet GitHub releases' }
    'maccy'             = @{ Kind = 'github'; Repo = 'p0deje/Maccy'; Note = 'app_upstream via official Maccy GitHub releases' }
    'coteditor'         = @{ Kind = 'github'; Repo = 'coteditor/CotEditor'; Note = 'app_upstream via official CotEditor GitHub releases' }
    'iina'              = @{ Kind = 'github'; Repo = 'iina/iina'; Note = 'app_upstream via official IINA GitHub releases' }
    'raycast'           = @{ Kind = 'redirect'; Url = 'https://www.raycast.com/download'; Regex = 'Raycast_([0-9]+(?:\.[0-9]+)+)_'; Note = 'app_upstream via official Raycast download redirect' }
    'betterbird'        = @{ Kind = 'text'; Url = 'https://www.betterbird.eu/downloads/'; Regex = 'Current version:\s*Betterbird\s+([0-9][0-9.]*)'; TimeoutSec = 60; Retries = 2; RetryDelaySec = 2; Note = 'app_upstream via official Betterbird downloads page' }
    'nodejs-lts'        = @{ Kind = 'nodejs-lts'; Url = 'https://nodejs.org/dist/index.json'; Note = 'app_upstream via official Node.js dist index (LTS channel)' }
    'spotify'           = @{ Kind = 'manager-only'; Os = 'win'; Note = 'manager-only exception: no verifiable official upstream; Scoop extras manifest is the authoritative source'; OtherOsNote = 'no public stable version on official spotify.com pages (tried https://www.spotify.com/us/download/windows/ and https://www.spotify.com/), official installer https://download.scdn.co/SpotifyFullSetupX64.exe exposes version only in large binary metadata' }
}

function Get-UtcNowIso {
    return [DateTime]::UtcNow.ToString($UtcFormat, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-Sha256Hex {
    param([byte[]]$Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Get-AppsRows {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'apps csv not found' }
    $first = Get-Content -LiteralPath $Path -TotalCount 1 -Encoding UTF8
    if ($null -eq $first -or $first.TrimStart([char]0xFEFF) -ne $AppsHeader) { throw 'invalid apps csv header' }
    return @(Import-Csv -LiteralPath $Path -Encoding UTF8)
}

function Get-TargetsFingerprint {
    param([object[]]$Rows, [string]$TargetOs)
    $items = New-Object System.Collections.ArrayList
    foreach ($row in @($Rows)) {
        if ([string]$row.os -ne $TargetOs) { continue }
        if ([string]$row.enabled -ne 'y') { continue }
        $fields = @(
            [string]$row.app_id,
            [string]$row.os,
            [string]$row.manager,
            [string]$row.package,
            [string]$row.bucket,
            [string]$row.version,
            [string]$row.selfupdate
        )
        [void]$items.Add([pscustomobject]@{ AppId = [string]$row.app_id; Line = ($fields -join "`t") })
    }
    $sorted = @($items.ToArray())
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        for ($j = 0; $j -lt ($sorted.Count - 1 - $i); $j++) {
            if ([StringComparer]::Ordinal.Compare([string]$sorted[$j].AppId, [string]$sorted[$j + 1].AppId) -gt 0) {
                $tmp = $sorted[$j]
                $sorted[$j] = $sorted[$j + 1]
                $sorted[$j + 1] = $tmp
            }
        }
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($item in $sorted) {
        [void]$sb.Append([string]$item.Line)
        [void]$sb.Append("`n")
    }
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($sb.ToString())
    return (Get-Sha256Hex -Bytes $bytes)
}

function Get-Text {
    param([string]$Url, [hashtable]$Headers, [int]$TimeoutSec = $RequestTimeoutSec)
    $params = @{ Uri = $Url; TimeoutSec = $TimeoutSec; Headers = $Headers; ErrorAction = 'Stop' }
    if ($PSVersionTable.PSVersion.Major -lt 6) { $params.UseBasicParsing = $true }
    $resp = Invoke-WebRequest @params
    if ($null -eq $resp.Content) { throw 'empty response' }
    if ($resp.Content -is [byte[]]) { return [Text.Encoding]::UTF8.GetString($resp.Content) }
    return [string]$resp.Content
}

function Get-Json {
    param([string]$Url, [hashtable]$Headers, [int]$TimeoutSec = $RequestTimeoutSec)
    $text = Get-Text -Url $Url -Headers $Headers -TimeoutSec $TimeoutSec
    return ($text | ConvertFrom-Json -ErrorAction Stop)
}

function Compare-NumericToken {
    param([string]$A, [string]$B)
    $an = $A.TrimStart('0'); $bn = $B.TrimStart('0')
    if ($an.Length -eq 0) { $an = '0' }
    if ($bn.Length -eq 0) { $bn = '0' }
    if ($an.Length -ne $bn.Length) { if ($an.Length -lt $bn.Length) { return -1 } else { return 1 } }
    $c = [StringComparer]::Ordinal.Compare($an, $bn)
    if ($c -lt 0) { return -1 }
    if ($c -gt 0) { return 1 }
    return 0
}

function Compare-Versions {
    param([string]$A, [string]$B)
    $an = ([string]$A).Trim() -replace '^[vV]', ''
    $bn = ([string]$B).Trim() -replace '^[vV]', ''
    if ($an -eq $bn) { return 0 }
    $ap = @($an -split '[.\-_+]' | Where-Object { $_ -ne '' })
    $bp = @($bn -split '[.\-_+]' | Where-Object { $_ -ne '' })
    $count = [Math]::Max($ap.Count, $bp.Count)
    for ($i = 0; $i -lt $count; $i++) {
        $pa = if ($i -lt $ap.Count) { [string]$ap[$i] } else { '0' }
        $pb = if ($i -lt $bp.Count) { [string]$bp[$i] } else { '0' }
        $ma = [regex]::Match($pa, '^(\d+)(.*)$')
        $mb = [regex]::Match($pb, '^(\d+)(.*)$')
        if ($ma.Success -and $mb.Success) {
            $c = Compare-NumericToken -A $ma.Groups[1].Value -B $mb.Groups[1].Value
            if ($c -ne 0) { return $c }
            $ra = $ma.Groups[2].Value; $rb = $mb.Groups[2].Value
            $s = [StringComparer]::OrdinalIgnoreCase.Compare($ra, $rb)
            if ($s -ne 0) { if ($s -lt 0) { return -1 } else { return 1 } }
        } else {
            $s = [StringComparer]::OrdinalIgnoreCase.Compare($pa, $pb)
            if ($s -ne 0) { if ($s -lt 0) { return -1 } else { return 1 } }
        }
    }
    return 0
}

function Get-NewerVersion {
    param([string]$A, [string]$B)
    if ([string]::IsNullOrWhiteSpace($A)) { return $B }
    if ([string]::IsNullOrWhiteSpace($B)) { return $A }
    if ((Compare-Versions -A $A -B $B) -ge 0) { return $A }
    return $B
}

function ConvertTo-NormalizedVersion {
    param([string]$Value, [string]$VersionRegex = '', [string]$Replacement = '')
    $v = ([string]$Value).Trim()
    if ([string]::IsNullOrWhiteSpace($v)) { return '' }
    if (-not [string]::IsNullOrWhiteSpace($VersionRegex)) {
        $m = [regex]::Match($v, $VersionRegex)
        if (-not $m.Success) { return '' }
        if (-not [string]::IsNullOrWhiteSpace($Replacement)) {
            return ([regex]::Replace($v, $VersionRegex, $Replacement)).Trim()
        }
        if ($m.Groups['version'].Success) { return $m.Groups['version'].Value.Trim() }
        if ($m.Groups.Count -gt 1) { return $m.Groups[1].Value.Trim() }
        return $m.Value.Trim()
    }
    return ($v -replace '^[vV]', '').Trim()
}

function ConvertTo-NormalizedCaskVersion {
    param([string]$Value)
    foreach ($part in @(([string]$Value) -split ',')) {
        $cand = $part.Trim()
        if ([string]::IsNullOrWhiteSpace($cand)) { continue }
        if ($cand -match $VersionFormatRegex) { return $cand }
    }
    return ''
}

function Get-JsonPathValue {
    param($Document, [string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not $Path.StartsWith('$')) { return $null }
    $current = $Document
    $rest = $Path.Substring(1)
    foreach ($segment in @($rest -split '\.' | Where-Object { $_ -ne '' })) {
        if ($null -eq $current) { return $null }
        if ($segment -match '^\d+$' -and ($current -is [System.Collections.IList])) {
            $idx = [int]$segment
            if ($idx -lt 0 -or $idx -ge $current.Count) { return $null }
            $current = $current[$idx]
            continue
        }
        $prop = $current.PSObject.Properties[$segment]
        if ($null -eq $prop) { return $null }
        $current = $prop.Value
    }
    return $current
}

function New-UpstreamOk {
    param([string]$Version, [string]$SourceUrl, [string]$Note = '')
    return [pscustomobject]@{
        ok      = $true
        kind    = 'ok'
        version = ([string]$Version).Trim()
        sources = @([ordered]@{ type = 'app_upstream'; url = $SourceUrl })
        note    = $Note
    }
}

function Resolve-GitHubLatest {
    param([string]$RepoSpec, [string]$VersionRegex = '', [string]$Replacement = '', [string]$Note = '')
    $parts = ([string]$RepoSpec).Trim().Trim('/') -split '/'
    if ($parts.Count -lt 2) { throw "invalid github repo: $RepoSpec" }
    $owner = $parts[0]
    $repo = $parts[1] -replace '\.git$', ''
    $url = "https://github.com/$owner/$repo/releases/latest"
    $resp = Invoke-WebRequest -Uri $url -Headers $script:HtmlHeaders -TimeoutSec $RequestTimeoutSec -ErrorAction Stop
    $finalUri = ''
    try { $finalUri = [string]$resp.BaseResponse.RequestMessage.RequestUri.AbsoluteUri } catch { $finalUri = '' }
    $m = [regex]::Match($finalUri, '/releases/tag/([^/?#]+)')
    if (-not $m.Success) { throw "no stable release redirect for $owner/$repo" }
    $tag = [uri]::UnescapeDataString($m.Groups[1].Value)
    $ver = ConvertTo-NormalizedVersion -Value $tag -VersionRegex $VersionRegex -Replacement $Replacement
    if ([string]::IsNullOrWhiteSpace($ver)) { throw "release tag did not match version rule for $owner/$repo" }
    return New-UpstreamOk -Version $ver -SourceUrl $url -Note $Note
}

function Invoke-UpstreamResolver {
    param($Resolver)
    $kind = [string]$Resolver.Kind
    if ($kind -eq 'no-source') {
        return New-Failure 'no-source' ([string]$Resolver.Note)
    }
    if ($kind -eq 'github') {
        return Resolve-GitHubLatest -RepoSpec ([string]$Resolver.Repo) -VersionRegex ([string]$Resolver.VersionRegex) -Replacement ([string]$Resolver.Replacement) -Note ([string]$Resolver.Note)
    }
    if ($kind -eq 'json') {
        $url = [string]$Resolver.Url
        $doc = Get-Json -Url $url -Headers $script:PlainHeaders
        $raw = Get-JsonPathValue -Document $doc -Path ([string]$Resolver.JsonPath)
        if ($null -eq $raw) { throw "jsonpath '$($Resolver.JsonPath)' not found" }
        $ver = ConvertTo-NormalizedVersion -Value ([string]$raw) -VersionRegex ([string]$Resolver.VersionRegex) -Replacement ([string]$Resolver.Replacement)
        if ([string]::IsNullOrWhiteSpace($ver)) { throw 'version field empty' }
        return New-UpstreamOk -Version $ver -SourceUrl $url -Note ([string]$Resolver.Note)
    }
    if ($kind -eq 'nodejs-lts') {
        $url = [string]$Resolver.Url
        $doc = Get-Json -Url $url -Headers $script:PlainHeaders
        $ltsVersion = ''
        foreach ($item in @($doc)) {
            if ($null -eq $item) { continue }
            $ltsProp = $item.PSObject.Properties['lts']
            if ($null -eq $ltsProp) { continue }
            $ltsVal = $ltsProp.Value
            if ($ltsVal -is [bool]) {
                if (-not $ltsVal) { continue }
            } elseif ([string]::IsNullOrWhiteSpace([string]$ltsVal)) {
                continue
            }
            $verProp = $item.PSObject.Properties['version']
            if ($null -eq $verProp) { continue }
            $cand = ConvertTo-NormalizedVersion -Value ([string]$verProp.Value) -VersionRegex '^v?(\d+(?:\.\d+)+)$'
            if ([string]::IsNullOrWhiteSpace($cand)) { continue }
            $ltsVersion = $cand
            break
        }
        if ([string]::IsNullOrWhiteSpace($ltsVersion)) { throw 'no LTS release in nodejs dist index' }
        return New-UpstreamOk -Version $ltsVersion -SourceUrl $url -Note ([string]$Resolver.Note)
    }
    if ($kind -eq 'redirect') {
        $url = [string]$Resolver.Url
        $finalUri = ''
        $requestErr = ''
        try {
            $resp = Invoke-WebRequest -Uri $url -Method Head -Headers $script:PlainHeaders -TimeoutSec $RequestTimeoutSec -ErrorAction Stop
            try { $finalUri = [string]$resp.BaseResponse.RequestMessage.RequestUri.AbsoluteUri } catch { $finalUri = '' }
        } catch {
            $requestErr = $_.Exception.Message
        }
        if ([string]::IsNullOrWhiteSpace($finalUri)) {
            $curlCmd = Get-Command curl.exe -CommandType Application -ErrorAction SilentlyContinue
            if ($null -eq $curlCmd) { $curlCmd = Get-Command curl -CommandType Application -ErrorAction SilentlyContinue }
            if ($null -eq $curlCmd) { throw ("redirect final url unavailable: " + $requestErr) }
            $curlOut = @(& $curlCmd.Source -sS -I -L --max-time ([string]$RequestTimeoutSec) $url 2>$null)
            if ($LASTEXITCODE -ne 0) { throw ("redirect request failed: curl exit " + $LASTEXITCODE) }
            $locMatches = @([regex]::Matches(($curlOut -join "`n"), '(?im)^location:\s*(\S+)\s*$'))
            if ($locMatches.Count -gt 0) { $finalUri = $locMatches[$locMatches.Count - 1].Groups[1].Value.Trim() }
        }
        if ([string]::IsNullOrWhiteSpace($finalUri)) { throw 'redirect final url unavailable' }
        $m = [regex]::Match($finalUri, [string]$Resolver.Regex)
        if (-not $m.Success) { throw 'redirect url did not match version rule' }
        $raw = if ($m.Groups.Count -gt 1) { $m.Groups[1].Value } else { $m.Value }
        $ver = ConvertTo-NormalizedVersion -Value $raw -VersionRegex ([string]$Resolver.VersionRegex) -Replacement ([string]$Resolver.Replacement)
        if ([string]::IsNullOrWhiteSpace($ver)) { throw 'version field empty' }
        return New-UpstreamOk -Version $ver -SourceUrl $url -Note ([string]$Resolver.Note)
    }
    if ($kind -eq 'text') {
        $url = [string]$Resolver.Url
        $timeoutSec = if ($Resolver.ContainsKey('TimeoutSec')) { [int]$Resolver['TimeoutSec'] } else { $RequestTimeoutSec }
        $retries = if ($Resolver.ContainsKey('Retries')) { [int]$Resolver['Retries'] } else { 0 }
        $retryDelaySec = if ($Resolver.ContainsKey('RetryDelaySec')) { [int]$Resolver['RetryDelaySec'] } else { 2 }
        $text = $null
        for ($attempt = 0; ; $attempt++) {
            try {
                $text = Get-Text -Url $url -Headers $script:PlainHeaders -TimeoutSec $timeoutSec
                break
            } catch {
                if ($attempt -ge $retries) { throw }
                Start-Sleep -Seconds ($retryDelaySec * ($attempt + 1))
            }
        }
        $rx = [string]$Resolver.Regex
        $matchList = @([regex]::Matches($text, $rx))
        if ($matchList.Count -lt 1) { throw 'version pattern not found' }
        $candidates = New-Object System.Collections.ArrayList
        foreach ($mm in $matchList) {
            $cand = if ($mm.Groups.Count -gt 1) { $mm.Groups[1].Value } else { $mm.Value }
            $cand = ConvertTo-NormalizedVersion -Value $cand -VersionRegex ([string]$Resolver.VersionRegex) -Replacement ([string]$Resolver.Replacement)
            if (-not [string]::IsNullOrWhiteSpace($cand)) { [void]$candidates.Add($cand) }
        }
        if ($candidates.Count -lt 1) { throw 'version pattern produced no value' }
        $ver = [string]$candidates[0]
        if ($Resolver.PickMax) {
            foreach ($cand in $candidates) {
                if ((Compare-Versions -A ([string]$cand) -B $ver) -gt 0) { $ver = [string]$cand }
            }
        }
        return New-UpstreamOk -Version $ver -SourceUrl $url -Note ([string]$Resolver.Note)
    }
    throw "unknown upstream resolver kind: $kind"
}

function Get-CheckverGitHubRepo {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return '' }
    if ($Value -match 'api\.github\.com/repos/([^/\s]+)/([^/\s#?]+)') {
        return (($Matches[1] + '/' + $Matches[2]) -replace '\.git$', '')
    }
    if ($Value -match 'github\.com[/:]([^/\s]+)/([^/\s#?]+)') {
        return (($Matches[1] + '/' + $Matches[2]) -replace '\.git$', '')
    }
    return ''
}

function Resolve-ScoopCheckver {
    param($Manifest)
    if ($null -eq $Manifest) { return $null }
    $cvProp = $Manifest.PSObject.Properties['checkver']
    if ($null -eq $cvProp -or $null -eq $cvProp.Value) { return $null }
    $cv = $cvProp.Value
    $ghValue = ''
    if ($cv -is [string]) {
        if ($cv -match 'github\.com') { $ghValue = $cv }
    } else {
        $ghProp = $cv.PSObject.Properties['github']
        if ($null -ne $ghProp) {
            if ($ghProp.Value -is [string]) { $ghValue = [string]$ghProp.Value }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($ghValue)) {
        $repo = Get-CheckverGitHubRepo -Value $ghValue
        if (-not [string]::IsNullOrWhiteSpace($repo)) {
            $tagRegex = ''
            if ($cv -isnot [string] -and $null -ne $cv.PSObject.Properties['regex']) { $tagRegex = [string]$cv.regex }
            $result = Resolve-GitHubLatest -RepoSpec $repo -VersionRegex $tagRegex -Note 'app_upstream via scoop manifest checkver (GitHub)'
            return $result
        }
    }
    if ($cv -isnot [string] -and $null -ne $cv.PSObject.Properties['url']) {
        $url = [string]$cv.url
        if ([string]::IsNullOrWhiteSpace($url)) { return $null }
        $text = Get-Text -Url $url -Headers $script:PlainHeaders
        $jsonPath = if ($null -ne $cv.PSObject.Properties['jsonpath']) { [string]$cv.jsonpath } else { '' }
        $regex = if ($null -ne $cv.PSObject.Properties['regex']) { [string]$cv.regex } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($jsonPath)) {
            $doc = $text | ConvertFrom-Json -ErrorAction Stop
            $raw = Get-JsonPathValue -Document $doc -Path $jsonPath
            if ($null -eq $raw) { throw "checkver jsonpath '$jsonPath' not found" }
            $ver = ConvertTo-NormalizedVersion -Value ([string]$raw) -VersionRegex $regex
            if ([string]::IsNullOrWhiteSpace($ver)) { throw 'checkver value did not match version rule' }
            return New-UpstreamOk -Version $ver -SourceUrl $url -Note 'app_upstream via scoop manifest checkver (url/jsonpath)'
        }
        if (-not [string]::IsNullOrWhiteSpace($regex)) {
            $m = [regex]::Match($text, $regex)
            if (-not $m.Success) { throw 'checkver regex did not match' }
            $raw = if ($m.Groups['version'].Success) { $m.Groups['version'].Value } elseif ($m.Groups.Count -gt 1) { $m.Groups[1].Value } else { $m.Value }
            $ver = ([string]$raw).Trim() -replace '^[vV]', ''
            if ([string]::IsNullOrWhiteSpace($ver)) { throw 'checkver regex produced empty version' }
            return New-UpstreamOk -Version $ver -SourceUrl $url -Note 'app_upstream via scoop manifest checkver (url/regex)'
        }
    }
    return $null
}

function Resolve-ScoopAutoupdate {
    param($Manifest)
    if ($null -eq $Manifest) { return $null }
    $auProp = $Manifest.PSObject.Properties['autoupdate']
    if ($null -eq $auProp -or $null -eq $auProp.Value) { return $null }
    $auText = ($auProp.Value | ConvertTo-Json -Depth 10 -Compress)
    $m = [regex]::Match($auText, 'https://github\.com/([^/\\\s]+)/([^/\\\s]+)/releases/download/')
    if (-not $m.Success) { return $null }
    $repo = $m.Groups[1].Value + '/' + ($m.Groups[2].Value -replace '\.git$', '')
    return Resolve-GitHubLatest -RepoSpec $repo -Note 'app_upstream via scoop manifest autoupdate (GitHub)'
}

function Invoke-ProcessWithTimeout {
    param([string]$FilePath, [string]$Arguments, [int]$TimeoutMs = 30000)
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = [Diagnostics.Process]::Start($psi)
    if ($null -eq $proc) { throw 'process start failed' }
    try {
        try { $proc.StandardInput.Close() } catch { }
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill($true) } catch { try { $proc.Kill() } catch { } }
            return [pscustomobject]@{ TimedOut = $true; ExitCode = -1; Output = ''; Error = 'timeout' }
        }
        $proc.WaitForExit()
        return [pscustomobject]@{ TimedOut = $false; ExitCode = $proc.ExitCode; Output = $outTask.Result; Error = $errTask.Result }
    } finally {
        try { $proc.Dispose() } catch { }
    }
}

function New-ManagerResult {
    param([string]$Version, [string]$Homepage, [string]$SourceUrl, [string]$Note = '', $Manifest = $null)
    return [pscustomobject]@{
        ok       = $true
        kind     = 'ok'
        version  = ([string]$Version).Trim()
        homepage = ([string]$Homepage).Trim()
        sources  = @([ordered]@{ type = 'manager'; url = $SourceUrl })
        note     = $Note
        manifest = $Manifest
    }
}

function New-Failure {
    param([string]$Kind, [string]$Note)
    return [pscustomobject]@{ ok = $false; kind = $Kind; version = ''; homepage = ''; sources = @(); note = $Note; manifest = $null }
}

function Get-YamlScalar {
    param([string]$Text, [string]$Name)
    $m = [regex]::Match($Text, "(?m)^$([regex]::Escape($Name)):\s*(.+?)\s*$")
    if (-not $m.Success) { return '' }
    $v = $m.Groups[1].Value.Trim()
    if (($v.StartsWith('"') -and $v.EndsWith('"')) -or ($v.StartsWith("'") -and $v.EndsWith("'"))) {
        if ($v.Length -ge 2) { $v = $v.Substring(1, $v.Length - 2) }
    }
    return $v.Trim()
}

function Get-WingetPkgsManifest {
    param([string]$PackageId)
    $segments = @([string]$PackageId -split '\.' | Where-Object { $_ -ne '' })
    if ($segments.Count -lt 2) { throw 'invalid winget package id' }
    $first = $segments[0].Substring(0, 1).ToLowerInvariant()
    $relPath = (@($first) + $segments) -join '/'
    $apiUrl = "https://api.github.com/repos/microsoft/winget-pkgs/contents/manifests/$relPath"
    $entries = @(Get-Json -Url $apiUrl -Headers $script:GhHeaders)
    $bestVer = ''
    foreach ($entry in $entries) {
        if ($null -eq $entry) { continue }
        if ($null -ne $entry.PSObject.Properties['type'] -and [string]$entry.type -ne 'dir') { continue }
        $name = [string]$entry.name
        if ($name -notmatch '^\d') { continue }
        if ($name -match '(?i)(alpha|beta|preview|rc\d*|canary|insiders|nightly)') { continue }
        if ([string]::IsNullOrWhiteSpace($bestVer) -or (Compare-Versions -A $name -B $bestVer) -gt 0) { $bestVer = $name }
    }
    if ([string]::IsNullOrWhiteSpace($bestVer)) { throw "no stable winget version manifest for $PackageId" }
    $versionYamlUrl = "https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/$relPath/$bestVer/$PackageId.yaml"
    $versionYaml = Get-Text -Url $versionYamlUrl -Headers $script:PlainHeaders
    $ver = Get-YamlScalar -Text $versionYaml -Name 'PackageVersion'
    if ([string]::IsNullOrWhiteSpace($ver)) { $ver = $bestVer }
    $locale = Get-YamlScalar -Text $versionYaml -Name 'DefaultLocale'
    if ([string]::IsNullOrWhiteSpace($locale)) { $locale = 'en-US' }
    $homepage = ''
    foreach ($loc in @($locale, 'en-US') | Select-Object -Unique) {
        $localeUrl = "https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/$relPath/$bestVer/$PackageId.locale.$loc.yaml"
        try {
            $localeYaml = Get-Text -Url $localeUrl -Headers $script:PlainHeaders
        } catch {
            continue
        }
        $homepage = Get-YamlScalar -Text $localeYaml -Name 'Homepage'
        if ([string]::IsNullOrWhiteSpace($homepage)) { $homepage = Get-YamlScalar -Text $localeYaml -Name 'PackageUrl' }
        if (-not [string]::IsNullOrWhiteSpace($homepage)) { break }
    }
    return New-ManagerResult -Version $ver -Homepage $homepage -SourceUrl $versionYamlUrl
}

function Get-WingetVersion {
    param([string]$WingetPath)
    try {
        $r = Invoke-ProcessWithTimeout -FilePath $WingetPath -Arguments '--version' -TimeoutMs 10000
        if ($r.TimedOut -or $r.ExitCode -ne 0) { return $null }
        $m = [regex]::Match(([string]$r.Output), 'v?(\d+\.\d+(?:\.\d+)?)')
        if (-not $m.Success) { return $null }
        return [version]::Parse($m.Groups[1].Value)
    } catch {
        return $null
    }
}

function Get-CaskTapMetadata {
    param([string]$Package)
    $m = [regex]::Match($Package, '^([^/]+)/([^/]+)/([^/]+)$')
    if (-not $m.Success) { return $null }
    $owner = $m.Groups[1].Value
    $tap = $m.Groups[2].Value
    $token = $m.Groups[3].Value
    $repo = if ($tap -match '^homebrew-') { $tap } else { "homebrew-$tap" }
    $lastErr = ''
    foreach ($branch in @('main', 'master')) {
        $rawUrl = "https://raw.githubusercontent.com/$owner/$repo/$branch/Casks/$token.rb"
        try {
            $text = Get-Text -Url $rawUrl -Headers $script:PlainHeaders
            $vm = [regex]::Match($text, '(?m)^\s*version\s+["'']([^"'']+)["'']')
            if (-not $vm.Success) { throw 'cask version not found' }
            $hm = [regex]::Match($text, '(?m)^\s*homepage\s+["'']([^"'']+)["'']')
            $homepage = if ($hm.Success) { $hm.Groups[1].Value.Trim() } else { '' }
            return [pscustomobject]@{
                Version   = $vm.Groups[1].Value.Trim()
                Homepage  = $homepage
                SourceUrl = $rawUrl
            }
        } catch {
            $lastErr = $_.Exception.Message
        }
    }
    throw ("cask tap metadata unavailable: " + $lastErr)
}

function Get-ManagerCandidate {
    param($Row, [string]$TargetOs)
    $manager = [string]$Row.manager
    $package = [string]$Row.package
    $bucket = [string]$Row.bucket
    try {
        switch ($manager) {
            'scoop' {
                if ([string]::IsNullOrWhiteSpace($bucket) -or -not $BucketSources.ContainsKey($bucket)) {
                    return New-Failure 'no-source' "unknown scoop bucket: $bucket"
                }
                $src = $BucketSources[$bucket]
                $lastErr = ''
                foreach ($branch in @($src.Branches)) {
                    $url = "https://raw.githubusercontent.com/$($src.Owner)/$($src.Repo)/$branch/bucket/$package.json"
                    try {
                        $manifest = Get-Json -Url $url -Headers $script:PlainHeaders
                        $ver = [string]$manifest.version
                        if ([string]::IsNullOrWhiteSpace($ver)) { throw 'manifest version missing' }
                        $homepage = ''
                        if ($null -ne $manifest.PSObject.Properties['homepage']) { $homepage = [string]$manifest.homepage }
                        return New-ManagerResult -Version $ver -Homepage $homepage -SourceUrl $url -Manifest $manifest
                    } catch {
                        $lastErr = $_.Exception.Message
                    }
                }
                return New-Failure 'no-source' ("scoop manifest unavailable: " + $lastErr)
            }
            'winget' {
                if ($TargetOs -ne 'win') { return New-Failure 'no-source' 'winget is Windows only' }
                $cmd = Get-Command winget -ErrorAction SilentlyContinue
                if ($cmd) {
                    $wingetVersion = Get-WingetVersion -WingetPath $cmd.Source
                    $argList = @('show', '--id', $package, '--exact', '--source', 'winget', '--accept-source-agreements')
                    # Older Windows runner images ship winget < 1.6/1.30; passing unsupported flags fails with 0x8A150002.
                    if ($null -eq $wingetVersion -or $wingetVersion -ge [version]'1.6') { $argList += '--disable-interactivity' }
                    if ($null -ne $wingetVersion -and $wingetVersion -ge [version]'1.30') { $argList += @('--output-locale', 'en-US') }
                    $argsText = ($argList | ForEach-Object { if ([string]$_ -match '\s') { '"' + [string]$_ + '"' } else { [string]$_ } }) -join ' '
                    $run = Invoke-ProcessWithTimeout -FilePath $cmd.Source -Arguments $argsText -TimeoutMs 30000
                    if (-not $run.TimedOut -and $run.ExitCode -eq 0) {
                        $raw = ([string]$run.Output + "`n" + [string]$run.Error)
                        $vm = [regex]::Match($raw, '(?m)^Version:\s*(\S+)\s*$')
                        if ($vm.Success) {
                            $hm = [regex]::Match($raw, '(?m)^Homepage:\s*(\S+)\s*$')
                            $homepage = if ($hm.Success) { $hm.Groups[1].Value } else { '' }
                            return New-ManagerResult -Version $vm.Groups[1].Value -Homepage $homepage -SourceUrl 'https://github.com/microsoft/winget-pkgs'
                        }
                    }
                }
                # Official microsoft/winget-pkgs fallback when the runner's winget CLI is unavailable or too old.
                return (Get-WingetPkgsManifest -PackageId $package)
            }
            'choco' {
                $escaped = [uri]::EscapeDataString($package).Replace("'", "''")
                $url = "https://community.chocolatey.org/api/v2/FindPackagesById()?id='$escaped'"
                $text = Get-Text -Url $url -Headers $script:PlainHeaders -TimeoutSec 45
                $bestVer = ''; $bestHome = ''
                foreach ($entry in [regex]::Matches($text, '(?s)<entry>(.*?)</entry>')) {
                    $block = $entry.Groups[1].Value
                    $mv = [regex]::Match($block, '<d:Version>([^<]+)</d:Version>')
                    if (-not $mv.Success) { continue }
                    $ver = $mv.Groups[1].Value.Trim()
                    $mh = [regex]::Match($block, '<d:ProjectUrl[^>]*>([^<]+)</d:ProjectUrl>')
                    $homepage = if ($mh.Success -and $mh.Groups[1].Value -match '^https?://') { [System.Net.WebUtility]::HtmlDecode($mh.Groups[1].Value.Trim()) } else { '' }
                    if ([string]::IsNullOrEmpty($bestVer) -or (Compare-Versions -A $ver -B $bestVer) -gt 0) { $bestVer = $ver; $bestHome = $homepage }
                }
                if ([string]::IsNullOrWhiteSpace($bestVer)) { return New-Failure 'no-source' 'choco package not found' }
                return New-ManagerResult -Version $bestVer -Homepage $bestHome -SourceUrl $url
            }
            'brew' {
                $token = [uri]::EscapeDataString($package)
                $url = "https://formulae.brew.sh/api/formula/$token.json"
                $doc = Get-Json -Url $url -Headers $script:PlainHeaders
                $ver = [string]$doc.versions.stable
                if ([string]::IsNullOrWhiteSpace($ver)) { return New-Failure 'error' 'brew formula version missing' }
                $homepage = if ($null -ne $doc.PSObject.Properties['homepage']) { [string]$doc.homepage } else { '' }
                return New-ManagerResult -Version $ver -Homepage $homepage -SourceUrl $url
            }
            'cask' {
                if ($package -match '^[^/]+/[^/]+/[^/]+$') {
                    $meta = Get-CaskTapMetadata -Package $package
                    $ver = ConvertTo-NormalizedCaskVersion -Value $meta.Version
                    if ([string]::IsNullOrWhiteSpace($ver)) { return New-Failure 'error' 'cask version invalid after normalization' }
                    return New-ManagerResult -Version $ver -Homepage $meta.Homepage -SourceUrl $meta.SourceUrl
                }
                $token = [uri]::EscapeDataString($package)
                $url = "https://formulae.brew.sh/api/cask/$token.json"
                $doc = Get-Json -Url $url -Headers $script:PlainHeaders
                $rawVer = [string]$doc.version
                if ([string]::IsNullOrWhiteSpace($rawVer)) { return New-Failure 'error' 'cask version missing' }
                $ver = ConvertTo-NormalizedCaskVersion -Value $rawVer
                if ([string]::IsNullOrWhiteSpace($ver)) { return New-Failure 'error' 'cask version invalid after normalization' }
                $homepage = if ($null -ne $doc.PSObject.Properties['homepage']) { [string]$doc.homepage } else { '' }
                return New-ManagerResult -Version $ver -Homepage $homepage -SourceUrl $url
            }
            'mas' {
                $url = "https://itunes.apple.com/lookup?id=$([uri]::EscapeDataString($package))&country=us"
                $doc = Get-Json -Url $url -Headers $script:PlainHeaders
                if (@($doc.results).Count -lt 1) { return New-Failure 'no-source' 'mas app id not found' }
                $r = @($doc.results)[0]
                $ver = [string]$r.version
                if ([string]::IsNullOrWhiteSpace($ver)) { return New-Failure 'error' 'mas version missing' }
                $homepage = if ($null -ne $r.PSObject.Properties['trackViewUrl']) { [string]$r.trackViewUrl } else { '' }
                return New-ManagerResult -Version $ver -Homepage $homepage -SourceUrl $url
            }
            'script' {
                return New-Failure 'no-source' 'script manager has no manager source'
            }
            default {
                return New-Failure 'no-source' ("unsupported manager: $manager")
            }
        }
    } catch {
        return New-Failure 'error' ("manager probe failed: " + $_.Exception.Message)
    }
}

function Get-AppUpstream {
    param($Row, $ManagerResult, [string]$TargetOs, [string]$CheckedAt)
    $manager = [string]$Row.manager
    $appId = [string]$Row.app_id
    $package = [string]$Row.package
    try {
        if (-not $ManagerResult.ok) { return New-Failure $ManagerResult.kind 'manager metadata unavailable for upstream lookup' }
        if ($manager -eq 'mas') {
            return [pscustomobject]@{
                ok      = $true
                kind    = 'ok'
                version = $ManagerResult.version
                sources = @([ordered]@{ type = 'app_upstream'; url = $ManagerResult.sources[0].url })
                note    = 'same source as App Store lookup'
            }
        }
        $resolver = $null
        foreach ($key in @("$appId@$TargetOs", "$package@$TargetOs", $appId, $package)) {
            if (-not [string]::IsNullOrWhiteSpace($key) -and $UpstreamResolvers.ContainsKey($key)) {
                $resolver = $UpstreamResolvers[$key]
                break
            }
        }
        if ($null -ne $resolver) {
            if ([string]$resolver.Kind -eq 'manager-only') {
                if ($appId -eq 'spotify' -and $TargetOs -eq 'win') {
                    return [pscustomobject]@{ ok = $true; kind = 'manager-only'; version = ''; sources = @(); note = [string]$resolver.Note }
                }
                return New-Failure 'no-source' ([string]$resolver.OtherOsNote)
            }
            return Invoke-UpstreamResolver -Resolver $resolver
        }
        $homepage = [string]$ManagerResult.homepage
        if (-not [string]::IsNullOrWhiteSpace($homepage)) {
            $gm = [regex]::Match($homepage, '^https?://(?:www\.)?github\.com/([^/\s]+)/([^/\s#?]+)')
            if ($gm.Success) {
                $repo = $gm.Groups[1].Value + '/' + ($gm.Groups[2].Value -replace '\.git$', '')
                return Resolve-GitHubLatest -RepoSpec $repo
            }
        }
        if ($manager -eq 'scoop' -and $null -ne $ManagerResult.manifest) {
            $cvResult = Resolve-ScoopCheckver -Manifest $ManagerResult.manifest
            if ($null -ne $cvResult -and $cvResult.ok) { return $cvResult }
            $auResult = Resolve-ScoopAutoupdate -Manifest $ManagerResult.manifest
            if ($null -ne $auResult -and $auResult.ok) { return $auResult }
        }
        if ([string]::IsNullOrWhiteSpace($homepage)) { return New-Failure 'error' 'homepage metadata missing' }
        return New-Failure 'error' 'no verifiable upstream resolver for homepage'
    } catch {
        return New-Failure 'error' ("upstream unresolved: " + $_.Exception.Message)
    }
}

function ConvertTo-SafeNote {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return (($Text -replace '[\r\n]+', ' ').Trim())
}

try {
    $rows = Get-AppsRows -Path $AppsCsv
    $active = @($rows | Where-Object { [string]$_.os -eq $Os -and [string]$_.enabled -eq 'y' })
    $fingerprint = Get-TargetsFingerprint -Rows $rows -TargetOs $Os
    $now = Get-UtcNowIso
    $entries = New-Object System.Collections.ArrayList

    foreach ($row in $active) {
        $manager = [string]$row.manager
        $self = [string]$row.selfupdate
        $mgr = Get-ManagerCandidate -Row $row -TargetOs $Os
        $up = Get-AppUpstream -Row $row -ManagerResult $mgr -TargetOs $Os -CheckedAt $now

        $managerCandidate = ''
        $appUpstream = ''
        $benchmark = ''
        $status = 'ok'
        $managerOnly = $false
        $notes = New-Object System.Collections.ArrayList
        $sources = New-Object System.Collections.ArrayList

        if ($mgr.ok) {
            $managerCandidate = $mgr.version
            foreach ($s in @($mgr.sources)) { [void]$sources.Add($s) }
            if (-not [string]::IsNullOrWhiteSpace([string]$mgr.note)) { [void]$notes.Add([string]$mgr.note) }
        } else {
            [void]$notes.Add("manager $($mgr.kind): $($mgr.note)")
        }
        if ($up.ok) {
            if ([string]$up.kind -eq 'manager-only') {
                if ($mgr.ok -and [string]$row.app_id -eq 'spotify' -and $Os -eq 'win') { $managerOnly = $true }
            } else {
                $appUpstream = $up.version
            }
            foreach ($s in @($up.sources)) { [void]$sources.Add($s) }
            if (-not [string]::IsNullOrWhiteSpace([string]$up.note)) { [void]$notes.Add([string]$up.note) }
        } else {
            [void]$notes.Add("app_upstream $($up.kind): $($up.note)")
        }

        if ($self -eq 'n') {
            if ($mgr.ok -and $up.ok) {
                $benchmark = Get-NewerVersion -A $managerCandidate -B $appUpstream
                $status = 'ok'
            } else {
                if ($mgr.kind -eq 'error' -or $up.kind -eq 'error') { $status = 'error' } else { $status = 'no-source' }
                $benchmark = ''
            }
        } else {
            $benchmark = Get-NewerVersion -A $managerCandidate -B $appUpstream
            if ($mgr.ok -or $up.ok) {
                $status = 'ok'
            } else {
                if ($mgr.kind -eq 'error' -or $up.kind -eq 'error') { $status = 'error' } else { $status = 'no-source' }
                $benchmark = ''
            }
        }

        $entry = [ordered]@{}
        $entry.app_id            = [string]$row.app_id
        $entry.os                = $Os
        $entry.manager           = $manager
        $entry.package           = [string]$row.package
        $entry.bucket            = [string]$row.bucket
        $entry.selfupdate        = $self
        $entry.manager_candidate = $managerCandidate
        $entry.app_upstream      = $appUpstream
        $entry.benchmark         = $benchmark
        if ($managerOnly) { $entry.manager_only = $true }
        $entry.sources           = [object[]]$sources.ToArray()
        $entry.checked_at        = $now
        $entry.status            = $status
        $entry.note              = ConvertTo-SafeNote -Text ($notes -join '; ')
        [void]$entries.Add($entry)
    }

    $document = [ordered]@{
        schema_version       = 'v1'
        os                   = $Os
        generated_at         = $now
        targets_fingerprint  = $fingerprint
        entries              = [object[]]$entries.ToArray()
    }
    $json = ($document | ConvertTo-Json -Depth 10) -replace "`r`n", "`n"
    $outDir = Split-Path -Parent ([IO.Path]::GetFullPath($OutputPath))
    if ($outDir -and -not [IO.Directory]::Exists($outDir)) { [void][IO.Directory]::CreateDirectory($outDir) }
    $tmp = Join-Path $outDir ('.' + [IO.Path]::GetFileName($OutputPath) + '.tmp-' + [Guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($tmp, $json + "`n", [Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $OutputPath -PathType Leaf) {
            Move-Item -LiteralPath $tmp -Destination $OutputPath -Force
        } else {
            [IO.File]::Move($tmp, $OutputPath)
        }
    } finally {
        if (Test-Path -LiteralPath $tmp -PathType Leaf) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    Write-Host ("probe written: os=$Os entries=$($entries.Count) status_ok=$(@($entries | Where-Object { $_.status -eq 'ok' }).Count) fingerprint=$fingerprint")
    exit 0
} catch {
    [Console]::Error.WriteLine('probe-versions failed: ' + $_.Exception.Message)
    exit 1
}
