# mpv-http-ytproxy

An mpv script that speeds up YouTube playback by making mpv fetch video in large
chunks instead of many small ones.

mpv requests YouTube media with small HTTP `Range` requests. YouTube throttles
per-request, so many small requests stream far slower than a few large ones.
This project ships a tiny TLS man-in-the-middle proxy that rewrites every
`Range` header to ask for a fixed chunk size (10 MiB by default), plus a Lua
script that starts the proxy and points mpv at it whenever a YouTube URL is
opened.

Built on [hudsucker](https://github.com/omjadas/hudsucker) with rustls and
rcgen, so there is no OpenSSL anywhere in the dependency tree and a bare Rust
toolchain is enough to build it on Linux, macOS and Windows alike.

## How it works

- `main.lua` runs on mpv's `start-file` event. If the URL looks like YouTube or
  one of the front-ends that serve its media, it launches `http-ytproxy` once
  per mpv session, points `http-proxy` at it, and trusts the proxy's CA.
- `http-ytproxy` (`src/main.rs`) terminates TLS with a locally generated CA,
  rewrites `bytes=<start>-<end>` into `bytes=<start>-<start+chunk>`, and
  forwards the request upstream.

## Install

### Linux and macOS

```sh
./build.sh
```

That clones the repo, installs a Rust toolchain, builds the release binary,
copies it together with `main.lua` into `~/.config/mpv/scripts/http-ytproxy`,
and generates the CA keypair the proxy signs with. Set `MPV_SCRIPT_DIR` to
install somewhere else.

### Windows

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1
```

Installs into `%APPDATA%\mpv\scripts\http-ytproxy`; override with `-ScriptDir`.
Needs a Rust toolchain from [rustup](https://rustup.rs) and an `openssl` binary
on `PATH` for the one-off keypair — Git for Windows ships one at
`C:\Program Files\Git\usr\bin\openssl.exe`.

### Layout

mpv must load this as a **script directory**, because the binary and the CA sit
beside `main.lua` and the script locates them with
`mp.get_script_directory()`:

```
~/.config/mpv/scripts/http-ytproxy/
├── main.lua
├── http-ytproxy      (http-ytproxy.exe on Windows)
├── cert.pem
└── key.pem
```

Copying `main.lua` to `~/.config/mpv/scripts/http-ytproxy.lua` instead does not
work: for a single-file script `mp.get_script_directory()` returns nil, so
nothing beside it can be found. The script says so and disables itself rather
than failing with a Lua traceback.

If you must keep the flat layout, point at the assets explicitly:

```sh
mpv --script-opts=http-ytproxy-install-dir=~/.config/mpv/scripts/http-ytproxy ...
```

### By hand

```sh
cargo build --release

scriptdir=~/.config/mpv/scripts/http-ytproxy
mkdir -p "$scriptdir"
cp target/release/http-ytproxy main.lua "$scriptdir"
cd "$scriptdir"
openssl req -x509 -newkey rsa:4096 -nodes -keyout key.pem -out cert.pem \
  -days 3650 -subj "/C=US/ST=private/L=province/O=city/CN=hostname.example.com"
```

The key must be **unencrypted** (`-nodes`): rustls parses the PEM directly and
has no passphrase support. The CA only ever signs certificates for this
machine's own mpv, so it carries no trust beyond this install.

Running that `openssl` line from Git Bash on Windows needs one extra step —
Git Bash rewrites `/CN=...` into a Windows path and openssl then rejects it:

```sh
MSYS_NO_PATHCONV=1 openssl req -x509 -newkey rsa:4096 -nodes \
  -keyout key.pem -out cert.pem -days 3650 -subj "/CN=hostname.example.com"
```

`install.ps1` is unaffected, since PowerShell does no such rewriting.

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
| `http-ytproxy-install-dir=<path>` | — | Where the binary and CA live, if not beside `main.lua` |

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
| `-k` | `key.pem` | CA private key, unencrypted |
| `-r` | `10485760` | Chunk size in bytes |
| `--ready-file` | — | File to write the bound port into once listening |
| `--await-file` | — | Block until that file exists, then exit |
| `--await-timeout` | `5` | Seconds `--await-file` waits |
| `--log-level` | `warn` | `error`, `warn`, `info`, `debug` or `trace`; `RUST_LOG` overrides |

`Range` headers that cannot be widened safely are forwarded untouched: suffix
ranges (`bytes=-500`), multi-range requests, and non-`bytes` units.

The Lua script launches the proxy with `-p 0` and waits on `--ready-file` before
pointing mpv at it, so it never collides with a port already in use and never
sets `http-proxy` to a port that is not listening yet. If the proxy exits, the
next file starts a fresh one.

`--await-file` exists so the script can block without a `sleep` command, which
Windows does not have.

## TLS

mpv is pointed at the proxy's CA with `tls-ca-file` and left verifying
(`tls-verify=yes`), rather than having verification switched off. Every leaf
certificate the proxy mints is signed by that CA, and while `http-proxy` is set
all traffic goes through the proxy, so nothing else needs the system trust
store.

Upstream connections are verified against the Mozilla root set bundled by
webpki-roots.

## Caveats

- `http-proxy` and the TLS settings stay set for the rest of the mpv session
  once a supported URL has been played.
- The proxy listens on loopback only.

## Development

```sh
cargo test                                # Rust unit tests
cargo clippy --all-targets -- -D warnings
./tests/run-lua-tests.sh                  # drives main.lua with a stubbed mpv API
```

CI builds, tests, lints, and smoke-tests the proxy on Linux, macOS and Windows,
and runs the Lua tests on Linux. The smoke test asserts that the proxy mints a
certificate the client accepts, not merely that the code compiles.

## Credits

Originally imported from [this gist](https://gist.github.com/ftk/253347b2c9a53bbd6087f086970106b6)
by ftk. TLS interception is handled by [hudsucker](https://github.com/omjadas/hudsucker).
