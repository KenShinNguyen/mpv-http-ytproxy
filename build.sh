#!/bin/sh
set -eux

# clone repo
git clone https://github.com/spvkgn/mpv-http-ytproxy.git
cd mpv-http-ytproxy

# install Rust toolchain and build
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
. "$HOME/.cargo/env"
export PATH=$PATH:/usr/local/cargo/bin

# macOS ships LibreSSL and no OpenSSL headers, so openssl-sys has no system
# OpenSSL to link against and the build fails with "Could not find directory of
# OpenSSL installation". Build a private copy from source there instead.
case "$(uname -s)" in
    Darwin) cargo build --release --features vendored-openssl ;;
    *)      cargo build --release ;;
esac

# install lua script to mpv dir
scriptdir=${MPV_SCRIPT_DIR:-$HOME/.config/mpv/scripts/http-ytproxy}
mkdir -p "$scriptdir"
# plain "cp src... dir": the -t flag is a GNU extension that BSD cp on macOS
# does not have
cp target/release/http-ytproxy main.lua "$scriptdir"
cd "$scriptdir"

# macOS ships LibreSSL as /usr/bin/openssl, which writes the encrypted key with
# older defaults than the OpenSSL 3 the proxy links against. Prefer Homebrew's
# openssl when it is installed; elsewhere this just resolves to plain "openssl".
openssl_bin=openssl
for candidate in /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl; do
    if [ -x "$candidate" ]; then
        openssl_bin=$candidate
        break
    fi
done

# generate private keys for mitm proxy (they don't matter)
"$openssl_bin" req -x509 -newkey rsa:4096 -keyout key.pem -out cert.pem -days 3650 -passout pass:"third-wheel" -subj "/C=US/ST=private/L=province/O=city/CN=hostname.example.com"
echo done!
