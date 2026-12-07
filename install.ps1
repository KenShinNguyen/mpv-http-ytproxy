# Windows installer. Needs a Rust toolchain and mpv; nothing else: the proxy is
# rustls-only and generates its own CA, so no OpenSSL is involved anywhere.
#
#   powershell -ExecutionPolicy Bypass -File install.ps1
#
# The destination is worked out from where mpv actually keeps its configuration:
# portable_config beside mpv.exe when that exists, otherwise %APPDATA%\mpv.
# Override it with -ScriptDir.

[CmdletBinding()]
param(
    [string]$ScriptDir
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
Write-Host "Installing to $ScriptDir"

if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    throw 'cargo not found. Install Rust from https://rustup.rs and reopen the shell.'
}

Write-Host 'Building...'
cargo build --release
if ($LASTEXITCODE -ne 0) { throw "cargo build failed with exit code $LASTEXITCODE" }

New-Item -ItemType Directory -Force -Path $ScriptDir | Out-Null
# Windows locks a running .exe, so this fails while any mpv window has the
# proxy open. Say so instead of surfacing a bare access-denied error.
try {
    Copy-Item 'target\release\http-ytproxy.exe' $ScriptDir -Force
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
