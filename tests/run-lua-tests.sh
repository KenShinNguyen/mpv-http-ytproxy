#!/bin/sh
# Builds a throwaway install directory the way build.sh would, then drives
# main.lua through it with a stubbed mpv API. The proxy binary and the ready
# file handshake are real, so this covers the Lua and Rust sides together.
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
lua=${LUA:-lua5.2}
binary="$repo/target/release/http-ytproxy"

if [ ! -x "$binary" ]; then
    echo "build the release binary first: cargo build --release" >&2
    exit 1
fi

install_dir=$(mktemp -d)
trap 'pkill -f "http-ytproxy.*$install_dir" >/dev/null 2>&1 || true; rm -rf "$install_dir"' EXIT

cp "$binary" "$repo/main.lua" "$install_dir"
openssl req -x509 -newkey rsa:2048 -keyout "$install_dir/key.pem" \
    -out "$install_dir/cert.pem" -days 1 -passout pass:"third-wheel" \
    -subj "/CN=hostname.example.com" 2>/dev/null

cd "$install_dir"
INSTALL_DIR="$install_dir" "$lua" "$repo/tests/main_lua_test.lua"
