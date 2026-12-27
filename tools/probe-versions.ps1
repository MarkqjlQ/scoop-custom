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
$script:Token = if ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } elseif ($env:GH_TOKEN) { $env:GH_TOKEN } else { $null }
$script:GhHeaders = @{ 'User-Agent' = 'scoop-custom-probe'; 'Accept' = 'application/vnd.github+json' }
if ($script:Token) { $script:GhHeaders.Authorization = "Bearer $($script:Token)" }
$script:PlainHeaders = @{ 'User-Agent' = 'scoop-custom-probe' }

$BucketSources = @{
    'main'   = @{ Owner = 'ScoopInstaller'; Repo = 'Main'; Branches = @('master', 'main') }
    'extras' = @{ Owner = 'ScoopInstaller'; Repo = 'Extras'; Branches = @('master', 'main') }
    'arke'   = @{ Owner = 'Koimsurai'; Repo = 'scoop-bucket'; Branches = @('master', 'main') }
    'custom' = @{ Owner = 'MarkqjlQ'; Repo = 'scoop-custom'; Branches = @('main', 'master') }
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
    param([string]$Url, [hashtable]$Headers, [int]$TimeoutSec = 30)
    $params = @{ Uri = $Url; TimeoutSec = $TimeoutSec; Headers = $Headers; ErrorAction = 'Stop' }
    if ($PSVersionTable.PSVersion.Major -lt 6) { $params.UseBasicParsing = $true }
    $resp = Invoke-WebRequest @params
    if ($null -eq $resp.Content) { throw 'empty response' }
    return [string]$resp.Content
}

function Get-Json {
    param([string]$Url, [hashtable]$Headers, [int]$TimeoutSec = 30)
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

function New-ManagerResult {
    param([string]$Version, [string]$Homepage, [string]$SourceUrl, [string]$Note = '')
    return [pscustomobject]@{
        ok       = $true
        kind     = 'ok'
        version  = ([string]$Version).Trim()
        homepage = ([string]$Homepage).Trim()
        sources  = @([ordered]@{ type = 'manager'; url = $SourceUrl })
        note     = $Note
    }
}

function New-Failure {
    param([string]$Kind, [string]$Note)
    return [pscustomobject]@{ ok = $false; kind = $Kind; version = ''; homepage = ''; sources = @(); note = $Note }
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
                        return New-ManagerResult -Version $ver -Homepage $homepage -SourceUrl $url
                    } catch {
                        $lastErr = $_.Exception.Message
                    }
                }
                return New-Failure 'no-source' ("scoop manifest unavailable: " + $lastErr)
            }
            'winget' {
                if ($TargetOs -ne 'win') { return New-Failure 'no-source' 'winget is Windows only' }
                $cmd = Get-Command winget -ErrorAction SilentlyContinue
                if (-not $cmd) { return New-Failure 'no-source' 'winget command unavailable' }
                $raw = & winget show --id $package --exact --source winget --accept-source-agreements --disable-interactivity --output-locale en-US 2>&1 | Out-String
                $code = $LASTEXITCODE
                if ($code -ne 0) { return New-Failure 'error' ("winget show failed with exit code $code") }
                $vm = [regex]::Match($raw, '(?m)^Version:\s*(\S+)\s*$')
                if (-not $vm.Success) { return New-Failure 'error' 'winget show output has no Version field' }
                $hm = [regex]::Match($raw, '(?m)^Homepage:\s*(\S+)\s*$')
                $homepage = if ($hm.Success) { $hm.Groups[1].Value } else { '' }
                return New-ManagerResult -Version $vm.Groups[1].Value -Homepage $homepage -SourceUrl 'https://github.com/microsoft/winget-pkgs'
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
                $token = [uri]::EscapeDataString($package)
                $url = "https://formulae.brew.sh/api/cask/$token.json"
                $doc = Get-Json -Url $url -Headers $script:PlainHeaders
                $ver = [string]$doc.version
                if ([string]::IsNullOrWhiteSpace($ver)) { return New-Failure 'error' 'cask version missing' }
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
    param([string]$Manager, $ManagerResult, [string]$TargetOs, [string]$CheckedAt)
    try {
        if (-not $ManagerResult.ok) { return New-Failure $ManagerResult.kind 'manager metadata unavailable for upstream lookup' }
        if ($Manager -eq 'mas') {
            return [pscustomobject]@{
                ok      = $true
                kind    = 'ok'
                version = $ManagerResult.version
                sources = @([ordered]@{ type = 'app_upstream'; url = $ManagerResult.sources[0].url })
                note    = 'same source as App Store lookup'
            }
        }
        $homepage = [string]$ManagerResult.homepage
        if ([string]::IsNullOrWhiteSpace($homepage)) { return New-Failure 'no-source' 'homepage metadata missing' }
        $gm = [regex]::Match($homepage, '^https?://(?:www\.)?github\.com/([^/\s]+)/([^/\s#?]+)')
        if (-not $gm.Success) { return New-Failure 'no-source' 'no verifiable upstream resolver for homepage' }
        $owner = $gm.Groups[1].Value
        $repo = $gm.Groups[2].Value -replace '\.git$', ''
        $api = "https://api.github.com/repos/$owner/$repo/releases/latest"
        $doc = Get-Json -Url $api -Headers $script:GhHeaders
        if ($null -ne $doc.PSObject.Properties['draft'] -and $doc.draft) { return New-Failure 'no-source' 'upstream latest is draft' }
        if ($null -ne $doc.PSObject.Properties['prerelease'] -and $doc.prerelease) { return New-Failure 'no-source' 'upstream latest is prerelease' }
        $tag = ([string]$doc.tag_name).Trim() -replace '^[vV]', ''
        if ([string]::IsNullOrWhiteSpace($tag)) { return New-Failure 'error' 'upstream release tag missing' }
        return [pscustomobject]@{
            ok      = $true
            kind    = 'ok'
            version = $tag
            sources = @([ordered]@{ type = 'app_upstream'; url = $api })
            note    = ''
        }
    } catch {
        return New-Failure 'no-source' ("upstream unresolved: " + $_.Exception.Message)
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
        $up = Get-AppUpstream -Manager $manager -ManagerResult $mgr -TargetOs $Os -CheckedAt $now

        $managerCandidate = ''
        $appUpstream = ''
        $benchmark = ''
        $status = 'ok'
        $notes = New-Object System.Collections.ArrayList
        $sources = New-Object System.Collections.ArrayList

        if ($mgr.ok) {
            $managerCandidate = $mgr.version
            foreach ($s in @($mgr.sources)) { [void]$sources.Add($s) }
        } else {
            [void]$notes.Add("manager $($mgr.kind): $($mgr.note)")
        }
        if ($up.ok) {
            $appUpstream = $up.version
            foreach ($s in @($up.sources)) { [void]$sources.Add($s) }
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

        $entry = [ordered]@{
            app_id           = [string]$row.app_id
            os               = $Os
            manager          = $manager
            package          = [string]$row.package
            bucket           = [string]$row.bucket
            selfupdate       = $self
            manager_candidate = $managerCandidate
            app_upstream     = $appUpstream
            benchmark        = $benchmark
            sources          = [object[]]$sources.ToArray()
            checked_at       = $now
            status           = $status
            note             = ConvertTo-SafeNote -Text ($notes -join '; ')
        }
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
