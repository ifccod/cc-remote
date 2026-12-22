#!/usr/bin/env bash
# Offline cross-build only. Run on Linux in an isolated build directory.
# The source tree and the downloaded release archive may both be read-only.
set -euo pipefail
umask 077
if [[ $# != 2 ]]; then
    echo "Usage: bash tests/windows/build-mingw.sh MBEDTLS_ARCHIVE OUTPUT_DIRECTORY" >&2
    exit 2
fi
root=$(cd "$(dirname "$0")/../.." && pwd)
toolchain="$root/tests/windows/mingw-x64.cmake"
pins="$root/tailrtc/scripts/build_mbedtls_min.sh"
version=$(sed -n 's/^MBEDTLS_VERSION="\([^"]*\)"/\1/p' "$pins")
sha=$(sed -n 's/^MBEDTLS_SHA256="\([^"]*\)"/\1/p' "$pins")
[[ "$version" =~ ^[0-9]+[.][0-9]+[.][0-9]+$ && "$sha" =~ ^[a-f0-9]{64}$ ]]
actual=$(sha256sum < "$1")
if [[ "${actual%% *}" != "$sha" ]]; then
    echo "Mbed TLS $version archive checksum mismatch" >&2
    exit 1
fi

mkdir -p -- "$2"
out=$(cd "$2" && pwd)
export CMAKE_BUILD_PARALLEL_LEVEL=${CMAKE_BUILD_PARALLEL_LEVEL:-2}
export TAILRTC_MBEDTLS_PREFIX="$out/mbedtls"
src="$out/source/mbedtls-$version"
mkdir -p "$out/source"
tar --no-same-owner -xjf "$1" -C "$out/source"
cp "$root/tailrtc/third_party/mbedtls_tailrtc_config.h" "$src/include/mbedtls/mbedtls_config.h"
cp "$root"/tailrtc/third_party/cng_alt/*.h "$src/include/mbedtls/"

common=(-G Ninja "-DCMAKE_TOOLCHAIN_FILE=$toolchain")
tls=(-S "$src" -DCMAKE_BUILD_TYPE=MinSizeRel "-DCMAKE_INSTALL_PREFIX=$TAILRTC_MBEDTLS_PREFIX"
     -DENABLE_PROGRAMS=OFF -DENABLE_TESTING=OFF -DMBEDTLS_FATAL_WARNINGS=OFF
     -DUSE_STATIC_MBEDTLS_LIBRARY=ON -DUSE_SHARED_MBEDTLS_LIBRARY=OFF)
cmake "${common[@]}" "${tls[@]}" -B "$out/tls-full"
cmake --build "$out/tls-full"
cmake --install "$out/tls-full"
cmake "${common[@]}" "${tls[@]}" -B "$out/tls-host" \
    "-DCMAKE_C_FLAGS_MINSIZEREL=-Os -DNDEBUG -DTAILRTC_DTLS_SERVER_ONLY=1"
cmake --build "$out/tls-host" --target mbedtls
cp "$out/tls-host/library/libmbedtls.a" "$TAILRTC_MBEDTLS_PREFIX/lib/libmbedtls_srv.a"

cmake "${common[@]}" -S "$root/tailrtc" -B "$out/rtc-win" -DCMAKE_BUILD_TYPE=Release \
    -DTAILRTC_BUILD_CLIENT=ON -DTAILRTC_BUILD_TESTS=ON -DTAILRTC_DTLS_SERVER_ONLY=OFF
cmake --build "$out/rtc-win"
cmake "${common[@]}" -S "$root/windows" -B "$out/win-unit" -DCMAKE_BUILD_TYPE=Release \
    -DTAILREMOTE_BUILD_TESTS=ON -DTAILREMOTE_HTTP_TESTS=ON
cmake --build "$out/win-unit"
