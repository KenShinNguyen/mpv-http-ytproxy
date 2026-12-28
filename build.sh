#!/bin/sh
# Installs or updates http-ytproxy. Safe to re-run: it updates an existing
# checkout rather than failing on a second clone.
set -eu

REPO_URL=${REPO_URL:-https://github.com/KenShinNguyen/mpv-http-ytproxy.git}
cfg=${MPV_HOME:-${XDG_CONFIG_HOME:-$HOME/.config}/mpv}
scriptdir=${MPV_SCRIPT_DIR:-$cfg/scripts/http-ytproxy}
# Resolve a relative override before changing into the checkout.
case "$scriptdir" in
    /*) ;;
    *) scriptdir="$PWD/$scriptdir" ;;
esac
legacy=$(dirname "$scriptdir")/ytproxy
if [ -f "$legacy/main.lua" ]; then
    echo "Move $legacy outside mpv's scripts directory before installing. The old proxy disables TLS verification." >&2
    exit 1
fi
umask 077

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
cargo build --release --locked

# mpv only exposes the script's directory when it loads the script as a
# directory, so the binary and CA can sit beside main.lua. A stale single-file
# install shadows that and breaks the script.
rm -f "$(dirname "$scriptdir")/http-ytproxy.lua"

mkdir -p "$scriptdir"
# Copy beside the target and rename over it. Copying straight onto the binary
# fails with "Text file busy" on Linux while an open mpv is running the proxy,
# and on macOS rewriting a running binary in place gets it killed. A rename
# swaps the file without touching the one already running.
for f in target/release/http-ytproxy main.lua; do
    name=$(basename "$f")
    cp "$f" "$scriptdir/.$name.new"
    mv -f "$scriptdir/.$name.new" "$scriptdir/$name"
done
cd "$scriptdir"

# The CA only ever signs certificates for this machine's own mpv. The proxy
# generates it itself, so no openssl is needed. Keys from before the rustls
# switch were passphrase-encrypted, which rustls cannot read, and are replaced.
if [ ! -f key.pem ] || [ ! -f cert.pem ] || grep -q ENCRYPTED key.pem; then
    ./http-ytproxy --generate-ca -c cert.pem -k key.pem
    echo "generated a new CA in $scriptdir"
else
    echo "kept the existing CA in $scriptdir"
fi
echo done!
