#!/bin/sh
# Run from the repository root after cargo build --release --locked.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# A regression in config discovery must not install into the real home.
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
export HOME="$tmp" XDG_CONFIG_HOME="$tmp/.config"
unset MPV_SCRIPT_DIR
export MPV_HOME="$tmp/mpv config"
legacy="$MPV_HOME/scripts/ytproxy"
dest="$MPV_HOME/scripts/http-ytproxy"
mkdir -p "$legacy"
echo '-- legacy' > "$legacy/main.lua"
if sh build.sh > "$tmp/output" 2>&1; then
    echo "Installed over a legacy proxy" >&2
    exit 1
fi
grep -q 'old proxy' "$tmp/output"
test ! -e "$dest"
mv "$legacy" "$tmp/backup"
sh build.sh
cmp main.lua "$dest/main.lua"
test -x "$dest/http-ytproxy"
test -s "$dest/cert.pem"
test -s "$dest/key.pem"
cp "$dest/key.pem" "$tmp/original.pem"
sh build.sh
cmp "$tmp/original.pem" "$dest/key.pem"
