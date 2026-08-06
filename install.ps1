# Windows installer. Needs a Rust toolchain and mpv; nothing else, because the
# proxy is rustls-only and pulls in no OpenSSL.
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

# Git for Windows ships openssl.exe but leaves usr\bin off PATH, so a machine
# that plainly has openssl still looks like it does not. Locate it anyway
# rather than making the user edit PATH for one command.
function Find-OpenSsl {
    $cmd = Get-Command openssl -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($cmd) { return $cmd.Source }

    $candidates = New-Object System.Collections.Generic.List[string]

    # Derive it from wherever git actually is: <root>\cmd\git.exe means the
    # openssl sits at <root>\usr\bin\openssl.exe, whatever drive that is on.
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($git) {
        $root = Split-Path (Split-Path $git.Source -Parent) -Parent
        $candidates.Add((Join-Path $root 'usr\bin\openssl.exe'))
        $candidates.Add((Join-Path $root 'mingw64\bin\openssl.exe'))
    }

    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if ($base) {
            $candidates.Add((Join-Path $base 'Git\usr\bin\openssl.exe'))
        }
    }

    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $null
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
Copy-Item 'target\release\http-ytproxy.exe' $ScriptDir -Force
Copy-Item 'main.lua' $ScriptDir -Force

# The CA only ever signs certificates for this machine's own mpv. rustls needs
# the key unencrypted, hence -nodes.
$cert = Join-Path $ScriptDir 'cert.pem'
$key = Join-Path $ScriptDir 'key.pem'
if (Test-Path $cert) {
    Write-Host "Keeping the existing CA at $cert"
} else {
    $opensslPath = Find-OpenSsl
    if (-not $opensslPath) {
        throw @'
openssl not found, so the CA keypair cannot be generated.
Install Git for Windows (https://git-scm.com/download/win), which ships one, or
put any openssl on PATH and rerun. To generate the pair yourself:
  openssl req -x509 -newkey rsa:4096 -nodes -keyout key.pem -out cert.pem `
    -days 3650 -subj "/CN=hostname.example.com"
'@
    }
    Write-Host "Generating the CA keypair with $opensslPath ..."
    & $opensslPath req -x509 -newkey rsa:4096 -nodes -keyout $key -out $cert `
        -days 3650 -subj '/C=US/ST=private/L=province/O=city/CN=hostname.example.com'
    if ($LASTEXITCODE -ne 0) { throw "openssl failed with exit code $LASTEXITCODE" }
}

Write-Host "Installed to $ScriptDir"
