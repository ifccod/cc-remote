# CC 远程 3.1 性能基线

基线提交为 `fcc5849`，分支为 `perf/3.1`。以下数据在未修改 3.1 代码前采集，构建使用 Apple Silicon、Swift 6.4、WebRTC M158、Node 22.22.0。

## 可复现基线

| 项目 | 结果 | 命令或来源 |
| --- | --- | --- |
| Viewer 发布包 | 6,355,710 bytes，6.061 MiB | `SIGN_IDENTITY=- WEBRTC_ZIP=... bash viewer-macos/build.sh` 后运行 `python3 scripts/cc-package-size.py viewer-macos/.build/LanRemote-Viewer-3.0.0-arm64.zip` |
| Viewer 中 WebRTC | 压缩 5.685 MiB，解压 12.199 MiB，96 个文件，占包 93.8% | `cc-package-size.py` |
| Viewer 主程序 | 压缩 0.321 MiB，解压 0.921 MiB | `cc-package-size.py` |
| Viewer 回环 | H.265 30 帧、H.264 30 帧，均为本机回环，RTT 0 ms | `bash viewer-macos/build.sh --test` |
| 自研 H.264 路径 | 默认 WebRTC 路径解码 0 帧，`CC_NATIVE_H264=1` 解码 30 帧 | `bash viewer-macos/build.sh --test` |
| native 视频单元 | H.264/H.265 RTP 回环通过 | `bash viewer-macos/build.sh --test-native` |
| TailRTC C 基线 | 10/10 通过，总耗时 8.90 s | Release CMake：`test_sdp`、`test_stun`、`test_rtp_packetizer`、`test_video_depacketizer`、`test_dtls_srtp`、`test_bwe`、`test_bwe_chaos`、`test_sctp`、`test_session`、`test_session_dualstack` |
| 现有黑盒参考 | 4K60 HEVC 60.0 fps、稳态 p50/p95/p99 18.0/21.2/22.1 ms；1440p120 HEVC 120.3 fps、8.8/10.8/11.7 ms | `tailrtc/README.md` 中已发布的 M158 对比数据，尚未在本次基线重新采集 |

## 包体优化提交 `待提交`

Viewer 构建产物在签名之前移除 WebRTC.framework 的 Headers/Modules，并对 WebRTC 二进制和 Viewer 主程序执行 `strip -x`。`--test`、`--unified`/`--check` 均通过。

| 阶段 | ZIP | WebRTC 压缩 | 主程序压缩 | 文件数 |
| --- | ---: | ---: | ---: | ---: |
| 基线 | 6,355,710 bytes（6.059 MiB） | 5.685 MiB | 0.321 MiB | 103 |
| 移除开发文件 + strip | 6,205,070 bytes（5.918 MiB） | 5.619 MiB | 0.271 MiB | 14 |
| 变化 | -150,640 bytes（-0.144 MiB，-2.4%） | -0.066 MiB | -0.050 MiB | -89 |

## 当前缺口

`viewer-macos/build.sh --test` 是本机回环验收，输出帧数和 RTT，没有逐帧 p50/p99、编码耗时、解码耗时和码率。`MediaTransportTests` 需要 WebRTC binary target，`TAILREMOTE_SKIP_WEBRTC=1` 时不会加入测试目标。本轮先保留现有基线，要求后续测量补齐同一环境下的帧间隔、编码/解码耗时、码率和 RTT。

每个性能提交在此表追加前后数据，并记录是否改变了编码器、采集节奏、渲染节奏或包体组成。
