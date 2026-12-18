#!/bin/bash
set -eu
export PATH="/opt/homebrew/bin:$PATH"
cd "$(dirname "$0")"
echo "So sánh HLS 1080p trên cùng video YouTube, dùng profile youtube-brave."
echo "Hai lượt, mỗi lượt 30 giây. Không tua hoặc tạm dừng khi đo."
for depth in 0 4; do
    echo "hls-prefetch=$depth"
    mpv --profile=youtube-brave --no-resume-playback --no-save-position-on-quit --quiet \
        --script="$PWD/tests/measure-hls.lua" --script-opts-append="http-ytproxy-hls-prefetch=$depth" \
        --ytdl-format='b[protocol^=m3u8][height=1080][language^=en]' \
        'https://www.youtube.com/watch?v=Pmd6knanPKw' || echo "Kiểm tra lỗi phát ở trên."
done
