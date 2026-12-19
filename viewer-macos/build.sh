#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/viewer-macos/.build"
mkdir -p "$out"
work=$(mktemp -d "$out/build.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
# 轻量视频路径测试不下载、不链接 WebRTC，也不需要 SwiftPM。
if [[ ${1:-} == --test-native ]]; then
    for unit in rtp_rtcp video_depacketizer; do
        clang -std=c11 -Wall -Wextra -Werror -O2 -Itailrtc/include -Itailrtc/src -c "tailrtc/src/$unit.c" -o "$work/$unit.o"
    done
    swiftc -O -D NATIVE_RTP_TEST -import-objc-header viewer-macos/Tests/NativeRTP.h \
        -Xcc -Itailrtc/include -Xcc -Itailrtc/src macos/Sources/TailRemote/Media/NativeVideoDecoder.swift viewer-macos/Tests/NativeVideo.swift \
        "$work/rtp_rtcp.o" "$work/video_depacketizer.o" -o "$work/native-video"
    "$work/native-video"
    exit 0
fi
mkdir "$work/download" "$work/sdk"
zip=${WEBRTC_ZIP:-"$out/webRTC-M158.zip"}
if [[ ! -f "$zip" ]]; then
    curl --fail --location --retry 2 --proto '=https' --proto-redir '=https' \
        https://github.com/stasel/WebRTC/releases/download/158.0.0/WebRTC-M158.xcframework.zip \
        -o "$work/download/sdk.zip"
    zip="$work/download/sdk.zip"
fi
printf 'dd26ba28fb9c8dbc82f4be3085e8d112a4e2a4e654e1786a9977a748c24c4912  %s\n' "$zip" | shasum -a 256 -c -
if [[ ! -f "$out/webRTC-M158.zip" ]]; then cp "$zip" "$out/webRTC-M158.zip"; fi
unzip -q "$zip" 'WebRTC.xcframework/macos-*/*' 'WebRTC.xcframework/LICENSE' -d "$work/sdk"
sdk="$work/sdk/WebRTC.xcframework/macos-x86_64_arm64"
common=(-target arm64-apple-macosx13.0 -F "$sdk" macos/Tests/MediaTransportTests/ReceiverDecoder.swift
    macos/Sources/TailRemote/Media/NativeVideoDecoder.swift
    macos/Sources/TailRemote/Platform/MacKeyCodes.swift viewer-macos/{Input,Tailnet,Connection,Desktop,Clipboard}.swift)
if [[ ${1:-} == --unified ]]; then
    swiftc -O -whole-module-optimization -parse-as-library -D CC_UNIFIED -module-name CCViewer \
        -emit-module -emit-module-path "$work/CCViewer.swiftmodule" -emit-object -o "$work/CCViewer.o" \
        "${common[@]}" viewer-macos/App.swift
    CC_VIEWER_DIR="$work" CC_WEBRTC_SDK="$sdk" bash macos/build.sh --release
    TAILREMOTE_SETTINGS_PATH="$work/check.json" macos/.build/LanRemote.app/Contents/MacOS/LanRemote --check
    exit 0
fi
if [[ ${1:-} == --test ]]; then
    swiftc -DCC_UNIFIED macos/Sources/TailRemote/Bonjour.swift tests/macos/BonjourTests.swift -o "$work/bonjour"
    "$work/bonjour"
    swiftc "${common[@]}" -Xlinker -rpath -Xlinker "$sdk" viewer-macos/Tests/HTTPSignaling.swift -o "$work/signaling"
    "$work/signaling"
    swiftc "${common[@]}" -Xlinker -rpath -Xlinker "$sdk" viewer-macos/Tests/Gestures.swift -o "$work/gestures"
    "$work/gestures"
    swiftc -D NATIVE_FACTORY_TEST -F "$sdk" -Xlinker -rpath -Xlinker "$sdk" \
        macos/Sources/TailRemote/Media/NativeVideoDecoder.swift macos/Tests/MediaTransportTests/ReceiverDecoder.swift \
        viewer-macos/Tests/NativeVideo.swift -o "$work/factory"
    "$work/factory"
    # 用 SwiftPM 的调试模块直接测试真实主机编解码器，无需 XCTest。
    if [[ -f macos/Package.resolved ]]; then cp macos/Package.resolved "$work/Package.resolved"; fi
    restore_lock() {
        if [[ ! -e macos/Package.resolved && -f "$work/Package.resolved" ]]; then cp "$work/Package.resolved" macos/; fi
    }
    trap 'restore_lock; rm -rf "$work"' EXIT
    # shortcut: Swift 6.4 默认 swiftbuild 后端不生成下面链接用的 Modules 和 Objects.LinkFileList，SwiftPM 移除 native 后端前需改为链接 swiftbuild 产物。
    TAILREMOTE_SKIP_WEBRTC=1 swift build --build-system native --package-path macos --product TailRemote
    b=$(TAILREMOTE_SKIP_WEBRTC=1 swift build --build-system native --package-path macos --show-bin-path)
    restore_lock
    swiftc "${common[@]}" -D LOOPBACK_TEST -D DECODER_PROBE -Xlinker -rpath -Xlinker "$sdk" -I "$b" -I "$b/CTailRTC.build" \
        -I "$b/VirtualDisplay.build" -I "$b/Modules" viewer-macos/App.swift viewer-macos/Tests/Loopback.swift \
        macos/Tests/MediaTransportTests/SyntheticMediaGenerator.swift @"$b/TailRemote.product/Objects.LinkFileList" \
        tailrtc/.deps/mbedtls-min/lib/lib{mbedtls_srv,mbedx509,mbedcrypto}.a -o "$work/loopback"
    CC_NATIVE_H264=0 "$work/loopback"
    CC_NATIVE_H264=1 "$work/loopback"
    exit 0
fi
app="$work/LanRemote Viewer.app"
contents="$app/Contents"
mkdir -p "$contents"/{MacOS,Frameworks,Resources}
cp viewer-macos/Info.plist "$contents/Info.plist"
cp macos/Packaging/TailRemote.icns "$contents/Resources/Viewer.icns"
cp LICENSE "$contents/Resources/AGPL-3.0.txt"
cp THIRD_PARTY_LICENSES.md "$contents/Resources/"
cp "$sdk/../LICENSE" "$contents/Resources/WebRTC-LICENSE.txt"
swiftc -O -D LANREMOTE_VIEWER "${common[@]}" macos/Sources/TailRemote/{Updater,UpdaterTypes,NonModalAlert,UI/AppLanguage,UI/AppLanguageStrings}.swift viewer-macos/App.swift -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' -o "$contents/MacOS/LanRemoteViewer"
framework="$contents/Frameworks/WebRTC.framework"
ditto "$sdk/WebRTC.framework" "$framework"
# ditto --arch arm64 keeps x86_64 on macOS 27, so thin the fat SDK binary explicitly.
lipo -thin arm64 "$sdk/WebRTC.framework/Versions/A/WebRTC" -output "$framework/Versions/A/WebRTC"
# Headers and Clang modules are build-time inputs and are not needed at runtime.
rm -rf "$framework/Versions/A/Headers" "$framework/Versions/A/Modules"
rm -f "$framework/Headers" "$framework/Modules"
strip -x "$framework/Versions/A/WebRTC"
strip -x "$contents/MacOS/LanRemoteViewer"
source macos/signing.sh
identity=${SIGN_IDENTITY:--}
codesign --force --timestamp=none --sign "$identity" "$framework"
codesign --force --timestamp=none --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$contents/Info.plist")
ditto -c -k --keepParent --norsrc "$app" "$work/Viewer.zip"
if [[ -e "$out/LanRemote Viewer.app" ]]; then mv "$out/LanRemote Viewer.app" "$work/previous.app"; fi
mv "$app" "$out/"
mv "$work/Viewer.zip" "$out/LanRemote-Viewer-$version-arm64.zip"
printf '构建完成 %s\n' "$out/LanRemote Viewer.app"
