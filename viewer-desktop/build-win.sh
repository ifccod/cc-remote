#!/bin/bash
# 在 Linux 上用 MinGW-w64 交叉编译 Windows x64 控制端和测试程序。
# 需要 MinGW-w64 12 以上（Ubuntu 26.04 自带；24.04 的头文件缺 BCrypt 常量）。
# 需要：cmake ninja nasm xz bzip2 curl g++-mingw-w64-x86-64-posix
# 用法：build-win.sh <输出目录>。成品在 <输出目录>/dist。
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$1/download"
out=$(cd "$1" && pwd)
toolchain="$root/tests/windows/mingw-x64.cmake"
ffmpeg_sha=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
pins="$root/tailrtc/scripts/build_mbedtls_min.sh"
version=$(sed -n 's/^MBEDTLS_VERSION="\([^"]*\)"/\1/p' "$pins")
tls_sha=$(sed -n 's/^MBEDTLS_SHA256="\([^"]*\)"/\1/p' "$pins")

fetch() { # fetch <地址> <文件> <SHA-256>
    [[ -f "$2" ]] || curl -fsSL --retry 3 --proto '=https' -o "$2" "$1"
    echo "$3  $2" | sha256sum -c - >/dev/null || { echo "校验和不符：$2" >&2; rm -f "$2"; exit 1; }
}
fetch https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz "$out/download/ffmpeg.tar.xz" "$ffmpeg_sha"
fetch "https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-$version/mbedtls-$version.tar.bz2" "$out/download/mbedtls.tar.bz2" "$tls_sha"

if ! cmp -s "$root/viewer-desktop/cmake/ffmpeg-win.sh" "$out/ffmpeg/built-by"; then  # 参数变了就重编
    rm -rf "$out/ffmpeg"
    bash "$root/viewer-desktop/cmake/ffmpeg-win.sh" "$out/download/ffmpeg.tar.xz" "$ffmpeg_sha" "$out/ffmpeg"
    cp "$root/viewer-desktop/cmake/ffmpeg-win.sh" "$out/ffmpeg/built-by"
fi
if [[ ! -f "$out/mbedtls/lib/libmbedtls.a" ]]; then
    # 与 tests/windows/build-mingw.sh 用同一份精简配置。
    src="$out/mbedtls-$version"
    rm -rf "$src"
    tar --no-same-owner -xjf "$out/download/mbedtls.tar.bz2" -C "$out"
    cp "$root/tailrtc/third_party/mbedtls_tailrtc_config.h" "$src/include/mbedtls/mbedtls_config.h"
    cp "$root"/tailrtc/third_party/cng_alt/*.h "$src/include/mbedtls/"
    cmake -G Ninja -S "$src" -B "$out/mbedtls-build" "-DCMAKE_TOOLCHAIN_FILE=$toolchain" -DCMAKE_BUILD_TYPE=MinSizeRel \
        "-DCMAKE_INSTALL_PREFIX=$out/mbedtls" -DENABLE_PROGRAMS=OFF -DENABLE_TESTING=OFF -DMBEDTLS_FATAL_WARNINGS=OFF >/dev/null
    cmake --build "$out/mbedtls-build" --target install >/dev/null
fi
export TAILRTC_MBEDTLS_PREFIX="$out/mbedtls"
cmake -G Ninja -S "$root/viewer-desktop" -B "$out/build" "-DCMAKE_TOOLCHAIN_FILE=$toolchain" -DCMAKE_BUILD_TYPE=Release \
    "-DCC_FFMPEG_PREFIX=$out/ffmpeg"
cmake --build "$out/build"

rm -rf "$out/dist"
mkdir -p "$out/dist/tests" "$out/dist/licenses"
cp "$out/build/cc-remote-viewer.exe" "$root/THIRD_PARTY_LICENSES.md" "$root/LICENSE" "$out/dist/"
deps="$out/build/_deps"
cp "$deps/sdl3-src/LICENSE.txt" "$out/dist/licenses/SDL3.txt"
cp "$deps/imgui-src/LICENSE.txt" "$out/dist/licenses/Dear-ImGui.txt"
cp "$out/ffmpeg/COPYING.LGPLv2.1" "$out/dist/licenses/FFmpeg-LGPL-2.1.txt"
cp "$out/mbedtls-$version/LICENSE" "$out/dist/licenses/Mbed-TLS.txt"
# json.hpp 单文件里没有许可证全文，正文与 Dear ImGui 的 MIT 相同，只有版权行不同。
sed 's/^Copyright (c).*/Copyright (c) 2013-2025 Niels Lohmann/' "$deps/imgui-src/LICENSE.txt" > "$out/dist/licenses/nlohmann-json.txt"
cp "$out"/build/{unit,media_host,probe}.exe "$out/dist/tests/"
cp -r "$root"/viewer-desktop/tests/{loopback.py,ed25519.py,input-golden.txt,media} "$out/dist/tests/"
