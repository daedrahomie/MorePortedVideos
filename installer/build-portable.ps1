# Build a clean, extract-and-run MorePortedVideos portable archive.
# Output: <project root>\MorePortedVideos-Portable.zip
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$installerDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $installerDir
$outputPath = Join-Path $root 'MorePortedVideos-Portable.zip'

$requiredFiles = @(
    'mpv.exe',
    'mpv.com',
    'yt-dlp.exe',
    'yt-dlp-core.exe',
    'd3dcompiler_43.dll',
    'mpv-register.bat',
    'mpv-unregister.bat',
    'README.md'
)
$requiredDirs = @('runtime', 'mpv', 'portable_config', 'installer', 'docs')

foreach ($rel in $requiredFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $root $rel) -PathType Leaf)) {
        throw "Missing required file: $rel"
    }
}
foreach ($rel in $requiredDirs) {
    if (-not (Test-Path -LiteralPath (Join-Path $root $rel) -PathType Container)) {
        throw "Missing required directory: $rel"
    }
}

$stageParent = Join-Path ([System.IO.Path]::GetTempPath()) ('MorePortedVideos-build-' + [guid]::NewGuid().ToString('N'))
$stageRoot = Join-Path $stageParent 'MorePortedVideos'

try {
    New-Item -ItemType Directory -Path $stageRoot -Force | Out-Null

    # Root executables, runtime DLL compiler, optional integration scripts, and user README.
    foreach ($rel in $requiredFiles) {
        Copy-Item -LiteralPath (Join-Path $root $rel) -Destination (Join-Path $stageRoot $rel) -Force
    }

    # Runtime, fontconfig, docs, installer helpers, and UI scripts remain relative to this root.
    foreach ($rel in @('runtime', 'mpv', 'installer', 'docs')) {
        Copy-Item -LiteralPath (Join-Path $root $rel) -Destination (Join-Path $stageRoot $rel) -Recurse -Force
    }

    # Copy portable_config without user-specific history, screenshots, cache, or overrides.
    $configSource = Join-Path $root 'portable_config'
    $configTarget = Join-Path $stageRoot 'portable_config'
    New-Item -ItemType Directory -Path $configTarget -Force | Out-Null
    $excludedConfigEntries = @('cache', 'screenshots', 'watch_later', 'advanced_overrides.conf')
    Get-ChildItem -LiteralPath $configSource -Force | Where-Object {
        $excludedConfigEntries -notcontains $_.Name
    } | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $configTarget $_.Name) -Recurse -Force
    }

    # Keep the standard writable folders present in a fresh extraction.
    foreach ($dir in @('cache', 'screenshots', 'watch_later')) {
        New-Item -ItemType Directory -Path (Join-Path $configTarget $dir) -Force | Out-Null
    }

    # Ship factory defaults instead of the author's UI preferences/history.
    $defaultPrefs = '{"blur_str":1.000,"refract_str":1.000,"glass_opacity":0.850,"ui_autohide_sec":1.80,"playlist_auto_load":"similar"}'
    [System.IO.File]::WriteAllText(
        (Join-Path $configTarget 'watch_later\lg_ui_prefs.json'),
        $defaultPrefs,
        (New-Object System.Text.UTF8Encoding($false))
    )

    # The root recent-play cache is per-user data: every distribution starts empty.
    [System.IO.File]::WriteAllText(
        (Join-Path $stageRoot 'lg_recent.json'),
        '[]',
        (New-Object System.Text.UTF8Encoding($false))
    )

    # Portable archives must not carry download locks. Also refuse to ship
    # legacy self-signed LiquidGlass-MPV signatures or broken signatures: an
    # untrusted signer turns into "unknown publisher" warnings on other PCs.
    Get-ChildItem -LiteralPath $stageRoot -Recurse -Force -File -ErrorAction SilentlyContinue |
        ForEach-Object {
            try { Unblock-File -LiteralPath $_.FullName -ErrorAction Stop } catch { }
        }
    $badSig = @()
    foreach ($f in (Get-ChildItem -LiteralPath $stageRoot -Recurse -Force -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -ieq '.exe' -or $_.Extension -ieq '.com' })) {
        $sig = Get-AuthenticodeSignature -LiteralPath $f.FullName
        $subject = if ($sig.SignerCertificate) { [string]$sig.SignerCertificate.Subject } else { '' }
        if ($subject -match 'LiquidGlass-MPV' -or ($sig.Status -ne 'NotSigned' -and $sig.Status -ne 'Valid')) {
            $badSig += (($f.FullName.Substring($stageRoot.Length + 1)) + ' [' + $sig.Status + '] ' + $subject)
        }
    }
    if ($badSig.Count -gt 0) {
        throw ("Refusing to ship invalid/self-signed signatures:`n" + ($badSig -join "`n"))
    }

    # Remove any stale archive only after the staging tree has been assembled successfully.
    if (Test-Path -LiteralPath $outputPath) {
        Remove-Item -LiteralPath $outputPath -Force
    }

    # tar.exe (bsdtar, built into modern Windows) writes standard forward-slash ZIP entries.
    $tar = Get-Command tar.exe -ErrorAction SilentlyContinue
    if ($tar) {
        & $tar.Source -a -c -f $outputPath -C $stageParent 'MorePortedVideos'
        if ($LASTEXITCODE -ne 0) { throw "tar.exe failed with exit code $LASTEXITCODE" }
    }
    else {
        Compress-Archive -LiteralPath $stageRoot -DestinationPath $outputPath -CompressionLevel Optimal
    }
    $archive = Get-Item -LiteralPath $outputPath
    $hash = (Get-FileHash -LiteralPath $outputPath -Algorithm SHA256).Hash
    Write-Host ('Built: ' + $archive.FullName)
    Write-Host ('Size:  ' + [math]::Round($archive.Length / 1MB, 2) + ' MB')
    Write-Host ('SHA256: ' + $hash)
}
finally {
    if (Test-Path -LiteralPath $stageParent) {
        Remove-Item -LiteralPath $stageParent -Recurse -Force -ErrorAction SilentlyContinue
    }
}
