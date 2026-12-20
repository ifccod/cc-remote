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
| 设备与连接 | 同一台在线设备只出现一次。局域网首次连接可用直连卡片口令，默认进入主屏、原始画质。反向控制被中文提示拦截 | 已建立 Pro → Air 会话。单独输入访问口令时误作地址，其他项目待测 |
| 检查更新 | 关闭自动检查后重启仍关闭，手动检查可用，恢复原设置 | 待测 |
| 触控板与键鼠 | 慢滚、惯性、回弹、连续捏合正常。预览中旋转不误缩放，释放后无卡键。光标形状和浮条桌面操作正常 | 窗口模式下三指或四指上滑两端同时响应，四指横滑仅 Pro 响应。其他项目待测 |
| 剪贴板 | 普通测试文本双向同步，带隐藏标记的模拟内容不外传 | 待测 |
| 配对 | 局域网和 Tailscale 均验证拒绝、允许、重启免密、撤销即断与口令回退 | 待测 |
| 显示与声音 | 2× 虚拟屏连续唤醒三次及休眠期重启后恢复，手动改为 1× 或删除后不回滚。切屏仅影响当前窗口，静音不重连 | 待测 |
| Bonjour | 关闭直连、改端口、唤醒和恢复本地网络权限后，设备列表正确刷新 | 待测 |
| 兼容性 | 与 3.0.0 双向连接时输入和手势可回退，连接 2.4.x 主机时缺失统计显示未知，浏览器可操控候选主机 | 待测 |

具体操作见[双机验收清单 A 部分](cc-remote-3.0-acceptance.md)。只用空白测试桌面和模拟内容，记录中不含设备地址、口令或身份信息。

### 3.1.0 发布后复测

控制端为 Pro，运行 3.1.0。上表记录了用户观察到的现象，未核实 Air 的版本和连接路径。3.1.0 接管的系统事件仅含键盘和修饰键。终端只读手势监听未能启用，未取得实体触控板事件样本。

后续版本只构建一体版。三指和四指手势保留给本机，远程桌面操作改用浮条菜单。换用修复版后，需在窗口和全屏两种模式下复测以下项目。

- 在地址栏单独填入测试口令，确认预览不显示口令，提交后口令转到右侧，左侧等待地址。补齐地址后再连接。
- Air 准备两个桌面。在 Pro 上接管远程画面后尝试三指和四指轻扫，确认 Air 不随 Pro 切换桌面。再试双指捏合、旋转和滚动。
- 在浮条「桌面操作」菜单中逐一选择上一个桌面、下一个桌面、调度中心、应用窗口和显示桌面。确认每次只有 Air 响应，操作后无卡键。

## 一体版性能回归方法

在同一台 Mac 上串行运行 `CC_BENCHMARK=1 bash viewer-macos/build.sh --test`。对照基线 `c80a344` 和工作区时，应使用相同的测试工具、动态画面、控制端优化级别和帧率。保留普通 `--test` 作为快速功能检查。

- 环境：Apple Silicon、macOS 14.8.9、Swift 5.10、WebRTC M158。测量模式将控制端按 `-Osize` 编译，主机复用 SwiftPM 调试模块。输入为 1280×720、目标 60 Hz 的确定性动态纹理，目标为每条路径 180 个显示回调。
- 首帧从创建本机会话开始，到首次显示回调为止。不含设备发现、远程认证、真实屏幕采集和显示器扫描输出。回环只发送合成画面，不测真实网络。
- 每帧读取画面中的光学编号，对应到提交给编码器前的单调时钟时间。记录到显示回调的时延 p50/p95/p99 和回调间隔 p95，窗口排队和丢帧单独核对。回调间隔不能当作往返时延。
- 画质使用同编号的源帧和解码帧，每隔 17 个像素抽样亮度，排除帧号区域，统一到视频亮度范围，以峰值 255 计算 Y-PSNR。数值越高，采样亮度误差越小。该指标不评价文字可读性、颜色保真度或音画同步。

