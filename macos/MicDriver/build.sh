#!/bin/bash
# 用法：build.sh 输出目录 [架构]。SIGN_IDENTITY 为空时临时签名。
set -euo pipefail
cd "$(dirname "$0")"
out="$1/CCRemoteMic.driver"
arch=${2:-arm64}
rm -rf "$out"
mkdir -p "$out/Contents/MacOS"
cp Info.plist LICENSE "$out/Contents/"
mkdir "$out/Contents/Resources" && mv "$out/Contents/LICENSE" "$out/Contents/Resources/GPL-3.0.txt"
clang -bundle -target "$arch-apple-macosx13.0" -Os -Wno-format-extra-args -include config.h BlackHole.c \
    -framework CoreAudio -framework CoreFoundation -framework Accelerate -o "$out/Contents/MacOS/CCRemoteMic"
strip -x "$out/Contents/MacOS/CCRemoteMic"
codesign --force --timestamp=none --sign "${SIGN_IDENTITY:--}" "$out"
codesign --verify --strict "$out"
printf '%s\n' "$out"
