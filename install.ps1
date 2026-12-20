# Zpi native Windows installer (PowerShell 7+ or Windows PowerShell)
# Usage:
#   irm https://zpi.yuchu.me/install.ps1 | iex
#   $env:ZPI_VERSION="0.5.10"; irm https://zpi.yuchu.me/install.ps1 | iex
$ErrorActionPreference = 'Stop'

$Repo = if ($env:ZPI_REPO) { $env:ZPI_REPO } else { 'syuchua/zpi' }
$Arch = switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture) {
    'X64'   { 'windows-x64' }
    'Arm64' { 'windows-arm64' }
    default { throw "Unsupported Windows architecture: $([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)" }
}

if ($env:ZPI_VERSION) {
    $Version = $env:ZPI_VERSION.Trim().TrimStart('v')
} else {
    Write-Host "Resolving latest Zpi release from github.com/$Repo..."
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ 'User-Agent' = 'zpi-installer' }
    if (-not $release.tag_name) { throw 'Could not determine latest release tag.' }
    $Version = $release.tag_name.Trim().TrimStart('v')
}

$ReleaseName = "zpi-$Version-$Arch"
$ArchiveName = "$ReleaseName.zip"
$BaseUrl = if ($env:ZPI_BASE_URL) {
    $env:ZPI_BASE_URL.TrimEnd('/')
} else {
    "https://github.com/$Repo/releases/download/v$Version"
}

$InstallRoot = if ($env:ZPI_INSTALL_ROOT) {
    $env:ZPI_INSTALL_ROOT
} else {
    Join-Path $env:LOCALAPPDATA 'Programs\zpi'
}
$BinDir = Join-Path $InstallRoot 'bin'
$OptDir = Join-Path $InstallRoot 'opt\zpi'
New-Item -ItemType Directory -Force -Path $BinDir, $OptDir | Out-Null

$Stage = Join-Path ([System.IO.Path]::GetTempPath()) ("zpi-install-" + [System.Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $Stage | Out-Null

try {
    $ArchivePath = Join-Path $Stage $ArchiveName
    $ShaPath = Join-Path $Stage "$ArchiveName.sha256"

    Write-Host "Downloading $ArchiveName..."
    if ($BaseUrl.StartsWith('file://')) {
        $LocalDir = $BaseUrl.Substring('file://'.Length).TrimStart('/')
        Copy-Item -Path (Join-Path $LocalDir $ArchiveName) -Destination $ArchivePath -Force
        Copy-Item -Path (Join-Path $LocalDir "$ArchiveName.sha256") -Destination $ShaPath -Force
    } else {
        Invoke-WebRequest -Uri "$BaseUrl/$ArchiveName" -OutFile $ArchivePath
        Invoke-WebRequest -Uri "$BaseUrl/$ArchiveName.sha256" -OutFile $ShaPath
    }

    $ShaLine = (Get-Content -Path $ShaPath -Raw).Trim()
    $Parts = $ShaLine -split '\s+'
    if ($Parts.Count -lt 2 -or $Parts[1] -ne $ArchiveName) {
        throw "Invalid checksum file format: $ShaLine"
    }
    $ExpectedHash = $Parts[0].ToLowerInvariant()
    $ActualHash = (Get-FileHash -Path $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($ActualHash -ne $ExpectedHash) {
        throw "SHA-256 mismatch for $ArchiveName (expected $ExpectedHash, got $ActualHash)"
    }
    Write-Host "Verified SHA-256: $ActualHash"

    $ExtractDir = Join-Path $Stage 'extract'
    Expand-Archive -Path $ArchivePath -DestinationPath $ExtractDir -Force

    $ExtractedRuntime = Join-Path $ExtractDir $ReleaseName
    $ExtractedBin = Join-Path $ExtractedRuntime 'bin\zpi.exe'
    if (-not (Test-Path -LiteralPath $ExtractedBin)) {
        throw "Release archive missing bin\zpi.exe"
    }

    $DestRuntime = Join-Path $OptDir "$Version-$Arch"
    if (Test-Path -LiteralPath $DestRuntime) {
        Remove-Item -LiteralPath $DestRuntime -Recurse -Force
    }
    Move-Item -LiteralPath $ExtractedRuntime -Destination $DestRuntime

    $TargetExe = Join-Path $BinDir 'zpi.exe'
    $OldExe = Join-Path $BinDir 'zpi.exe.old'
    if (Test-Path -LiteralPath $OldExe) {
        Remove-Item -LiteralPath $OldExe -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $TargetExe) {
        Move-Item -LiteralPath $TargetExe -Destination $OldExe -Force
    }
    Copy-Item -LiteralPath (Join-Path $DestRuntime 'bin\zpi.exe') -Destination $TargetExe -Force

    # Add BinDir to User PATH if not already present.
    $UserPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $Entries = @()
    if ($UserPath) { $Entries = $UserPath -split ';' | Where-Object { $_ -ne '' } }
    $AlreadyInPath = $false
    foreach ($e in $Entries) {
        if ($e.TrimEnd('\').Equals($BinDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            $AlreadyInPath = $true
            break
        }
    }
    if (-not $AlreadyInPath) {
        $NewPath = if ($UserPath) { "$UserPath;$BinDir" } else { $BinDir }
        [Environment]::SetEnvironmentVariable('Path', $NewPath, 'User')
        $env:Path = "$BinDir;$env:Path"
        Write-Host "Added $BinDir to User PATH (restart open terminals to pick it up)."
    }

    $InstalledVer = (& $TargetExe --version).Trim()
    Write-Host "Installed $InstalledVer to $TargetExe"
    Write-Host "Run 'zpi doctor' to check your environment. To uninstall, delete $InstallRoot."
} finally {
    Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction SilentlyContinue
}
