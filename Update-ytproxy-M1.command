#!/bin/bash
# Update the two program files of an existing Apple Silicon installation.
set -euo pipefail
umask 077
stop() { printf 'Dừng: %s\n' "$*" >&2; exit 1; }
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || stop "Cần Terminal macOS chạy native ARM64."
[[ $EUID != 0 ]] || stop "Hãy chạy bằng tài khoản thường."
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
cd "$(dirname "$0")"
cfg=${MPV_HOME:-${XDG_CONFIG_HOME:-$HOME/.config}/mpv}
dest=${MPV_SCRIPT_DIR:-$cfg/scripts/http-ytproxy}
[[ "$dest" == /* && -f "$dest/main.lua" && -x "$dest/http-ytproxy" ]] || stop "Không tìm thấy bản ytproxy hiện tại trong $dest"
[[ -f "$dest/cert.pem" && -f "$dest/key.pem" ]] || stop "Thiếu chứng chỉ hoặc khóa hiện tại."
if pgrep -xi mpv >/dev/null; then stop "Thoát mpv bằng Command + Q trước."; fi
printf 'Thư mục cập nhật: %s\nGiữ chứng chỉ, khóa và cấu hình mpv hiện tại.\n' "$dest"
printf 'Biên dịch ytproxy và cài HLS Prefetch? [y/N] '
read -r answer
[[ $answer == Y || $answer == y ]] || exit 0
if ! command -v cargo >/dev/null; then
    [[ -x /opt/homebrew/bin/brew ]] || stop "Cần Rust và Cargo."
    printf 'Chưa có Cargo. Cài Rust bằng Homebrew? [y/N] '
    read -r answer
    [[ $answer == Y || $answer == y ]] || exit 0
    /opt/homebrew/bin/brew install rust
fi
export CARGO_TARGET_DIR="$PWD/target"
cargo build --release --locked
bin="$CARGO_TARGET_DIR/release/http-ytproxy"
"$bin" --help | grep -q -- '--hls-prefetch' || stop "Không nhận diện được bản mới."
if pgrep -xi mpv >/dev/null; then stop "mpv đang mở. Chưa thay tệp."; fi
backup=$(mktemp -d "$cfg/ytproxy-backup.XXXXXXXX")
cp -p "$dest/main.lua" "$dest/http-ytproxy" "$backup/"
echo "Sao lưu: $backup"
stage=$(mktemp -d "$dest/.update.XXXXXXXX")
cp "$bin" "$stage/http-ytproxy"
cp main.lua "$stage/main.lua"
chmod 700 "$stage/http-ytproxy"
mv -f "$stage/http-ytproxy" "$dest/http-ytproxy"
if ! mv -f "$stage/main.lua" "$dest/main.lua"; then
    cp -p "$backup/http-ytproxy" "$stage/http-ytproxy"
    mv -f "$stage/http-ytproxy" "$dest/http-ytproxy"
    stop "Cài Lua thất bại, đã khôi phục chương trình cũ."
fi
rmdir "$stage"
echo "UPDATE OK — HLS Prefetch. Mở lại mpv để sử dụng."
