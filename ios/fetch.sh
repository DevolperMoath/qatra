#!/bin/bash
# ينزّل Python للآيفون ومكتبات المحرك (يحتاج python3.13)
set -euo pipefail
cd "$(dirname "$0")"
V=3.13-b20; F=Python-3.13-iOS-support.b20.tar.gz
SUM=817b564fc4cc89be39ae1b165c8e1840efcbbfa3dfdd4e66dc2937319ce229a5
if [ ! -d Python.xcframework ]; then
  curl -fsSL -o "$F" "https://github.com/beeware/Python-Apple-support/releases/download/$V/$F"
  echo "$SUM  $F" | shasum -a 256 -c -
  tar xzf "$F" Python.xcframework; rm -f "$F"
fi
python3.13 -m pip install -q --upgrade --no-compile --target app_packages yt-dlp yt-dlp-ejs certifi
python3.13 -m compileall -q --invalidation-mode unchecked-hash app_packages/yt_dlp app_packages/yt_dlp_ejs app_packages/certifi || true
