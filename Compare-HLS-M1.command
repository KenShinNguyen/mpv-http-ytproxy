#!/bin/bash
set -eu
export PATH="/opt/homebrew/bin:$PATH"
cd "$(dirname "$0")"
echo "So sánh DASH và HLS 1080p. Mỗi lượt 30 giây. Không tua hoặc tạm dừng."
echo "Chỉ so sánh các lượt có status=ok. Dùng Fn+F8 để kiểm tra proxy."
exec python3 benchmark.py "${1:-https://www.youtube.com/watch?v=Pmd6knanPKw}" --profile youtube-brave
