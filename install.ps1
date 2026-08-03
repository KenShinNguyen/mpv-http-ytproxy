# Windows installer. Needs a Rust toolchain and mpv; nothing else, because the
# proxy is rustls-only and pulls in no OpenSSL.
#
#   powershell -ExecutionPolicy Bypass -File install.ps1
#
# Override the destination with -ScriptDir.

[CmdletBinding()]
param(
    [string]$ScriptDir = (Join-Path $env:APPDATA 'mpv\scripts\http-ytproxy')
)

$ErrorActionPreference = 'Stop'
Set-Location -Path $PSScriptRoot

if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    throw 'cargo not found. Install Rust from https://rustup.rs and reopen the shell.'
}

Write-Host 'Building...'
cargo build --release
if ($LASTEXITCODE -ne 0) { throw "cargo build failed with exit code $LASTEXITCODE" }

New-Item -ItemType Directory -Force -Path $ScriptDir | Out-Null
Copy-Item 'target\release\http-ytproxy.exe' $ScriptDir -Force
Copy-Item 'main.lua' $ScriptDir -Force

# The CA only ever signs certificates for this machine's own mpv. rustls needs
# the key unencrypted, hence -nodes.
$cert = Join-Path $ScriptDir 'cert.pem'
$key = Join-Path $ScriptDir 'key.pem'
if (Test-Path $cert) {
    Write-Host "Keeping the existing CA at $cert"
} else {
    $openssl = Get-Command openssl -ErrorAction SilentlyContinue
    if (-not $openssl) {
        throw @'
openssl not found, so the CA keypair cannot be generated.
Git for Windows ships one at C:\Program Files\Git\usr\bin\openssl.exe -- add
that directory to PATH and rerun, or generate cert.pem and key.pem yourself:
  openssl req -x509 -newkey rsa:4096 -nodes -keyout key.pem -out cert.pem \
    -days 3650 -subj "/CN=hostname.example.com"
'@
    }
    Write-Host 'Generating the CA keypair...'
    & $openssl.Source req -x509 -newkey rsa:4096 -nodes -keyout $key -out $cert `
        -days 3650 -subj '/C=US/ST=private/L=province/O=city/CN=hostname.example.com'
    if ($LASTEXITCODE -ne 0) { throw "openssl failed with exit code $LASTEXITCODE" }
}

Write-Host "Installed to $ScriptDir"
