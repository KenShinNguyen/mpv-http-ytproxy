#!/bin/bash
# Update the two program files of an existing Apple Silicon installation.
# Builds with Cargo when it is there; without it, or with --prebuilt, downloads
# the binary and main.lua CI published from the latest main.
set -euo pipefail
umask 077
stop() { printf 'Dừng: %s\n' "$*" >&2; exit 1; }
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || stop "Cần Terminal macOS chạy native ARM64."
prebuilt=
case "${1:-}" in
    '') ;;
    --prebuilt) prebuilt=1 ;;
    *) stop "Tham số không hợp lệ: $1 (chỉ có --prebuilt)" ;;
esac
[[ $EUID != 0 ]] || stop "Hãy chạy bằng tài khoản thường."
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
cd "$(dirname "$0")"
cfg=${MPV_HOME:-${XDG_CONFIG_HOME:-$HOME/.config}/mpv}
dest=${MPV_SCRIPT_DIR:-$cfg/scripts/http-ytproxy}
[[ ! -f "$(dirname "$dest")/ytproxy/main.lua" ]] || stop "Chuyển thư mục ytproxy cũ ra khỏi scripts trước khi cập nhật. Bản cũ tắt xác minh TLS."
[[ "$dest" == /* && -f "$dest/main.lua" && -x "$dest/http-ytproxy" ]] || stop "Không tìm thấy bản ytproxy hiện tại trong $dest"
[[ -f "$dest/cert.pem" && -f "$dest/key.pem" ]] || stop "Thiếu chứng chỉ hoặc khóa hiện tại."
if pgrep -xi mpv >/dev/null; then stop "Thoát mpv bằng Command + Q trước."; fi
printf 'Thư mục cập nhật: %s\nGiữ chứng chỉ, khóa và cấu hình mpv hiện tại.\n' "$dest"
if [[ -z $prebuilt ]] && ! command -v cargo >/dev/null; then
    echo "Chưa có Rust, dùng bản dựng sẵn."
    prebuilt=1
fi
if [[ -n $prebuilt ]]; then
    printf 'Tải bản dựng sẵn từ GitHub và cài? [y/N] '
else
    printf 'Biên dịch ytproxy và cài? [y/N] '
fi
read -r answer
[[ $answer == Y || $answer == y ]] || exit 0
if [[ -n $prebuilt ]]; then
    url=${YTPROXY_RELEASE_URL:-https://github.com/KenShinNguyen/mpv-http-ytproxy/releases/download/latest}
    asset=http-ytproxy-macos-arm64
    download=$(mktemp -d)
    trap 'rm -rf "$download"' EXIT
    for f in "$asset" main.lua "$asset.sha256"; do
        curl -fsSL --retry 3 -o "$download/$f" "$url/$f" || stop "Không tải được $f."
    done
    (cd "$download" && shasum -a 256 -c "$asset.sha256") || stop "Sai mã SHA-256, chưa thay tệp. Hãy chạy lại."
    bin="$download/$asset"
    lua="$download/main.lua"
    chmod 700 "$bin"
else
    export CARGO_TARGET_DIR="$PWD/target"
    cargo build --release --locked
    bin="$CARGO_TARGET_DIR/release/http-ytproxy"
    lua=main.lua
fi
"$bin" --help | grep -q -- '--hls-prefetch' || stop "Không nhận diện được bản mới."
if pgrep -xi mpv >/dev/null; then stop "mpv đang mở. Chưa thay tệp."; fi
backup=$(mktemp -d "$cfg/ytproxy-backup.XXXXXXXX")
cp -p "$dest/main.lua" "$dest/http-ytproxy" "$backup/"
echo "Sao lưu: $backup"
stage=$(mktemp -d "$dest/.update.XXXXXXXX")
cp "$bin" "$stage/http-ytproxy"
cp "$lua" "$stage/main.lua"
chmod 700 "$stage/http-ytproxy"
mv -f "$stage/http-ytproxy" "$dest/http-ytproxy"
if ! mv -f "$stage/main.lua" "$dest/main.lua"; then
    cp -p "$backup/http-ytproxy" "$stage/http-ytproxy"
    mv -f "$stage/http-ytproxy" "$dest/http-ytproxy"
    stop "Cài Lua thất bại, đã khôi phục chương trình cũ."
fi
rmdir "$stage"
echo "UPDATE OK. Mở lại mpv để sử dụng."
