#!/bin/sh
set -eux

# clone repo
git clone https://github.com/spvkgn/mpv-http-ytproxy.git
cd mpv-http-ytproxy

# install Rust toolchain and build
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
. "$HOME/.cargo/env"
export PATH=$PATH:/usr/local/cargo/bin

# rustls all the way down, so this needs nothing installed beyond the toolchain
# on any platform
cargo build --release

# install lua script to mpv dir
scriptdir=${MPV_SCRIPT_DIR:-$HOME/.config/mpv/scripts/http-ytproxy}
mkdir -p "$scriptdir"
# plain "cp src... dir": the -t flag is a GNU extension that BSD cp on macOS
# does not have
cp target/release/http-ytproxy main.lua "$scriptdir"
cd "$scriptdir"

# generate private keys for mitm proxy (they don't matter)
# -nodes leaves the key unencrypted, which rustls requires: it parses the PEM
# directly and has no passphrase support
openssl req -x509 -newkey rsa:4096 -nodes -keyout key.pem -out cert.pem -days 3650 -subj "/C=US/ST=private/L=province/O=city/CN=hostname.example.com"
chmod 600 key.pem
echo done!
