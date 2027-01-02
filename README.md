# mpv-http-ytproxy

The [Firefox + mpv 2.0 installer](https://github.com/KenShinNguyen/mpv-config/blob/master/SUITE.md) can also build and install this proxy with `--with-proxy`. This option requires Cargo.

An mpv script that speeds up YouTube playback by making mpv fetch video in large
chunks instead of many small ones.

mpv requests YouTube media with small HTTP `Range` requests. YouTube throttles
per-request, so many small requests stream far slower than a few large ones.
This project ships a tiny TLS man-in-the-middle proxy that rewrites ordinary
`Range` headers to ask for a fixed chunk size (10 MiB by default), plus a Lua
script that starts the proxy and points mpv at it whenever a YouTube URL is
opened.

Built on [hudsucker](https://github.com/omjadas/hudsucker) with rustls and
rcgen, so there is no OpenSSL anywhere in the dependency tree and a bare Rust
toolchain is enough to build it on Linux, macOS and Windows alike.

## Migrating from FirefoxTweaksVN

Close mpv. If you have `scripts/ytproxy/main.lua`, move the entire old
`ytproxy` directory outside mpv's `scripts` directory. Its startup hook
disables certificate verification. The installers stop if they find this
legacy directory beside the new one. Leave an existing `scripts/http-ytproxy`
installation in place. For a fresh install, let the installer create its
own CA and key. Never copy the old key or commit a local CA to Git.

## Updating with mpv-config

The [mpv-config updater](https://github.com/KenShinNguyen/mpv-config/tree/main/tools/update)
can build and install the proxy with `--with-proxy`. It checks the
`stream_open_filename` contract in [compatibility.json](compatibility.json)
and the order of the Lua hooks. It backs up the executable and Lua script
when replacing them, leaving the local CA and key in place. Its rollback
history covers updates made through that tool only.

## How it works

- `main.lua` runs as an `on_load` hook, ahead of mpv's `ytdl_hook`, so nothing
  is opened before the proxy is in place. If the URL looks like YouTube or one
  of the front-ends that serve its media, it launches `http-ytproxy` once per
  mpv session and, for that file only, points `http-proxy` at it and trusts
  the proxy's CA.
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
and generates the CA keypair the proxy signs with. The config directory follows
`MPV_HOME`, then `XDG_CONFIG_HOME/mpv`, then `~/.config/mpv`. Set
`MPV_SCRIPT_DIR` to override the entire destination.

Re-running it updates an existing install, even with mpv open: files are
swapped in by rename, so the proxy an open mpv is running keeps going and the
next mpv picks up the new one.

### Windows

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1
```

Installs into `%APPDATA%\mpv\scripts\http-ytproxy`, or into
`portable_config\scripts\http-ytproxy` when mpv is a portable install; override
with `-ScriptDir`. Close every mpv window first: Windows will not replace a
running `http-ytproxy.exe`, and the installer says so if one is.

No Rust needed. With a working Rust toolchain the installer builds the proxy;
without one, or if the build fails, it downloads the binary CI built from the
latest `main` (the [`latest` release](../../releases/tag/latest)) and checks its
SHA-256. Building on Windows needs the Visual Studio C++ Build Tools for
`link.exe` as well as Rust, several GB for one small exe, so `-Prebuilt` goes
straight to the download:

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1 -Prebuilt
```

`main.lua` comes from your checkout and the binary from the latest `main`, so
keep the checkout on `main` and pulled; the installer warns when they differ.

To publish a numbered version, create a release with a new `v*` tag (such as
`v1.1.3`) on the Releases page, or push the tag. CI tests and builds that commit,
then attaches the binaries, `main.lua` and checksums to the release.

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
./http-ytproxy --generate-ca -c cert.pem -k key.pem
```

The CA only ever signs certificates for this machine's own mpv, so it carries
no trust beyond this install. You can skip that last step: `main.lua` generates
the pair itself on first use if either file is missing, so deleting both is
also how to replace a damaged CA.

A CA made any other way, such as with `openssl req -x509` by older versions of
the installers, is replaced automatically: `main.lua` starts the proxy with
`--upgrade-ca`. On macOS the system `openssl` is LibreSSL, and a CA made with it
was rejected by mpv's TLS with nothing more than `tls: Unknown error`.

## Usage

Just play a YouTube URL. To disable the script for a single run:

```sh
mpv --script-opts=http-ytproxy=no https://youtu.be/...
```

The script stays out of the way if you already configured your own proxy —
either through mpv's `http-proxy` or through a `proxy=` entry in
`ytdl-raw-options`.

### macOS M1

Ghi chú cho người dùng Apple Silicon cài mpv qua Homebrew

1. Nếu đã có ytproxy, thoát mpv bằng Cmd+Q. Từ thư mục mã nguồn đã giải nén bên ngoài thư mục cấu hình, chạy `./Update-ytproxy-M1.command` trong Terminal ARM64. Script biên dịch bằng Cargo nếu máy có Rust; nếu không, hoặc khi thêm `--prebuilt`, script tải bản dựng sẵn từ GitHub và kiểm tra SHA-256. Script sao lưu chương trình và Lua rồi giữ nguyên chứng chỉ, khóa riêng và cấu hình. Khi cài lần đầu, xem mục Linux and macOS.
2. Đăng nhập YouTube trong Brave và dùng [cấu hình mpv có profile youtube-brave](https://github.com/KenShinNguyen/mpv-config). Kiểm tra bằng `mpv --profile=youtube-brave "https://www.youtube.com/watch?v=Pmd6knanPKw"`. Với cấu hình tự động trên macOS, có thể bỏ `--profile=youtube-brave`.
3. Chạy `./Compare-HLS-M1.command` hoặc truyền một URL YouTube làm đối số đầu tiên. Cần Python 3.9+. Để phát liên tục năm lượt 30 giây, không tua. Chỉ so sánh dòng JSON có `status=ok`, cùng codec và tốc độ khung hình. Dùng F8 hoặc Fn+F8 để xem thống kê.
4. Nếu báo `Requested format is not available`, kiểm tra bằng `yt-dlp --cookies-from-browser brave -F "https://www.youtube.com/watch?v=Pmd6knanPKw"`. Bài đo cần HLS 1080p tiếng Anh. Mã 616 tùy video và tài khoản. Nếu lỗi kết nối lặp lại khi đang xem, thử thêm `--script-opts-append=http-ytproxy-hls-prefetch=0` để đối chiếu.

### YouTube HLS and Premium 1080p

For an existing Apple Silicon installation, quit mpv, extract this source
tree and run `Update-ytproxy-M1.command`. The updater builds the locked Rust
dependencies locally or, without Rust or with `--prebuilt`, downloads the binary
and `main.lua` CI built from the latest `main` and checks their SHA-256. It backs up the binary and Lua script before swapping
them. It uses `MPV_HOME` when set. Keep the binary and Lua script together.
The updater leaves the CA files alone. The existing startup check for an
obsolete or mismatched CA still applies.

To test a video for which your account has format 616, use your existing
mpv profile for authentication. For example, if you have a youtube-brave
profile, add `--profile=youtube-brave` to the command below.

```sh
mpv --ytdl-format='616+ba' --script-opts-append=http-ytproxy-log-level=http_ytproxy=info 'https://www.youtube.com/watch?v=VIDEO_ID'
```

Look for `HLS VOD playlist` and `HLS segment` with `hit=true`. A hit means
mpv reused an in-flight or finished fetch. It does not measure a speedup.
For comparison, add `--script-opts-append=http-ytproxy-hls-prefetch=0` to
play HLS directly. This leaves DASH proxying enabled on subsequent videos.

- macOS tries the proxy for YouTube VOD playlists such as itag 616. Live
  and unclassified HLS streams still go direct on macOS. Other platforms
  retain their normal routing for live streams. No live segments are prefetched.
- The proxy learns exact HTTPS media URLs from a completed Googlevideo
  playlist (up to 2 MiB and 8192 segments). It skips master, encrypted,
  byte-range and incomplete lists. The first matching GET starts downloads.
  Seeking replaces the lookahead window. Signed query strings are preserved.
  Credentials and custom headers are not copied to prefetched URLs.
- The window starts with 3 future segments and adapts between 1 and 4, limited
  to 8 MiB of payload each. After 30 seconds of inactivity the next request
  discards pending results. Nothing is cached on disk. Prefetch can consume
  additional bandwidth if playback stops or seeks frequently.
- On a failed fetch or a wait over 4 seconds, the proxy forwards the original
  request with its original range. If playback errors or buffers for 6 seconds,
  Lua replays the same playlist entry directly once, retaining the last sampled
  position for VOD when available. The entire entry, including separate audio,
  then goes direct. No format downgrade is requested. mpv may report an
  earlier open failure on exit even when the second attempt played successfully.

### Adaptive HLS playback

Press F8 (Fn+F8 on some Macs) for a four-second status display. Hits include
in-flight requests reused by the player. The counters cover the current media
playlist and refresh once a second. The temporary stats file contains numbers
only. A high hit ratio alone does not establish a speedup.

Requests waiting 300 ms or more increase lookahead. Four consecutive hits
under 80 ms reduce it. Seeking resets it to one and drops irrelevant jobs.
A failed fetch halves the target. The HTTPS pool keeps up to five idle
connections per host and retires them after 12 seconds. For a network error,
timeout, HTTP 408 or selected 5xx responses, the segment downloader retries
once after 150 ms. The existing four-second player wait limit still applies.
This retry only covers HLS segments handled by the downloader.

YouTube links now request default and web_safari clients together when
yt-dlp has no explicit extractor arguments. Existing cookies and format
preferences are preserved. No subscription or format is guaranteed.

### Faster startup

Most of the wait before a video starts is yt-dlp, not the download. The optional
[`extras/yt-fast.lua`](extras/yt-fast.lua) asks it for the `visionos` client
only, which needs no JavaScript challenge solving. On one Windows 10 machine
yt-dlp went from 9.6 to 5.9 seconds, with format 616 still offered. On an Apple
Silicon MacBook, a live stream that read cookies from Brave went from 12.1 to 4.1.

Copy it into mpv's `scripts` directory, beside the `http-ytproxy` directory, not
inside it. The installers do not. Delete the file to go back.

- Single videos and live streams, opened in mpv or sent from a browser through
  `mpv://`. Playlists and channel pages keep the usual options.
- Account cookies are left out of the first attempt, since the client cannot use
  them. If yt-dlp fails, the video is reopened once with the usual options and
  cookies, so videos that need an account take longer to open.
- It cannot tell when a video opens with fewer formats or subtitles than usual.
- Your own `extractor-args` in `ytdl-raw-options` take precedence. While the
  script applies, `web_safari` is not requested.
- Requires a recent mpv (the retry reads `user-data/mpv/ytdl/json-subprocess-result`)
  and a yt-dlp that has the `visionos` client.

`--script-opts-append=yt-fast-enabled=no` turns it off for one run.

### DASH and HLS benchmark

Use a long YouTube VOD with English 1080p audio/video options in both transports.
Run from the repository root with mpv, yt-dlp and Python 3.9+ available.
The M1 launcher uses the youtube-brave profile. The Python runner uses the
normal mpv configuration unless a profile is supplied.

```sh
python3 benchmark.py --self-test --seconds 2
python3 benchmark.py "https://youtu.be/VIDEO_ID" --seek-at 12 --output results.jsonl
python3 benchmark.py "https://youtu.be/VIDEO_ID" --modes dash-fixed dash-adaptive
```

Each mode starts a new player. The default sequence is direct DASH, fixed
DASH proxy, adaptive DASH proxy, direct HLS and HLS with prefetch. Samples
last 30 seconds after the first playback restart. Optional seeking advances
10 seconds. Reports omit URLs and cookies. The command exits nonzero for
missing samples, unexpected routes, reloads, wrong resolutions or incomplete
seeks. Compare only successful runs with matching codecs and frame rates.
Repeat in reverse order with `--modes` to check for warm cache effects.

- `startup_s` starts at Lua script initialization. `seek_s` ends at playback restart.
- `stalls` and `stall_s` sample cache pauses every 200 ms. `buffer_s` is the
  final buffered duration. `cache_mbps`, when available, averages mpv's cache
  read rate, which includes idle periods and is not a network speed test.
- On POSIX, `cpu_s` and the sampled peak `sampled_rss_mib` cover the mpv
  process alone. RSS is sampled once a second when ps is available.
- The offline self-test uses synthetic frames. It checks collection only.

### Adaptive DASH ranges

Enable `--script-opts-append=http-ytproxy-adaptive-chunks=yes` to start at
2 MiB per stream and after nonsequential reads. Fully delivered ranges
under one second double the next size. Over three seconds or a successful
retry halves it. Other samples leave it unchanged. The floor is 1 MiB,
subject to the configured limit, and the ceiling is the smaller of `-r`
and 24 MiB. Zero disables rewriting. The controller tracks eight media URI
hashes in memory and ignores short tails and superseded responses. Delivery
time includes downstream backpressure. HLS segments keep their own prefetch
logic. Use the same revision of main.lua and the Rust binary.

### Script options

| Option | Default | Meaning |
| --- | --- | --- |
| `http-ytproxy=no` | — | Disable the script entirely |
| `http-ytproxy-chunk-size=<bytes>` | `10485760` | Fixed size or adaptive ceiling |
| `http-ytproxy-adaptive-chunks=yes` | disabled | Adapt DASH range sizes |
| `http-ytproxy-hls-prefetch=<count>` | `4` | Maximum adaptive lookahead (1–4). Set 0 for direct HLS playback |
| `http-ytproxy-web-safari=no` | enabled | Leave YouTube extractor arguments alone |
| `http-ytproxy-log-level=<level>` | `warn` | Proxy log level |
| `http-ytproxy-install-dir=<path>` | — | Where the binary and CA live, if not beside `main.lua` |
| `http-ytproxy-extra-hosts=<a,b>` | — | More hosts to proxy, e.g. your own Invidious/Piped instance; subdomains included |

```sh
mpv --script-opts=http-ytproxy-chunk-size=33554432 https://youtu.be/...
```

Options can also live in `script-opts/http-ytproxy.conf`, one `key=value` per
line without the `http-ytproxy-` prefix.

The script recognises `youtube.com`, `youtu.be`, `youtube-nocookie.com`,
`googlevideo.com`, and the Invidious/Piped front-ends, matched on the host (a
URL that only mentions `youtube.com` in its query string is left alone). It
also handles `ytdl://<video id>`, `ytdl://<url>` and `ytsearch:` — the forms
history scripts such as memo replay.

## Proxy options

| Flag | Default | Meaning |
| --- | --- | --- |
| `-p` | `8080` | Port to bind on `127.0.0.1`; `0` lets the OS pick a free one |
| `-c` | `cert.pem` | CA certificate |
| `-k` | `key.pem` | CA private key, unencrypted |
| `-r` | `10485760` | Chunk size in bytes |
| `--adaptive-chunks` | disabled | Adapt eligible DASH ranges up to the configured ceiling |
| `--hls-prefetch` | `4` | Future segments per window, capped at 4. Zero disables prefetch |
| `--ready-file` | — | File to write the bound port into once listening, or `error: <reason>` if startup fails |
| `--generate-ca` | — | Write a new CA to `-c`/`-k` and exit |
| `--upgrade-ca` | — | Before starting, replace the CA at `-c`/`-k` unless `--generate-ca` made it and its key matches |
| `--await-file` | — | Block until that file exists, then exit |
| `--await-timeout` | `5` | Seconds `--await-file` waits |
| `--parent-pid` | — | Exit, removing the ready file, once this process exits |
| `--log-level` | `warn` | `error`, `warn`, `info`, `debug` or `trace`; `RUST_LOG` overrides |

A widened range asks for exactly one chunk: `bytes=N-` becomes
`bytes=N-(N+chunk-1)`, range ends being inclusive.

`Range` headers that cannot be widened safely are forwarded untouched: suffix
ranges (`bytes=-500`), multi-range requests, and non-`bytes` units.

The Lua script launches the proxy with `-p 0` and waits on `--ready-file` before
pointing mpv at it, so it never collides with a port already in use and never
sets `http-proxy` to a port that is not listening yet.

If the proxy exits between files, the next YouTube file starts a fresh one. If
it exits while a file is playing, the script restarts it at once on the same
port. mpv opens every stream with `reconnect=1` and retries for up to 7
seconds, so playback carries on from the cache and reconnects by itself. Should
that port have been taken in the meantime, the proxy comes up on a new one and
the file is reloaded at the current position, since mpv only reads
`http-proxy` when it opens a stream. After 3 such restarts within a minute
the script gives up and plays without the proxy for the rest of the session. If it fails to start at all, the script shows the
proxy's own reason (a damaged key, say) and plays without it for the rest of
the session instead of stalling every following file.

`--await-file` exists so the script can block without a `sleep` command, which
Windows does not have.

## TLS

mpv is pointed at the proxy's CA with `tls-ca-file` and left verifying
(`tls-verify=yes`), rather than having verification switched off. Every leaf
certificate the proxy mints is signed by that CA, and while `http-proxy` is set
all traffic goes through the proxy, so nothing else needs the system trust
store.

Streams that bypass the proxy, such as live streams on macOS, keep mpv's own TLS
settings untouched.

Upstream connections are verified against the Mozilla root set bundled by
webpki-roots.

## Caveats

- `http-proxy` and the TLS settings are file-local: mpv restores them when the
  YouTube file ends, so the next local file or non-YouTube stream goes out
  directly.
- The script passes mpv's own pid as `--parent-pid`, so if mpv crashes or is
  killed the proxy notices within a second and exits instead of lingering.
- Each mpv process uses its own ready file (`.ready-port-<pid>`), so several
  mpv windows opened at once each get their own proxy.
- thumbfast's helper mpv runs with `--no-config` and fetches thumbnails
  directly, not through the proxy. That is fine: it reads a few KiB per seek,
  and widening those reads to 10 MiB would only slow thumbnails down.
- The proxy listens on loopback only.

## Development

```sh
cargo test                                # Rust unit tests
cargo clippy --all-targets -- -D warnings
./tests/run-lua-tests.sh                  # drives main.lua with a stubbed mpv API
```

CI builds, tests, lints, and smoke-tests the proxy on Linux, macOS and Windows,
and runs the Lua tests on Linux. The smoke test asserts that the proxy mints a
certificate the client accepts, not merely that the code compiles. A separate
workflow runs `cargo audit` when the dependencies change and once a week.

## Credits

Originally imported from [this gist](https://gist.github.com/ftk/253347b2c9a53bbd6087f086970106b6)
by ftk. TLS interception is handled by [hudsucker](https://github.com/omjadas/hudsucker).

### DASH recovery

For eligible Googlevideo GET requests, the proxy streams the initial 206 response immediately. On early EOF it requests only the missing bytes, up to three attempts per interrupted range with 150/300/600 ms backoff. Each continuation must match the byte interval, total length and original ETag when present. HTTP 429, redirects, mismatched responses and other permanent failures stop recovery. FFmpeg may still reconnect independently. Cookie and authorization headers disable proxy-level replay. HLS prefetch is unchanged.

On macOS or with adaptive chunks enabled, six seconds of cache pause without
progress or growth triggers one reload of the current DASH VOD at its sampled
position. The updated mpv-config selector can prefer muxed HLS for that
playlist ID. If the selector is missing, a manual format is active, or DASH
is selected again, DASH plays directly. An HLS proxy failure can still fall
back to direct HLS once. Pause and seeking suspend stall detection.