### 2026-12-20 Pro 本机对照结果

每项为三轮运行各自统计值的中位数，每轮 180–181 个匹配帧。左侧为 `c80a344` 加相同测量工具，右侧为 `fix/3.1.1-input` 工作区。单位为 ms，亮度列为 dB。

| 路径 | 生成 offer | 首帧 | 送帧至回调 p50 | p95 | p99 | 帧间隔 p95 | 抽样 Y-PSNR |
| --- | --- | --- | --- | --- | --- | --- | --- |
| HEVC | 199.1 → 107.7 | 389.6 → 321.1 | 9.8 → 9.5 | 23.3 → 23.7 | 34.3 → 34.7 | 27.5 → 31.2 | 62.32 → 64.59 |
| 默认 H.264 | 126.8 → 47.8 | 410.6 → 324.6 | 16.2 → 15.9 | 32.0 → 32.1 | 40.7 → 38.7 | 42.0 → 45.4 | 57.35 → 57.37 |
| 实验 H.264 | 186.6 → 112.3 | 539.3 → 447.1 | 15.0 → 14.3 | 33.1 → 33.3 | 41.3 → 46.2 | 42.9 → 47.0 | 57.36 → 57.35 |

首帧提前约 17%–21%，默认两路送帧时延 p95 变化小于 0.5 ms。三路帧间隔 p95 增加 3.4–4.1 ms，实验 H.264 的 p99 也增加了 4.9 ms，不能据此认定稳态流畅度改善。HEVC 三轮中位数为送入 182 → 185 帧、解码 180 → 183 帧、显示回调均为 180 帧。后台入队后主线程回调允许合并，不能把回调数当成物理屏幕显示帧数。保留 WebRTC 默认 H.264。下一步在真实双机负载下分别核对采集间隔、解码回调和实际屏幕呈现，尤其是切屏、弱网和 4K60。

诊断记录：未优化的调试构建会放大逐字节解析的耗时，切换 NAL 扫描实现时曾观察到明显的帧间隔差异。此处使用相同的控制端优化级别和输入节奏重新测量，不将调试版的速度差当成发布收益。

### 一体版签名及升级演练

仅在隔离副本将两处版本号临时设为 3.1.1。对照已发布的 3.1.0 ZIP（7,040,137 字节），新签名 ZIP 为 6,805,808 字节（6.491 MiB，减少 3.33%），同一应用的 TAR.XZ 为 4,570,532 字节（4.359 MiB，减少 35.08%）。主可执行文件从 2,201,856 降到 2,168,448 字节。压缩包减小不等于安装后节省等量空间。

- 正式证书本地签名、单架构 arm64、两种格式解包内容一致、离线发布演练及发布契约 5/5 通过。未生成独立 Viewer。
- 2.4.0、2.4.4、3.0.0、3.1.0 各使用本地副本进行 ZIP、XZ 摘要及替换验证，共 8/8 通过。另用 2.4.0、3.0.0、3.1.0 原始清单解析代码确认旧版仍选择 ZIP。XZ 是新更新器的后续更新路径。
- TailRTC Release 10/10、Debug ASan/UBSan 10/10、本地 HTTP 10/10、H.264/H.265 丢帧免重建恢复、三路回环和浮条布局自检通过。未在本机重跑依赖 XCTest 的主机和媒体全套测试，未进行新版双机或 macOS 26 玻璃效果实测。

## 3.1.5 候选：采集统计不等待编码（2026-12-20）

在调试版中让独立测试会话的采集队列等待信号，40 ms 后超时。确认队列进入等待后，在主线程调用一次 `MediaCapture.metrics()`，读取结束即发信号。重复 12 次，旧版中位数 44.21 ms、最大值 52.55 ms；改用独立的计数和时间戳快照后，中位数小于 0.001 ms、最大值 0.042 ms。测试不采集桌面，只度量统计读取阻塞，不代表视频端到端延迟下降了 44 ms。

