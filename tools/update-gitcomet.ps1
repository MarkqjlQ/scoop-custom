#requires -Version 7
[CmdletBinding()]
param(
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$repoSlug = 'Auto-Explore/GitComet'
$apiUri = "https://api.github.com/repos/$repoSlug/releases/latest"
$allowedUrlPrefix = "https://github.com/$repoSlug/releases/download/"

$headers = @{
    'User-Agent' = 'scoop-custom-updater'
    'Accept'     = 'application/vnd.github+json'
}
$token = if ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } elseif ($env:GH_TOKEN) { $env:GH_TOKEN } else { $null }
if ($token) {
    $headers.Authorization = "Bearer $token"
}

$rel = Invoke-RestMethod -Uri $apiUri -Headers $headers -TimeoutSec 60
if ($rel.draft -or $rel.prerelease) {
    throw 'Latest release is draft or prerelease; refusing to publish unstable version'
}

$tag = [string]$rel.tag_name
if ($tag -notmatch '^v(?<version>\d+(?:\.\d+)+)$') {
    throw "Unexpected tag_name: $tag"
}
$version = $Matches.version

$assetName = "gitcomet-v$version-windows-x86_64-portable.zip"
$sumsName = "gitcomet-v$version-checksums.sha256"
$asset = @($rel.assets) | Where-Object { $_.name -eq $assetName } | Select-Object -First 1
$sums = @($rel.assets) | Where-Object { $_.name -eq $sumsName } | Select-Object -First 1
if (-not $asset -or -not $sums) {
    throw "Release assets missing: $assetName and $sumsName are required"
}

$url = [string]$asset.browser_download_url
if (-not $url.StartsWith($allowedUrlPrefix, [StringComparison]::Ordinal)) {
    throw "Unexpected asset URL: $url"
}
$sumsUrl = [string]$sums.browser_download_url
if (-not $sumsUrl.StartsWith($allowedUrlPrefix, [StringComparison]::Ordinal)) {
    throw "Unexpected $sumsName URL: $sumsUrl"
}

$manifestPath = Join-Path $RepoRoot 'bucket\gitcomet.json'
$tempZip = Join-Path ([IO.Path]::GetTempPath()) ("gitcomet_{0}.zip" -f [Guid]::NewGuid().ToString('N'))
$tempSums = "$tempZip.sums"
try {
    Write-Host "Downloading $sumsName from $sumsUrl"
    Invoke-WebRequest -Uri $sumsUrl -OutFile $tempSums -TimeoutSec 120

    $sumText = Get-Content -LiteralPath $tempSums -Raw -Encoding utf8
    $pattern = '(?m)^([0-9a-fA-F]{64})\s+' + [regex]::Escape($assetName) + '\s*$'
    $match = [regex]::Match($sumText, $pattern)
    if (-not $match.Success) {
        throw "$assetName entry missing from $sumsName"
    }
    $listedHash = $match.Groups[1].Value.ToLowerInvariant()

    $digest = if ($asset.digest) { [string]$asset.digest } else { '' }
    if ($digest -and ($digest -notmatch '^sha256:[0-9a-fA-F]{64}$' -or $digest.Substring(7).ToLowerInvariant() -ne $listedHash)) {
        throw "Release asset digest $digest does not match $sumsName hash $listedHash"
    }

    if (Test-Path -LiteralPath $manifestPath) {
        $existing = Get-Content -LiteralPath $manifestPath -Raw -Encoding utf8 | ConvertFrom-Json
        $existingUrl = [string]$existing.architecture.'64bit'.url
        if ($existing.version -eq $version -and $existingUrl -eq $url) {
            $existingHash = [string]$existing.architecture.'64bit'.hash
            if ($existingHash -eq $listedHash) {
                Write-Host "No update: gitcomet is already at $version"
                return
            }
        }
    }

    Write-Host "Downloading gitcomet $version from $url"
    Invoke-WebRequest -Uri $url -OutFile $tempZip -TimeoutSec 900

    $actualSize = (Get-Item -LiteralPath $tempZip).Length
    if ($null -ne $asset.size -and $actualSize -ne [int64]$asset.size) {
        throw "Downloaded size $actualSize does not match release asset size $($asset.size)"
    }

    $hash = (Get-FileHash -LiteralPath $tempZip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -ne $listedHash) {
        throw "$sumsName hash $listedHash does not match downloaded file $hash"
    }
    if ($digest -and $digest.Substring(7).ToLowerInvariant() -ne $hash) {
        throw "Downloaded hash $hash does not match release asset digest $digest"
    }

    $manifest = [ordered]@{
        version      = $version
        description  = 'Fastest open source Git GUI client with local-first privacy'
        homepage     = "https://github.com/$repoSlug"
        license      = 'AGPL-3.0-only'
        architecture = [ordered]@{
            '64bit' = [ordered]@{
                url  = $url
                hash = $hash
            }
        }
        bin          = @(, @('gitcomet.exe', 'gitcomet'))
        shortcuts    = @(, @('gitcomet.exe', 'GitComet'))
        notes        = 'Data, settings, session state and custom themes stay in %LOCALAPPDATA%\gitcomet (fallback: %APPDATA%\gitcomet). Updates are handled by Scoop via "scoop update gitcomet".'
        checkver     = [ordered]@{
            github = "https://github.com/$repoSlug"
        }
    }

    $bucketDir = Split-Path -Parent $manifestPath
    if (-not (Test-Path -LiteralPath $bucketDir)) {
        New-Item -ItemType Directory -Path $bucketDir -Force | Out-Null
    }

    $json = ($manifest | ConvertTo-Json -Depth 10) -replace "`r`n", "`n"
    [IO.File]::WriteAllText($manifestPath, $json + "`n", [Text.UTF8Encoding]::new($false))
    Write-Host "Updated gitcomet manifest to $version ($hash)"
} finally {
    foreach ($f in @($tempZip, $tempSums)) {
        if ($f -and (Test-Path -LiteralPath $f)) {
            Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
        }
    }
}
