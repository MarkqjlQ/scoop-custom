#requires -Version 7
[CmdletBinding()]
param(
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path,
    [switch]$VerifyAttestation
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$repoSlug = 'fursonek/smooth'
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

$asset = @($rel.assets) | Where-Object { $_.name -eq 'smooth.exe' } | Select-Object -First 1
$sums = @($rel.assets) | Where-Object { $_.name -eq 'SHA256SUMS.txt' } | Select-Object -First 1
if (-not $asset -or -not $sums) {
    throw 'Release assets missing: smooth.exe and SHA256SUMS.txt are required'
}

$url = [string]$asset.browser_download_url
if (-not $url.StartsWith($allowedUrlPrefix, [StringComparison]::Ordinal)) {
    throw "Unexpected asset URL: $url"
}
$sumsUrl = [string]$sums.browser_download_url
if (-not $sumsUrl.StartsWith($allowedUrlPrefix, [StringComparison]::Ordinal)) {
    throw "Unexpected SHA256SUMS.txt URL: $sumsUrl"
}

$manifestPath = Join-Path $RepoRoot 'bucket\smooth.json'
if (Test-Path -LiteralPath $manifestPath) {
    $existing = Get-Content -LiteralPath $manifestPath -Raw -Encoding utf8 | ConvertFrom-Json
    $existingUrl = [string]$existing.architecture.'64bit'.url
    if ($existing.version -eq $version -and $existingUrl -eq $url) {
        $existingHash = [string]$existing.architecture.'64bit'.hash
        if ([string]$asset.digest -like "sha256:$existingHash") {
            Write-Host "No update: smooth is already at $version"
            exit 0
        }
    }
}

$tempFile = Join-Path ([IO.Path]::GetTempPath()) ("smooth_{0}.exe" -f [Guid]::NewGuid().ToString('N'))
$tempSums = "$tempFile.sums"
try {
    Write-Host "Downloading smooth $version from $url"
    Invoke-WebRequest -Uri $url -OutFile $tempFile -TimeoutSec 900
    Invoke-WebRequest -Uri $sumsUrl -OutFile $tempSums -TimeoutSec 120

    $actualSize = (Get-Item -LiteralPath $tempFile).Length
    if ($null -ne $asset.size -and $actualSize -ne [int64]$asset.size) {
        throw "Downloaded size $actualSize does not match release asset size $($asset.size)"
    }

    $hash = (Get-FileHash -LiteralPath $tempFile -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($asset.digest -and ([string]$asset.digest) -ne "sha256:$hash") {
        throw "Downloaded hash $hash does not match release asset digest $($asset.digest)"
    }

    $sumText = Get-Content -LiteralPath $tempSums -Raw -Encoding utf8
    $match = [regex]::Match($sumText, '(?m)^([0-9a-fA-F]{64})\s+smooth\.exe\s*$')
    if (-not $match.Success) {
        throw 'smooth.exe entry missing from SHA256SUMS.txt'
    }
    $listedHash = $match.Groups[1].Value.ToLowerInvariant()
    if ($listedHash -ne $hash) {
        throw "SHA256SUMS.txt hash $listedHash does not match downloaded file $hash"
    }

    if ($VerifyAttestation) {
        $gh = Get-Command gh -ErrorAction SilentlyContinue
        if (-not $gh) {
            throw 'gh CLI not found; cannot verify build attestation'
        }
        & $gh.Source attestation verify $tempFile --repo $repoSlug
        if ($LASTEXITCODE -ne 0) {
            throw "gh attestation verify failed with exit code $LASTEXITCODE"
        }
        Write-Host 'Build provenance attestation verified'
    }

    $manifest = [ordered]@{
        version      = $version
        description  = 'A bar, home panel, Start and window switcher for Windows 11'
        homepage     = "https://github.com/$repoSlug"
        license      = 'GPL-3.0-only'
        architecture = [ordered]@{
            '64bit' = [ordered]@{
                url  = $url
                hash = $hash
            }
        }
        shortcuts    = @(, @('smooth.exe', 'Smooth'))
        notes        = 'Replaces the Windows 11 taskbar, Start, Alt+Tab and quick settings. Run "smooth.exe --try" beside the taskbar first; "smooth.exe --restore" restores the taskbar. Data stays in %LOCALAPPDATA%\Smooth. Updates are handled inside Smooth.'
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
    Write-Host "Updated smooth manifest to $version ($hash)"
} finally {
    foreach ($f in @($tempFile, $tempSums)) {
        if ($f -and (Test-Path -LiteralPath $f)) {
            Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
        }
    }
}
