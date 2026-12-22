#!/bin/bash
# 在 Linux 上交叉编译 Windows 版 FFmpeg 静态库，只含 H.264/H.265 和 Opus 解码，按 LGPL 2.1+ 配置。
# 用法：ffmpeg-win.sh <源码包> <SHA-256> <安装目录>
set -euo pipefail
echo "$2  $1" | sha256sum -c - >/dev/null
mkdir -p "$3"
prefix=$(cd "$3" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tar -xJf "$1" -C "$work" --strip-components=1
mkdir "$work/build"
cd "$work/build"
# d3d11va2 复用 d3d11va 的目标文件，两个都要开，否则链接失败。
../configure --prefix="$prefix" --arch=x86_64 --target-os=mingw32 --cross-prefix=x86_64-w64-mingw32- \
    --cc=x86_64-w64-mingw32-gcc-posix --enable-static --disable-shared --disable-debug --enable-small \
    --disable-autodetect --disable-everything --disable-programs --disable-doc --disable-network \
    --disable-avformat --disable-avfilter --disable-avdevice --disable-swscale \
    --enable-decoder=h264 --enable-decoder=hevc --enable-decoder=opus --enable-parser=h264 --enable-parser=hevc \
    --enable-d3d11va --enable-hwaccel=h264_d3d11va --enable-hwaccel=h264_d3d11va2 \
    --enable-hwaccel=hevc_d3d11va --enable-hwaccel=hevc_d3d11va2 > configure.log
grep -q '^License: LGPL version 2.1 or later' configure.log
make -j"$(nproc)" install > make.log 2>&1 || { tail -40 make.log; exit 1; }
cp ../COPYING.LGPLv2.1 "$prefix/"
