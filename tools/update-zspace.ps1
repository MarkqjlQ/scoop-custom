#requires -Version 7
[CmdletBinding()]
param(
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path,
    [string]$InstallerPath,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$apiUri = 'https://upgrade.zenithspace.net/upgrade_server/v2/check_upgrade?app_id=APP_ZSPACE_DESKTOP_WIN&app_version=V0.0.0&nas_id=&plat=app&channel=zspace&skip_app_sync_upgrade=1'
$allowedUrlPrefix = 'https://update.zenithspace.net/app/APP_ZSPACE_DESKTOP_WIN/'

$response = Invoke-RestMethod -Uri $apiUri -TimeoutSec 60
if ($response.code -ne '200' -or -not $response.data) {
    throw "Unexpected upstream response: code=$($response.code) msg=$($response.msg)"
}

$version = ([string]$response.data.app_version).TrimStart('V')
if ($version -notmatch '^\d+(?:\.\d+)+$') {
    throw "Unexpected app_version: $($response.data.app_version)"
}

$url = [string]$response.data.download_url
if (-not $url.StartsWith($allowedUrlPrefix, [StringComparison]::Ordinal)) {
    throw "Unexpected download_url: $url"
}

$expectedSize = 0L
if ($null -ne $response.data.package_size) {
    $expectedSize = [int64]$response.data.package_size
}

$manifestPath = Join-Path $RepoRoot 'bucket\zspace.json'
if (Test-Path -LiteralPath $manifestPath) {
    $existing = Get-Content -LiteralPath $manifestPath -Raw -Encoding utf8 | ConvertFrom-Json
    $existingUrl = [string]$existing.architecture.'64bit'.url
    if (-not $Force -and $existing.version -eq $version -and $existingUrl -eq $url) {
        Write-Host "No update: zspace is already at $version"
        exit 0
    }
}

$tempFile = $null
$sourceFile = $InstallerPath
try {
    if (-not $sourceFile) {
        $tempFile = Join-Path ([IO.Path]::GetTempPath()) ("zspace_{0}.exe" -f [Guid]::NewGuid().ToString('N'))
        Write-Host "Downloading zspace $version from $url"
        Invoke-WebRequest -Uri $url -OutFile $tempFile -TimeoutSec 900
        $sourceFile = $tempFile
    } elseif (-not (Test-Path -LiteralPath $sourceFile -PathType Leaf)) {
        throw "InstallerPath not found: $sourceFile"
    }

    $actualSize = (Get-Item -LiteralPath $sourceFile).Length
    if ($expectedSize -gt 0 -and $actualSize -ne $expectedSize) {
        throw "Downloaded size $actualSize does not match upstream package_size $expectedSize"
    }

    $hash = (Get-FileHash -LiteralPath $sourceFile -Algorithm SHA256).Hash.ToLowerInvariant()

    if ($IsWindows -or $env:OS -eq 'Windows_NT') {
        $sig = Get-AuthenticodeSignature -FilePath $sourceFile
        if ($sig.Status -ne 'Valid') {
            throw "Installer signature is not valid: $($sig.Status)"
        }
        Write-Host "Authenticode signature valid: $($sig.SignerCertificate.Subject)"
    }

    $manifest = [ordered]@{
        version      = $version
        description  = 'Zspace private cloud NAS desktop client'
        homepage     = 'https://www.zspace.cn/'
        license      = 'Freeware'
        architecture = [ordered]@{
            '64bit' = [ordered]@{
                url  = $url
                hash = $hash
            }
        }
        pre_install  = @(
            '$installer = Get-ChildItem -LiteralPath $dir -Filter *.exe | Select-Object -First 1',
            'New-Item -ItemType Directory -Path "$dir\nsis" -Force | Out-Null',
            'Expand-7zipArchive -Path $installer.FullName -DestinationPath "$dir\nsis"',
            '$inner = Get-ChildItem -LiteralPath "$dir\nsis" -Recurse -Filter app-64.7z | Select-Object -First 1',
            'Expand-7zipArchive -Path $inner.FullName -DestinationPath $dir',
            'Remove-Item -LiteralPath "$dir\nsis" -Recurse -Force',
            'Remove-Item -LiteralPath $installer.FullName -Force'
        )
        shortcuts    = @(, @('极空间.exe', '极空间'))
        notes        = 'Extracted from the signed official installer. Explorer context-menu upload and sync icon overlays are installer-only features and are not registered by this manifest.'
        checkver     = [ordered]@{
            url      = $apiUri
            jsonpath = '$.data.app_version'
            regex    = '^V(?<version>\d+(?:\.\d+)+)$'
        }
    }

    $bucketDir = Split-Path -Parent $manifestPath
    if (-not (Test-Path -LiteralPath $bucketDir)) {
        New-Item -ItemType Directory -Path $bucketDir -Force | Out-Null
    }

    $json = ($manifest | ConvertTo-Json -Depth 10) -replace "`r`n", "`n"
    [IO.File]::WriteAllText($manifestPath, $json + "`n", [Text.UTF8Encoding]::new($false))
    Write-Host "Updated zspace manifest to $version ($hash)"
} finally {
    if ($tempFile -and (Test-Path -LiteralPath $tempFile)) {
        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
    }
}
