# mpv-http-ytproxy

An mpv script that speeds up YouTube playback by making mpv fetch video in large
chunks instead of many small ones.

mpv requests YouTube media with small HTTP `Range` requests. YouTube throttles
per-request, so many small requests stream far slower than a few large ones.
This project ships a tiny TLS man-in-the-middle proxy that rewrites every
`Range` header to ask for a fixed chunk size (10 MiB by default), plus a Lua
script that starts the proxy and points mpv at it whenever a YouTube URL is
opened.

## How it works

- `main.lua` runs on mpv's `start-file` event. If the URL looks like YouTube (or
  an Invidious instance), it launches `http-ytproxy` once per mpv session, sets
  `http-proxy` to the local proxy, and sets `tls-verify=no`.
- `http-ytproxy` (`src/main.rs`) terminates TLS using a locally generated CA,
  rewrites `bytes=<start>-<end>` into `bytes=<start>-<start+chunk>`, and
  forwards the request upstream.

## Install

```sh
./build.sh
```

That clones the repo, installs a Rust toolchain, builds the release binary,
copies it together with `main.lua` into `~/.config/mpv/scripts/http-ytproxy`,
and generates the CA keypair the proxy signs with. It picks the right build
flags for Linux and macOS on its own. Set `MPV_SCRIPT_DIR` to install somewhere
else.

To build by hand instead:

```sh
cargo build --release                              # Linux
cargo build --release --features vendored-openssl  # macOS

scriptdir=~/.config/mpv/scripts/http-ytproxy
mkdir -p "$scriptdir"
cp target/release/http-ytproxy main.lua "$scriptdir"
cd "$scriptdir"
openssl req -x509 -newkey rsa:4096 -keyout key.pem -out cert.pem -days 3650 \
  -passout pass:"third-wheel" \
  -subj "/C=US/ST=private/L=province/O=city/CN=hostname.example.com"
```

The passphrase `third-wheel` is hardcoded in the proxy. The keypair only ever
signs certificates for this machine's own mpv, so it carries no trust beyond
this install.

### macOS

`third-wheel` depends on the `openssl` crate, so `openssl-sys` has to link a
real OpenSSL. macOS ships LibreSSL and no OpenSSL headers, so a plain
`cargo build` fails with:

```
Could not find directory of OpenSSL installation
```

The `vendored-openssl` feature fixes that by building a private OpenSSL from
source and linking it statically, which needs no Homebrew at all — only the
Xcode command line tools for a C compiler, `make`, and `perl`:

```sh
xcode-select --install
cargo build --release --features vendored-openssl
```

If you would rather link Homebrew's OpenSSL than vendor one:

```sh
brew install openssl@3
export OPENSSL_DIR=$(brew --prefix openssl@3)
cargo build --release
```

Two more macOS notes:

- mpv reads `~/.config/mpv`, so the install path is the same as on Linux. This
  targets the mpv CLI; IINA does not load mpv Lua scripts this way.
- `build.sh` prefers Homebrew's `openssl` binary for generating the keypair when
  it is installed, because the LibreSSL at `/usr/bin/openssl` writes encrypted
  keys with older defaults than the OpenSSL 3 the proxy reads them back with.

## Usage

Just play a YouTube URL. To disable the script for a single run:

```sh
mpv --script-opts=http-ytproxy=no https://youtu.be/...
```

The script stays out of the way if you already configured your own proxy —
either through mpv's `http-proxy` or through a `proxy=` entry in
`ytdl-raw-options`.

### Script options

| Option | Default | Meaning |
| --- | --- | --- |
| `http-ytproxy=no` | — | Disable the script entirely |
| `http-ytproxy-chunk-size=<bytes>` | `10485760` | Range chunk size |
| `http-ytproxy-log-level=<level>` | `warn` | Proxy log level |

```sh
mpv --script-opts=http-ytproxy-chunk-size=33554432 https://youtu.be/...
```

The script recognises `youtube.com`, `youtu.be`, `youtube-nocookie.com`,
`googlevideo.com`, and the Invidious/Piped front-ends.

## Proxy options

| Flag | Default | Meaning |
| --- | --- | --- |
| `-p` | `8080` | Port to bind on `127.0.0.1`; `0` lets the OS pick a free one |
| `-c` | `cert.pem` | CA certificate |
| `-k` | `key.pem` | CA private key |
| `-r` | `10485760` | Chunk size in bytes |
| `--ready-file` | — | File to write the bound port into once listening |
| `--log-level` | `warn` | `error`, `warn`, `info`, `debug` or `trace`; `RUST_LOG` overrides |

`Range` headers that cannot be widened safely are forwarded untouched: suffix
ranges (`bytes=-500`), multi-range requests, and non-`bytes` units.

The Lua script launches the proxy with `-p 0` and waits for `--ready-file`
before pointing mpv at it, so it never collides with a port already in use and
never sets `http-proxy` to a port that is not listening yet. If the proxy exits,
the next file starts a fresh one.

## TLS

mpv is pointed at the proxy's CA with `tls-ca-file` and left verifying
(`tls-verify=yes`), rather than having verification switched off. Every leaf
certificate the proxy mints is signed by that CA, and while `http-proxy` is set
all traffic goes through the proxy, so nothing else needs the system trust
store.

The CA keypair is generated locally at install time and signs certificates only
for this machine's own mpv, so it carries no trust beyond this install.

## Caveats

- The proxy only handles `CONNECT` (HTTPS). Plain-HTTP requests through it get a
  `400`.
- `http-proxy` and the TLS settings stay set for the rest of the mpv session
  once a supported URL has been played.
- The proxy listens on loopback only, and it does verify upstream server
  certificates.

## Development

```sh
cargo test                                # Rust unit tests
cargo clippy --all-targets -- -D warnings
./tests/run-lua-tests.sh                  # drives main.lua with a stubbed mpv API
```

CI builds, tests, lints, and smoke-tests the proxy on Linux and macOS, and runs
the Lua tests on Linux.

## Credits

Originally imported from [this gist](https://gist.github.com/ftk/253347b2c9a53bbd6087f086970106b6)
by ftk. TLS interception is handled by [third-wheel](https://github.com/campbellC/third-wheel).
