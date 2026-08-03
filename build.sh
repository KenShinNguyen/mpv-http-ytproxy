#!/bin/sh
# Installs or updates http-ytproxy. Safe to re-run: it updates an existing
# checkout rather than failing on a second clone.
set -eu

REPO_URL=${REPO_URL:-https://github.com/KenShinNguyen/mpv-http-ytproxy.git}
scriptdir=${MPV_SCRIPT_DIR:-$HOME/.config/mpv/scripts/http-ytproxy}

# Run from inside a checkout, use it. Otherwise clone one, or update the one a
# previous run left behind.
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -f "$here/Cargo.toml" ]; then
    cd "$here"
elif [ -d mpv-http-ytproxy/.git ]; then
    cd mpv-http-ytproxy
    git pull --ff-only
else
    git clone "$REPO_URL" mpv-http-ytproxy
    cd mpv-http-ytproxy
fi

# install Rust toolchain and build
if ! command -v cargo >/dev/null 2>&1; then
    [ -f "$HOME/.cargo/env" ] || curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
    . "$HOME/.cargo/env"
fi

# rustls all the way down, so this needs nothing installed beyond the toolchain
# on any platform
cargo build --release

# mpv only exposes the script's directory when it loads the script as a
# directory, so the binary and CA can sit beside main.lua. A stale single-file
# install shadows that and breaks the script.
rm -f "$(dirname "$scriptdir")/http-ytproxy.lua"

mkdir -p "$scriptdir"
# plain "cp src... dir": the -t flag is a GNU extension that BSD cp on macOS
# does not have
cp target/release/http-ytproxy main.lua "$scriptdir"
cd "$scriptdir"

# generate private keys for mitm proxy (they don't matter)
# -nodes leaves the key unencrypted, which rustls requires: it parses the PEM
# directly and has no passphrase support. Keys from before the rustls switch
# were passphrase-encrypted and have to be replaced.
if [ ! -f key.pem ] || [ ! -f cert.pem ] || grep -q ENCRYPTED key.pem; then
    rm -f key.pem cert.pem
    openssl req -x509 -newkey rsa:4096 -nodes -keyout key.pem -out cert.pem -days 3650 -subj "/C=US/ST=private/L=province/O=city/CN=hostname.example.com"
    chmod 600 key.pem
    echo "generated a new CA in $scriptdir"
else
    echo "kept the existing CA in $scriptdir"
fi
echo done!