采集与编码帧率统一按 `(帧数 − 1) / 首尾时间差` 计算。回环用 3 帧、100 ms 时间差验证结果为 20 fps，平均编码耗时仍用总编码时长除以 3。未改变采集队列、编码器或网络参数。

## 3.1.4 发布后隔离实验：4K 编码与排队（2026-12-20）

基于 `282c1e5`，未改变正式版编码或排队策略。两组实验的主机构建模式、输入方式和样本数不同，不能跨组直接比较延迟。延迟终点为离屏主线程回调，不是屏幕上显示的时间。

**HEVC 硬件属性。** 主机 Release，控制端 `-Osize`，每轮 210 帧，四种配置轮换各 4 次。维持速度优先时，入队中位数 59.45 fps，稳态回调 p95 中位数 55.40 ms，抽样 Y-PSNR 35.55 dB。关闭速度优先后分别为 50.40 fps、155.45 ms、36.59 dB，保留现状。`PrioritizeEncodingSpeedOverQuality` 可设置及回读；`MaxFrameDelayCount` 请求 1 和 0 都返回 -12900，后两组不代表不同的硬件排队深度。

**亮度采样。** 720p 与 4K 各三条路径的回调中，默认 H.264 输出 420f，实验 H.264 和 HEVC 输出 420v。单独用 VideoToolbox 把 16–235 的 220 个灰阶从 420v 转成 420f，再按回环采样公式还原，误差均为 0。这不代表真实有损编码或色彩转换没有误差。

**合成队列。** 独立 60 Hz 合成生产者、SwiftPM Debug 主机、`-Osize` 控制端，目标每路至少 150 个回调，前 30 帧不计入稳态时延。对照为一个正在提交、最多两个待提交，满时丢新帧；实验组为一个正在提交、只保留最新待提交帧。每 30 个实际提交请求一次关键帧。以下为重跑的 8 轮、每种编码每种策略各 4 次的中位数。

| 编码和策略 | 排队 p95 ms | 入队 fps | 回调 p95 ms | 每轮提交前丢弃数 | 抽样 Y-PSNR dB |
| --- | ---: | ---: | ---: | ---: | ---: |
| H.264 FIFO | 46.26 | 43.85 | 84.95 | 58 | 40.54 |
| H.264 保留最新 | 18.60 | 43.30 | 57.45 | 73 | 41.48 |
| HEVC FIFO | 0.63 | 60.05 | 29.80 | 5.5 | 34.89 |
| HEVC 保留最新 | 0.46 | 60.10 | 31.35 | 6 | 35.13 |

首次第 8 轮 FIFO 回环验收失败，日志不足以定位，原程序单独复跑 3 次均通过。另行重放证实旧验收把滚轮与快捷键视为同一有序通道，13 种合法位置误拒绝 6 种。修复后 13/13 通过，漏滚轮、重复滚轮、快捷键逆序、漏按键均被拒绝。不能据此认定最初失败就是乱序。

这两种排队策略由实验程序注入，未测量 ScreenCaptureKit 的真实丢帧策略。各组丢弃的源帧不同，不能据此断言编码保真度提高。下一步在空白测试桌面测量采集帧时间戳到回调入口、回调入口到提交返回的分段耗时，再决定是否改动采集路径。

## 3.1.4 候选：局域网连接请求（2026-12-20）

在同一台 Apple Silicon Mac 上用 `-Osize` 构建控制端，以 H.264 生成本地 WebRTC offer。先预热 4 次，之后交替使用默认等待策略和指定局域网接口的策略，各音频设置下每组 10 次。新策略在首次等待 10 ms 后多检查一次：仅当本地 UDP host 候选的 IPv4 与指定网卡一致时提前返回。目标为本机、跨网段、没有匹配接口或多张网卡网段重叠时，不指定网卡。

