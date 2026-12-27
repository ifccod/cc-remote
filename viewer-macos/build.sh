#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:---unified}
native=0
case "$mode" in
    --test-tailrtc) native=1; mode=--test ;;
    --unified-tailrtc) native=1; mode=--unified ;;
    --unified|--test|--test-native) ;;
    *) printf '用法：%s [--unified|--test|--test-native|--test-tailrtc|--unified-tailrtc]\n' "$0" >&2; exit 2 ;;
esac
out="$PWD/viewer-macos/.build"
mkdir -p "$out"
work=$(mktemp -d "$out/build.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
# 轻量视频路径测试不下载、不链接 WebRTC，也不需要 SwiftPM。
if [[ $mode == --test-native ]]; then
    for unit in rtp_rtcp video_depacketizer; do
        clang -std=c11 -Wall -Wextra -Werror -O2 -Itailrtc/include -Itailrtc/src -c "tailrtc/src/$unit.c" -o "$work/$unit.o"
    done
    swiftc -O -D NATIVE_RTP_TEST -import-objc-header viewer-macos/Tests/NativeRTP.h \
        -Xcc -Itailrtc/include -Xcc -Itailrtc/src macos/Sources/TailRemote/Media/NativeVideoDecoder.swift viewer-macos/Tests/NativeVideo.swift \
        "$work/rtp_rtcp.o" "$work/video_depacketizer.o" -o "$work/native-video"
    "$work/native-video"
    swiftc macos/Tests/MediaTransportTests/UDPImpairmentProxy.swift tests/macos/UDPProxyOrder.swift -o "$work/udp-order"
    "$work/udp-order"
    exit 0
fi
common=(-target arm64-apple-macosx13.0 macos/Sources/TailRemote/Media/NativeVideoDecoder.swift
    macos/Sources/TailRemote/Platform/{MacKeyCodes,ClipboardImage}.swift macos/Sources/TailRemote/Media/MicAudio.swift
    viewer-macos/{Input,Tailnet,Connection,Hosts,Stage,Desktop,Clipboard,Microphone}.swift)
if [[ $native == 1 ]]; then
    # Explicit opt-in. Do not resolve, download, link or embed the Google SDK.
    export TAILRTC_DTLS_SERVER_ONLY=0 TAILREMOTE_SKIP_WEBRTC=1
    prefix=${TAILRTC_MBEDTLS_PREFIX:-"$PWD/tailrtc/.deps/mbedtls-min"}
    [[ -f "$prefix/lib/libmbedtls.a" ]] || { echo "请先构建含客户端的 mbedTLS。" >&2; exit 1; }
    sdk=""
    common+=(-D CC_TAILRTC_VIEWER -I viewer-macos/TailRTC viewer-macos/TailRTC/*.swift)
    for unit in tailrtc_client tailrtc_client_os video_depacketizer; do
        clang -target arm64-apple-macosx13.0 -std=gnu11 -Wall -Wextra -Werror -Oz -DTAILRTC_IPV4_ONLY=1 \
            -Itailrtc/include -Itailrtc/src -I"$prefix/include" -c "tailrtc/src/$unit.c" -o "$work/$unit.o"
    done
    clang -target arm64-apple-macosx13.0 -fobjc-arc -Wall -Wextra -Werror -Oz -c viewer-macos/TailRTC/AudioPlayer.m -o "$work/AudioPlayer.o"
else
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
    common+=(-F "$sdk" macos/Tests/MediaTransportTests/ReceiverDecoder.swift)
fi
if [[ $mode == --unified ]]; then
    # 与 macos/build.sh 主机 release 的 Swift 体积参数保持一致；隐藏参数按编译器支持探测。
    size_flags=(-Osize -Xfrontend -disable-reflection-metadata)
    frontend_help="$(swiftc -frontend -help-hidden 2>/dev/null || true)"
    for flag in -disable-async-frame-push-pop-metadata -disable-concrete-type-metadata-mangled-name-accessors \
        -disable-generic-metadata-prespecialization -disable-preallocated-instantiation-caches \
        -disable-cond-fail-message-annotation -mergeable-traps; do
        if grep -Eq -- "(^|[[:space:]])${flag}([[:space:]]|$)" <<< "$frontend_help"; then size_flags+=(-Xfrontend "$flag"); fi
    done
    swiftc "${size_flags[@]}" -whole-module-optimization -parse-as-library -module-name CCViewer \
        -emit-module -emit-module-path "$work/CCViewer.swiftmodule" -emit-object -o "$work/CCViewer.o" \
        "${common[@]}" viewer-macos/App.swift
    CC_VIEWER_DIR="$work" CC_WEBRTC_SDK="$sdk" CC_TAILRTC_VIEWER="$native" bash macos/build.sh --release
    app=macos/.build/LanRemote.app
    if [[ $native == 1 ]]; then
        [[ ! -d "$app/Contents/Frameworks/WebRTC.framework" ]]
        linked=$(otool -L "$app/Contents/MacOS/LanRemote")
        [[ "$linked" != *WebRTC.framework* ]]
    fi
    TAILREMOTE_SETTINGS_PATH="$work/check.json" "$app/Contents/MacOS/LanRemote" --check
    exit 0
fi
if [[ $mode == --test ]]; then
    swiftc -DCC_UNIFIED macos/Sources/TailRemote/Bonjour.swift tests/macos/BonjourTests.swift -o "$work/bonjour"
    "$work/bonjour"
    # 里面有模拟，不优化太慢；-assert-config 让失败时仍写出原因。
    swiftc -O -assert-config Debug -target arm64-apple-macosx13.0 macos/Sources/TailRemote/Media/Mic{Audio,Player}.swift macos/Sources/TailRemote/Platform/MicDriver.swift \
        viewer-macos/Microphone.swift viewer-macos/Tests/MicrophoneTests.swift -o "$work/microphone"
    "$work/microphone"
    swiftc -D LOOPBACK_TEST -target arm64-apple-macosx13.0 macos/Sources/TailRemote/Platform/{ClipboardImage,PlatformTransfer,MacKeyCodes}.swift \
        viewer-macos/{Clipboard,Input}.swift viewer-macos/Tests/ClipboardTests.swift -o "$work/clipboard"
    "$work/clipboard"
    if [[ $native == 0 ]]; then
        swiftc "${common[@]}" -Xlinker -rpath -Xlinker "$sdk" viewer-macos/Tests/HTTPSignaling.swift -o "$work/signaling"
        "$work/signaling"
        swiftc "${common[@]}" -Xlinker -rpath -Xlinker "$sdk" viewer-macos/Tests/Gestures.swift -o "$work/gestures"
        "$work/gestures"
        swiftc -D NATIVE_FACTORY_TEST -F "$sdk" -Xlinker -rpath -Xlinker "$sdk" \
            macos/Sources/TailRemote/Media/NativeVideoDecoder.swift macos/Tests/MediaTransportTests/ReceiverDecoder.swift \
            viewer-macos/Tests/NativeVideo.swift -o "$work/factory"
        "$work/factory"
    fi
    # 用 SwiftPM 的调试模块直接测试真实主机编解码器，无需 XCTest。
    if [[ -f macos/Package.resolved ]]; then cp macos/Package.resolved "$work/Package.resolved"; fi
    restore_lock() {
        if [[ ! -e macos/Package.resolved && -f "$work/Package.resolved" ]]; then cp "$work/Package.resolved" macos/; fi
    }
    trap 'restore_lock; rm -rf "$work"' EXIT
    # shortcut: Swift 6.4 默认 swiftbuild 后端不生成下面链接用的 Modules 和 Objects.LinkFileList，SwiftPM 移除 native 后端前需改为链接 swiftbuild 产物。
    host_build=(--build-system native --package-path macos --product TailRemote)
    if [[ $native == 1 ]]; then host_build+=(-Xswiftc -DCC_TAILRTC_VIEWER); fi
    TAILREMOTE_SKIP_WEBRTC=1 swift build "${host_build[@]}"
    b=$(TAILREMOTE_SKIP_WEBRTC=1 swift build --build-system native --package-path macos --show-bin-path)
    restore_lock
    # 更新时把配对密钥交给新版：独立 HOME 加临时钥匙串，走真实更新流程。
    if [[ $native == 1 ]]; then handoff_tls="$prefix/lib/libmbedtls.a"; else prefix=tailrtc/.deps/mbedtls-min; handoff_tls="$prefix/lib/libmbedtls_srv.a"; fi
    swiftc -target arm64-apple-macosx13.0 -I "$b" -I "$b/CTailRTC.build" -I "$b/VirtualDisplay.build" -I "$b/Modules" \
        tests/macos/KeychainHandoff.swift @"$b/TailRemote.product/Objects.LinkFileList" \
        "$handoff_tls" "$prefix"/lib/lib{mbedx509,mbedcrypto}.a -o "$work/handoff"
    bash tests/macos/keychain-handoff.sh "$work/handoff"
    # 测延迟时按发布模式优化控制端，避免调试版逐字节扫描开销影响 WebRTC 的渲染时序。
    if [[ ${CC_BENCHMARK:-0} == 1 ]]; then common+=(-Osize); fi
    if [[ $native == 1 ]]; then
        client_objects=("$work/tailrtc_client.o" "$work/tailrtc_client_os.o" "$work/video_depacketizer.o" "$work/AudioPlayer.o")
        tls=("$prefix"/lib/lib{mbedtls,mbedx509,mbedcrypto}.a)
        modules=(-I "$b" -I "$b/CTailRTC.build" -I "$b/VirtualDisplay.build" -I "$b/Modules")
        for test in HTTPSignaling Gestures; do
            swiftc "${common[@]}" "${modules[@]}" "viewer-macos/Tests/$test.swift" \
                "${client_objects[@]}" @"$b/TailRemote.product/Objects.LinkFileList" "${tls[@]}" -o "$work/$test"
            "$work/$test"
        done
        swiftc "${common[@]}" "${modules[@]}" -O -assert-config Debug -D NATIVE_RECEIVER_TEST viewer-macos/Tests/{NativeReceiver,NativeImpairment}.swift \
            macos/Tests/MediaTransportTests/{SyntheticMediaGenerator,UDPImpairmentProxy}.swift \
            "${client_objects[@]}" @"$b/TailRemote.product/Objects.LinkFileList" "${tls[@]}" -o "$work/receiver"
        "$work/receiver"
        swiftc "${common[@]}" "${modules[@]}" -D LOOPBACK_TEST viewer-macos/App.swift viewer-macos/Tests/Loopback.swift \
            macos/Tests/MediaTransportTests/SyntheticMediaGenerator.swift "${client_objects[@]}" \
            @"$b/TailRemote.product/Objects.LinkFileList" "${tls[@]}" -o "$work/loopback"
        linked=$(otool -L "$work/loopback")
        [[ "$linked" != *WebRTC.framework* ]]
        CC_NATIVE_H264=0 "$work/loopback"
        exit 0
    fi
    swiftc "${common[@]}" -D LOOPBACK_TEST -D DECODER_PROBE -Xlinker -rpath -Xlinker "$sdk" -I "$b" -I "$b/CTailRTC.build" \
        -I "$b/VirtualDisplay.build" -I "$b/Modules" viewer-macos/App.swift viewer-macos/Tests/Loopback.swift \
        macos/Tests/MediaTransportTests/SyntheticMediaGenerator.swift @"$b/TailRemote.product/Objects.LinkFileList" \
        tailrtc/.deps/mbedtls-min/lib/lib{mbedtls_srv,mbedx509,mbedcrypto}.a -o "$work/loopback"
    CC_NATIVE_H264=0 "$work/loopback"
    CC_NATIVE_H264=1 "$work/loopback"
    exit 0
fi
