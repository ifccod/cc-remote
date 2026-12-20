# CC 远程 3.1 性能基线

基线提交为 `fcc5849`，分支为 `perf/3.1`。以下数据在未修改 3.1 代码前采集，构建使用 Apple Silicon、Swift 6.4、WebRTC M158、Node 22.22.0。

## 可复现基线

| 项目 | 结果 | 命令或来源 |
| --- | --- | --- |
| Viewer 发布包 | 6,355,710 bytes，6.061 MiB | `SIGN_IDENTITY=- WEBRTC_ZIP=... bash viewer-macos/build.sh` 后运行 `python3 scripts/cc-package-size.py viewer-macos/.build/LanRemote-Viewer-3.0.0-arm64.zip` |
| Viewer 中 WebRTC | 压缩 5.685 MiB，解压 12.199 MiB，96 个文件，占包 93.8% | `cc-package-size.py` |
| Viewer 主程序 | 压缩 0.321 MiB，解压 0.921 MiB | `cc-package-size.py` |
| 一体版当前产物 | 6,887,046 bytes（6.568 MiB）；WebRTC 5.619 MiB，主程序 0.823 MiB，网页 0.090 MiB | `SIGN_IDENTITY=- bash viewer-macos/build.sh --unified` 后对 `macos/.build/LanRemote.app` 执行 `ditto` 和 `cc-package-size.py` |
| Viewer 回环 | H.265 30 帧、H.264 30 帧，均为本机回环，RTT 0 ms | `bash viewer-macos/build.sh --test` |
| 自研 H.264 路径 | 默认 WebRTC 路径解码 0 帧，`CC_NATIVE_H264=1` 解码 30 帧 | `bash viewer-macos/build.sh --test` |
| native 视频单元 | H.264/H.265 RTP 回环通过 | `bash viewer-macos/build.sh --test-native` |
| TailRTC C 基线 | 10/10 通过，总耗时 8.90 s | Release CMake：`test_sdp`、`test_stun`、`test_rtp_packetizer`、`test_video_depacketizer`、`test_dtls_srtp`、`test_bwe`、`test_bwe_chaos`、`test_sctp`、`test_session`、`test_session_dualstack` |
| TailRTC + VideoToolbox H.264 | 1280×720，29.9 distinct fps，capture-to-render p50/p95 10.9/24.4 ms，45 个样本，平均编码耗时字段由 stats 测试验证 | `TAILREMOTE_WEBRTC_LOCAL_PATH=... swift test -c release ... --filter test01_H264CleanConnectAndFrameDecode` |
| TailRTC + VideoToolbox HEVC | 1280×720，30.1 distinct fps，capture-to-render p50/p95 8.1/13.1 ms，30 个样本 | 同上，`test02_HEVCConnectAndFrameDecode` |
| 编码统计 | `test09_StatsReportsAvgEncodeMsAndTotalEncodeTime` 通过 | 同一 release MediaTransportTests |
| 带宽阶跃 | available 12.90→1.29→12.09 Mbps；offered 2.40→1.74→2.41 Mbps；接收 2.50→1.71→2.41 Mbps；distinct fps 29.7/30.1/29.9；平均队列 18.1 ms，队列丢弃 55 | `test06_BandwidthStepAdaptation20to2to10Mbps` |
| 现有黑盒参考 | 4K60 HEVC 60.0 fps、稳态 p50/p95/p99 18.0/21.2/22.1 ms；1440p120 HEVC 120.3 fps、8.8/10.8/11.7 ms | `tailrtc/README.md` 中已发布的 M158 对比数据，尚未在本次基线重新采集 |

## 包体优化提交 `08b7b73`

Viewer 构建产物在签名之前移除 WebRTC.framework 的 Headers/Modules，并对 WebRTC 二进制和 Viewer 主程序执行 `strip -x`。`--test`、`--unified`/`--check` 均通过。