- 不开声音：生成 offer 中位数 46.60 → 17.80 ms，设置本地描述后的等待 43.10 → 14.33 ms。两组均有 12 条 IPv4 UDP host 候选记录。
- 开启声音：生成 offer 中位数 45.64 → 17.26 ms，等待 42.25 → 14.18 ms。两组均有 18 条候选记录。

候选记录可跨媒体段重复，不等于独立网络路径数。这是本机生成请求的耗时，不包括附近设备发现、认证、远端应答、首帧或物理显示。双机端到端效果仍需另测。

## 3.1.3 码率恢复与 4K 编码对照（2026-12-20）

网页端退出省流模式会传 `updateBitrate=true` 和 `maxBitrateMbps=null`。旧版直连从 3 Mbps 恢复自动时，Swift 层只给 25 Mbps，底层还可能把 3 Mbps 留作丢包上限。现在首连与恢复共用直连 40 Mbps、非直连 25 Mbps 的上限。`test_restore_bitrate_limits` 在旧实现上未能达到首次低 RTT 反馈对应的 18 Mbps。修复后，通过同一测试确认恢复上限时目标仍为 3 Mbps，收到反馈后才升速，并保留 1.5 和 5 Mbps 两种真实丢包限速。此用例验证控制逻辑，未测量真实链路恢复时间。

### 本机离屏回环

用 `CC_BENCHMARK=1 CC_BENCHMARK_PRESET=4k60 bash viewer-macos/build.sh --test` 复测。还可选择 `720p60`、`1080p60`、`1440p60`。以下数据采自码率修复前的独立测量分支，主机为 SwiftPM Debug，控制端为 `-Osize`，剔除起始 30 帧。后台入队只记录渲染器收下的帧。物理屏幕显示时间、双机网络往返和真实输入延迟需另测。

| 3840×2160，目标 60 fps | 送帧 fps | 后台入队 fps | 造帧 p95 ms | 提交 p95 ms | 平均编码 ms | 实发 Mbps |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| HEVC | 60.1 | 59.9 | 2.84 | 3.32 | 12.64 | 37.79 |
| H.264 默认接收 | 42.4 | 42.4 | 3.35 | 27.17 | 21.19 | 28.32 |
| H.264 实验接收 | 42.4 | 41.9 | 2.98 | 27.73 | 21.62 | 28.11 |

这三路均未出现 PLI、NACK 或重传。H.264 的同步提交耗时已超过每帧 16.67 ms 的预算。编码均时和同步提交是重叠区间，不能相加。

### 4K H.264 参数实验

隔离副本使用 Release 主机和 `-Osize` 控制端，每组两轮。第一轮关闭低延迟码控后，入队从约 39 提到 52 fps，稳态主线程回调延迟 p95 从约 46 增至 193–198 ms。第二轮保留低延迟码控并回读 VideoToolbox 参数，结果如下。

| 设置 | 入队 fps | 回调 p95 ms | 抽样 Y-PSNR dB |
| --- | ---: | ---: | ---: |
| 现有配置 | 39.5 / 39.8 | 44.6 / 46.9 | 43.75 / 43.85 |
| 不指定帧延迟 | 40.9 / 40.5 | 46.5 / 45.7 | 43.90 / 43.83 |
| 请求两帧延迟 | 41.0 / 40.7 | 47.6 / 47.5 | 43.63 / 44.11 |
| CAVLC | 40.0 / 39.8 | 45.1 / 45.7 | 38.79 / 39.02 |
| 移除 QP 上限 | 44.7 / 40.9 | 45.2 / 45.4 | 43.44 / 43.62 |

本机低延迟 H.264 编码器对 `MaxFrameDelayCount` 和 `PrioritizeEncodingSpeedOverQuality` 返回 `-12900`（`kVTPropertyNotSupportedErr`）。不能把测量波动归因于这些参数。CAVLC 画质明显下降，取消 QP 上限的收益也不稳定，正式配置维持低延迟码控与直连 QP 上限 38。

## 3.1.0 基线测量缺口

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
