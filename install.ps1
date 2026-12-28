# Windows installer. Needs only mpv: with a working Rust toolchain it builds the
# proxy, and otherwise it downloads the copy CI built from the latest main. The
# proxy is rustls-only and generates its own CA, so no OpenSSL is involved.
#
#   powershell -ExecutionPolicy Bypass -File install.ps1
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Prebuilt
#
# Building needs Rust plus the Visual Studio C++ Build Tools for link.exe,
# several GB for one small exe; -Prebuilt skips straight to the download.
#
# The destination is worked out from where mpv actually keeps its configuration:
# portable_config beside mpv.exe when that exists, otherwise %APPDATA%\mpv.
# Override it with -ScriptDir.

[CmdletBinding()]
param(
    [string]$ScriptDir,
    # Download the binary CI built instead of building it here.
    [switch]$Prebuilt,
    # Where the prebuilt binary comes from. The release workflow updates it on
    # every push to main.
    [string]$ReleaseUrl = 'https://github.com/KenShinNguyen/mpv-http-ytproxy/releases/download/latest'
)

$ErrorActionPreference = 'Stop'
Set-Location -Path $PSScriptRoot

# A portable mpv reads its configuration from portable_config beside mpv.exe and
# ignores %APPDATA%\mpv entirely, so installing to the roaming path there puts
# the script somewhere mpv never looks.
function Find-MpvScriptDir {
    $mpv = Get-Command mpv -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($mpv) {
        $portable = Join-Path (Split-Path $mpv.Source -Parent) 'portable_config'
        if (Test-Path -LiteralPath $portable -PathType Container) {
            return (Join-Path $portable 'scripts\http-ytproxy')
        }
    }
    return (Join-Path $env:APPDATA 'mpv\scripts\http-ytproxy')
}

if (-not $ScriptDir) { $ScriptDir = Find-MpvScriptDir }
$ScriptDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ScriptDir)
$scripts = Split-Path -Parent ($ScriptDir.TrimEnd('\', '/'))
$legacy = Join-Path $scripts 'ytproxy'
if (Test-Path -LiteralPath (Join-Path $legacy 'main.lua') -PathType Leaf) {
    throw "LegacyProxy: Move $legacy outside mpv's scripts directory before installing. The old proxy disables TLS verification."
}
Write-Host "Installing to $ScriptDir"

$asset = 'http-ytproxy-windows-x86_64.exe'

# Fetch the exe CI built and check it against the checksum published with it,
# so a truncated or tampered download is never installed.
function Get-PrebuiltBinary {
    if ($env:PROCESSOR_ARCHITECTURE -notin @('AMD64', 'ARM64')) {
        throw "No prebuilt binary for $($env:PROCESSOR_ARCHITECTURE); install Rust and the Build Tools to build it."
    }
    # Windows PowerShell 5.1 may still default to TLS 1.0, which GitHub refuses.
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $dir = Join-Path $env:TEMP "http-ytproxy-$PID"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $exe = Join-Path $dir $asset
    $sum = "$exe.sha256"
    $commit = Join-Path $dir 'commit.txt'
    Write-Host "Downloading $ReleaseUrl/$asset ..."
    Invoke-WebRequest -UseBasicParsing -Uri "$ReleaseUrl/$asset" -OutFile $exe
    Invoke-WebRequest -UseBasicParsing -Uri "$ReleaseUrl/$asset.sha256" -OutFile $sum
    $expected = ((Get-Content -Raw $sum).Trim() -split '\s+')[0].ToLower()
    $actual = (Get-FileHash -Algorithm SHA256 $exe).Hash.ToLower()
    if ($expected -ne $actual) {
        throw "Checksum mismatch for the downloaded $asset (expected $expected, got $actual). Run this again."
    }

    # main.lua comes from this checkout and the exe from the latest main. They
    # need to be the same version, so say so when they are not.
    try {
        Invoke-WebRequest -UseBasicParsing -Uri "$ReleaseUrl/commit.txt" -OutFile $commit
        $built = (Get-Content -Raw $commit).Trim()
        $here = (& git -C $PSScriptRoot rev-parse HEAD 2>$null)
        if ($here -and $built -and $here.Trim() -ne $built) {
            Write-Warning "The prebuilt binary is from commit $($built.Substring(0, 7)), this checkout is at $($here.Trim().Substring(0, 7)). Run 'git checkout main' and 'git pull' so main.lua matches it."
        }
    } catch {
        Write-Warning 'Could not tell which commit the prebuilt binary is from.'
    }
    return $exe
}

$binary = $null
if (-not $Prebuilt) {
    if (Get-Command cargo -ErrorAction SilentlyContinue) {
        Write-Host 'Building...'
        cargo build --release --locked
        if ($LASTEXITCODE -eq 0) {
            $binary = 'target\release\http-ytproxy.exe'
        } else {
            # Most often link.exe is missing: rustup installs Rust, but the MSVC
            # linker comes with the Visual Studio C++ Build Tools.
            Write-Warning "cargo build failed (exit code $LASTEXITCODE); using the prebuilt binary instead."
        }
    } else {
        Write-Host 'Rust is not installed; using the prebuilt binary.'
    }
}
if (-not $binary) { $binary = Get-PrebuiltBinary }

New-Item -ItemType Directory -Force -Path $ScriptDir | Out-Null
# Windows locks a running .exe, so this fails while any mpv window has the
# proxy open. Say so instead of surfacing a bare access-denied error.
try {
    Copy-Item $binary (Join-Path $ScriptDir 'http-ytproxy.exe') -Force
} catch {
    throw "Cannot replace $(Join-Path $ScriptDir 'http-ytproxy.exe'): it is in use. Close every mpv window and run this again."
}
Copy-Item 'main.lua' $ScriptDir -Force

# The CA only ever signs certificates for this machine's own mpv. The proxy
# generates it itself, so no openssl is needed.
$exe = Join-Path $ScriptDir 'http-ytproxy.exe'
$cert = Join-Path $ScriptDir 'cert.pem'
$key = Join-Path $ScriptDir 'key.pem'
if ((Test-Path $cert) -and (Test-Path $key)) {
    Write-Host "Keeping the existing CA at $cert"
} else {
    Write-Host 'Generating the CA keypair...'
    & $exe --generate-ca -c $cert -k $key
    if ($LASTEXITCODE -ne 0) { throw "CA generation failed with exit code $LASTEXITCODE" }
}

Write-Host "Installed to $ScriptDir"