| 阶段 | ZIP | WebRTC 压缩 | 主程序压缩 | 文件数 |
| --- | ---: | ---: | ---: | ---: |
| 基线 | 6,355,710 bytes（6.059 MiB） | 5.685 MiB | 0.321 MiB | 103 |
| 移除开发文件 + strip | 6,205,070 bytes（5.918 MiB） | 5.619 MiB | 0.271 MiB | 14 |
| 变化 | -150,640 bytes（-0.144 MiB，-2.4%） | -0.066 MiB | -0.050 MiB | -89 |

## 3.1.0 候选版验收（`5095f00`）

签名机使用 macOS 14.8.9、Swift 5.10、Node 22.23.2 和 esbuild 0.28.2。版本号调整前，网页测试 158/158、发布契约 5/5、网页压缩校验 19 个文件、TailRTC Release 10/10 均通过。原生 H.264 和 H.265 视频测试通过。HEVC、默认 H.264 和实验 H.264 回环各收到 30 帧，输入和释放校验均为真。临时签名的一体版和 Viewer 自检通过，内嵌 WebRTC 均为 arm64，测试包分别为 6.709 MiB 和 6.018 MiB。

本机 Command Line Tools 缺少 XCTest，主机测试未在本机启动。[候选提交的 CI Checks](https://github.com/ifccod/cc-remote/actions/runs/50568436066) 五项均通过，其中 macOS 主机测试 225/225 通过。

双机验收使用同一份签名的 3.1.0 一体版。下表只记录真实双机数据。

| 路径 | 屏幕模式与画质 | 实际媒体路径 | 码率（Mbps） | 丢包率 | RTT（ms） | 采集 / 编码 / 解码（fps） |
| --- | --- | --- | --- | --- | --- | --- |
| 局域网直连 | 待测 | — | — | — | — | — |
| Tailscale | 待测 | — | — | — | — | — |

在相同屏幕模式和「原始」画质下持续滚动同一测试页，每条路径各观察 60 秒。记录「性能与网络」中的数值范围，区分直连与 DERP。重连后确认码率和丢包统计重置。缺失指标记为「未知」。

| 双机项目 | 通过标准 | 结果 |
| --- | --- | --- |
| 设备与连接 | 同一台在线设备只出现一次。局域网首次连接可用直连卡片口令，默认进入主屏、原始画质。反向控制被中文提示拦截 | 待测 |
| 检查更新 | 关闭自动检查后重启仍关闭，手动检查可用，恢复原设置 | 待测 |
| 触控板与键鼠 | 慢滚、惯性、回弹、连续捏合正常。预览中旋转不误缩放，释放后无卡键。光标形状和浮条桌面操作正常 | 待测 |
| 剪贴板 | 普通测试文本双向同步，带隐藏标记的模拟内容不外传 | 待测 |
| 配对 | 局域网和 Tailscale 均验证拒绝、允许、重启免密、撤销即断与口令回退 | 待测 |
| 显示与声音 | 2× 虚拟屏连续唤醒三次及休眠期重启后恢复，手动改为 1× 或删除后不回滚。切屏仅影响当前窗口，静音不重连 | 待测 |
| Bonjour | 关闭直连、改端口、唤醒和恢复本地网络权限后，设备列表正确刷新 | 待测 |
| 兼容性 | 与 3.0.0 双向连接时输入和手势可回退，连接 2.4.x 主机时缺失统计显示未知，浏览器可操控候选主机 | 待测 |

具体操作见[双机验收清单 A 部分](cc-remote-3.0-acceptance.md)。只用空白测试桌面和模拟内容，记录中不含设备地址、口令或身份信息。

## 当前缺口

`viewer-macos/build.sh --test` 是本机回环验收，输出帧数和 RTT。release `MediaTransportTests` 已补到 H.264/HEVC 的 capture-to-render p50/p95 和样本数，当前测试没有输出 p99、逐帧间隔、独立解码耗时或码率。后续测量需补齐这些字段，并保持同一环境与测试负载。

每个性能提交在此表追加前后数据，并记录是否改变了编码器、采集节奏、渲染节奏或包体组成。

## 手势链路提交 `2a4bf50`、`fe8094a`、`a353d36`、`f4ed7e2`

滚轮帧优先使用已有的 `mouse` DataChannel。该通道是 unordered、`maxRetransmits=0`，主机未打开时由 Viewer 自动回退到可靠的 `input` 通道。键盘和按钮仍使用可靠通道。当前本机手势模拟和三路回环通过，双机丢包/队头阻塞前后数据待 agy 测量。

## P1 手势事件字段修复

`PlatformInputSession.postRotate` 现在使用 CoreGraphics gesture subtype 5，`postMagnify` 保持 subtype 8。两条路径都经过可注入的事件发布闭包，`BinaryInputTests/testGestureEventsUseDistinctRotateAndMagnifySubtypes` 验证 subtype 和数值字段，避免旋转被旧主机误当成缩放。

验证命令

```text
TAILREMOTE_SKIP_WEBRTC=1 swift test -c release --package-path macos --disable-automatic-resolution --filter BinaryInputTests/testGestureEventsUseDistinctRotateAndMagnifySubtypes
```

结果：1/1 通过。

## P2 滚轮精度与队头阻塞

控制端滚轮只在阶段变化和动量边界帧使用可靠 `input` 通道，连续变化帧使用无序 `mouse` 通道。`Desktop.scrollWheel` 只更新输入坐标，不再为每个滚轮事件额外发送 `mouseMove`。

主机端为像素滚轮保留亚像素残差，并写入 `kCGScrollWheelEventFixedPtDeltaAxis1/2`。慢滑 30 次 0.35px 输入现在累计产生 10 点滚动，固定点字段保留每次 0.35px 的原始变化。滚轮阶段补齐 `mayBegin=128` 与 `stationary=16`。

验证

- `BinaryInputTests/testBinaryWheelRetainsFractionalScrollAndFixedPointDelta` 通过
- `BinaryInputTests/testBinaryWheelAppliesCoordinates` 与二进制/旧 JSON 回环通过
- `SIGN_IDENTITY=- bash viewer-macos/build.sh --test` 通过

## P6 采集队列深度

ScreenCaptureKit 的 `queueDepth` 从 6 降为 3，限制编码或传输短时落后时的采集积压。此改动不触碰已测得的 VideoToolbox HEVC 低延迟设置。`SIGN_IDENTITY=- bash viewer-macos/build.sh --test` 通过。

## P5 修复播放延迟策略的区间空洞

TailRTC RTP playout-delay 在 RTT 15–20 ms 时不再写入 `0xFFFF` 留用旧值，改为连续的 `<3 ms → 0`、`3–20 ms → 20 ms`、`≥20 ms → 100 ms` 上限。Release CMake/CTest 的 10 项 TailRTC 测试全部通过。

## P4 局域网起始码率与运动期码率

`MediaTransportOfferOptions.direct` 会将默认上限设为 40 Mbps、编码器初始目标设为 12 Mbps。中继路径仍使用 25 Mbps 和 4 Mbps。直连路径运动帧的临时码率折扣从 20% 收窄为 5%，中继安全折扣保持不变。现有 Viewer 回环、编译和 TailRTC CTest 均通过。实际网络 BWE 仍会根据 RTT、排队和丢包动态下调，未绕过拥塞控制。

## P9 直连画质上限

直连编码器将 `MaxAllowedFrameQP` 设为 38，保留中继路径的 51 以应对带宽波动。VideoToolbox 的 `PrioritizeEncodingSpeedOverQuality`、HEVC 低延迟码控和已验证的 `MaxFrameDelayCount` 行为未改动。`--test-native` 通过。

## P3 输入注入队列

主机数据通道回调现在在 C IO 回调中识别输入负载，直接投递到每个会话的 `.userInteractive` 串行队列。键盘、按钮、滚轮和手势保持到达顺序，`releaseHeld`/切换显示器在关闭或变更时同步排空队列。非输入控制消息继续在主线程处理。`PlatformInputSession` 的 `IsSecureEventInputEnabled()` 检查缓存 100ms，减少高频输入的 Carbon 调用。

验证：release `BinaryInputTests/testGestureEventsUseDistinctRotateAndMagnifySubtypes` 通过，之后的 Viewer `--test` 会覆盖输入与释放回环。Swift 5 编译仍有项目既有的 XCTest 并发警告，没有新增编译错误。

## 01:15 验证记录

- Node 22：`~/.nvm/versions/node/v22.22.0/bin/node --test tests/*.test.mjs`，158/158 通过。
- Web 资源：`python3 scripts/minify-web.py --check`，自测通过且 19 个 JS 文件校验通过。
- Viewer：`SIGN_IDENTITY=- bash viewer-macos/build.sh --test`，Bonjour、信令、手势、H.264/H.265 工厂和三路回环均通过。
- TailRTC：Release CTest 10/10 通过。
- 完整 `TAILREMOTE_SKIP_WEBRTC=1 swift test --package-path macos --disable-automatic-resolution` 已完成构建，但当前签名机 Keychain 读取在既有 `DirectSameDeviceTests/testHostControllerStatusAndOfferSameDeviceRules` 处阻塞，未把该挂起过程记为通过。目标 BinaryInputTests 全部 18/18 已单独通过。

## P8 高频捏合与旋转二进制帧

主机状态新增 `gesture-binary` 能力。控制端在协商到该能力时，用 10 字节的 `magnify`/`rotate` 帧携带 phase、归一化坐标和 Float32 增量，连续 change 帧走无序 mouse 通道，边界帧仍走可靠 input。旧主机没有该能力时继续发送原有 JSON，smartZoom 继续回退为 begin/change/end magnify 序列。特权输入守护进程同步转换新帧为旧 JSON。

验证：`BinaryInputTests` 新增二进制手势解析和原生事件测试，Viewer `--test` 的旧 JSON、二进制手势、回环和旧能力回退均通过。

- Viewer unified：`SIGN_IDENTITY=- bash viewer-macos/build.sh --unified`，双栏、快捷操作、多窗口 `--check` 通过。构建只报告项目既有的 Swift 并发/链接器警告。

## P4/P6/P9 后回归测量

在同一 release MediaTransportTests 环境重跑 4 项目标

```text
TAILREMOTE_WEBRTC_LOCAL_PATH=<WebRTC.xcframework> swift test -c release --package-path macos --disable-automatic-resolution --filter 'MediaTransportTests.MediaTransportTests/test01_H264CleanConnectAndFrameDecode|MediaTransportTests.MediaTransportTests/test02_HEVCConnectAndFrameDecode|MediaTransportTests.MediaTransportTests/test06_BandwidthStepAdaptation20to2to10Mbps|MediaTransportTests.MediaTransportTests/test09_StatsReportsAvgEncodeMsAndTotalEncodeTime'
```

四项均通过。当前输出为 H.264 1280×720 decoded=45、29.8 distinct fps、capture-to-render p50/p95 11.6/18.7ms，HEVC decoded=30、30.0 distinct fps、8.4/11.6ms；带宽阶跃 available 12.22→1.02→10.88Mbps、offered 2.33→1.66→2.40Mbps、接收 2.48→1.59→2.39Mbps、distinct fps 30.0/25.4/29.7、平均队列 19.9ms、队列丢弃 52。与基线相比，测试仍未暴露 p99 和独立解码耗时。

完整 `MediaTransportTests` 11/11 也已通过。当前 scorecard 包括 DataChannel 双向 64KiB、晚开音频协商、3% 丢包+80ms 恢复、生命周期并发、静态画面抖动、快速断开和文件描述符回收。代表性结果为 H.264 29.9fps / p50-p95 11.5/16.7ms，HEVC 29.8fps / 8.4/12.1ms，带宽阶跃队列平均 18.3ms、丢弃 37。
