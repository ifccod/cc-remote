# 原生接收端开发与验收

原生构建把 macOS 一体版中的接收端换成 TailRTC C 客户端、VideoToolbox 和 AudioToolbox。主机、浏览器和旧控制端继续使用同一套 WebRTC 兼容的 SDP、ICE、DTLS-SRTP、RTP/RTCP 和 SCTP。这个阶段移除了对 Google WebRTC.framework 的运行时依赖。独立线协议还需要版本协商、两端实现、兼容策略和另外的互通验收。

## 本地构建

在仓库根目录运行。先构建同时带客户端和服务端的 Mbed TLS，然后串行运行各模式。测试使用合成画面、离线音频引擎、回环网络和私有剪贴板。

~~~bash
bash tailrtc/scripts/build_mbedtls_min.sh
bash viewer-macos/build.sh --test-native
bash viewer-macos/build.sh --test-tailrtc
bash viewer-macos/build.sh --unified-tailrtc
~~~

| 模式 | 接收端 | 产物或检查 |
| --- | --- | --- |
| --test-native | 原生视频解码器 | H.264、H.265、分辨率切换、RTP 重排、UDP 代理顺序 |
| --test-tailrtc | 完整原生接收端 | 直连认证、输入法、音频、三路并发视频、丢包重传、带宽切换、输入与关闭 |
| --unified-tailrtc | 完整原生接收端 | macos/.build/NativePreview/LanRemote.app，仅临时签名，检查依赖和离屏布局 |
| --test | 现有 WebRTC 接收端 | 对照回环和解码器工厂 |
| --unified | 现有 WebRTC 接收端 | 沿用现有的一体版构建和签名配置 |

原生预览使用独立输出目录。复测对照版时指定 SIGN_IDENTITY=- 可使用临时签名。两种路径在构建时选择，连接中不会重新发起协商或切换后端。正式渠道的构建命令和版本号不变。

在原生预览的 macOS 主机端，超过 3840×2160 总像素数的低延迟 H.264 会话会检查 VideoToolbox 待编码帧数。已有两帧排队时可跳过新采集的普通帧，保留已编码的参考帧。关键帧、停止运动后的补帧、分辨率或色域变化时的首帧以及间隔至少 100 ms 的帧照常提交。如果系统没有返回队列深度，继续提交。常规 H.264、H.265 和原有构建不启用此策略。

可用以下命令复测指定档位。启动统计包括第一帧的组装和解码时间、前 30 帧最长回调间隔、队列峰值与参考帧丢弃。测试进程不捕获实际桌面。

~~~bash
CC_BENCHMARK=1 CC_BENCHMARK_PRESET=1080p60 CC_BENCHMARK_FRAMES=180 \
  CC_BENCHMARK_NATURAL_KEYFRAMES=1 bash viewer-macos/build.sh --test-tailrtc
~~~

## 共享 C 接口

在目标测试机上对 tailrtc 子目录单独配置，主机工程继续默认使用服务端精简构建。Linux 可传入 -DTAILRTC_CRYPTO_BACKEND=openssl，Windows 使用包含客户端的 Mbed TLS。服务端精简选项和客户端选项不能同时开启。

~~~bash
cmake -S tailrtc -B .build/rtc -DTAILRTC_BUILD_CLIENT=ON -DTAILRTC_BUILD_TESTS=ON
cmake --build .build/rtc --target tailrtc_client test_client test_client_os interop_peer
ctest --test-dir .build/rtc -R '^test_client(_os|_interop)?$' --output-on-failure
~~~

Python 3 可用时，test_client_interop 将主机和客户端放在独立进程中，通过匿名管道交换临时协商信息。也可以在同一台测试机上交叉验证两个不同构建，脚本会交换主客角色再测一次。Windows 程序可以通过 --runner wine64 启动。兼容层验证和 Windows 原生验收分开记录。

~~~bash
python3 -I tailrtc/tests/run_interop.py .build/rtc-ssl/interop_peer .build/rtc-mbed/interop_peer
python3 -I tailrtc/tests/run_interop.py .build/rtc-ssl/interop_peer .build/rtc-win/interop_peer.exe --runner wine64
~~~

- 入口见 [tailrtc_client.h](../tailrtc/include/tailrtc_client.h)。客户端为 IPv4 offerer，主机应答后才启动 I/O。配对校验和签名检查仍由原有信令层负责。已选路径连续 15 秒收不到有效数据时，关闭输入并通知主控。用户可以重新建立会话。
- C 回调在持锁的 I/O 线程运行，回调指针只在函数返回前有效。复制完成后异步投递，丢失参考帧后限频请求关键帧。关闭时停止接收，无锁等待 I/O 退出，清空解码与音频队列，最后释放上下文。
- Swift 稳态限制每路视频在途数量为 4，每个访问单元最多 8 MiB。解码器首次启动可额外接收一小批帧，持续最多 100 ms，队列降到 4 帧以下即结束。若队列已空且组帧中断至少 40 ms，新到的第一帧触发 40 ms 的接收窗口，覆盖重传释放的连续参考帧和紧接着到达的实时帧。两种情况下都最多接收 12 帧，超过 4 帧时总载荷最多 8 MiB。已有积压不延长窗口，也不会为了等待更多帧而延后解码。
- 两个数据通道都使用可靠有序传输。输入通道打开且首帧交付后才能进入可控状态。鼠标部分可靠传输仍需单独验证。
- C 接收端默认在建立连接时发 PLI。原生 Mac 控制端会在输入通道打开时发送 `request-keyframe`，所以在协商出数据通道时开启 `defer_initial_pli`。已有画面时省去重复的首次 PLI，避免主机在没有丢包时将正常链路按弱网调度。DTLS 完成后 500 ms 仍未等到关键帧时补发 PLI。缺失参考帧或解码器报错仍走常规恢复逻辑。
- 接收端以 48 kHz、每包 960 帧的双声道 Opus 为输入。播放长度取实际 PCM 返回值。缓冲上限 8 包。当播放器还有已排队的声音，且仅有紧邻的下一包提前到达时，等到再来一个包或当前声音播完再判断是否缺包。真实缺口最多连续补 4 包静音。音视频 RTP 起点独立，发送报告提供发送时间锚点，不能直接当作采集时间。
- 视频码率使用去除协议头和填充后的主视频载荷。重传只计首次修复，不将音频计入丢包率。链路归类只保留选中候选的地址类别。传输层抖动和播放队列延迟分开统计。

## Linux 空白双屏测试

在专用 Ubuntu 测试机上用普通用户运行，需安装 Sway、swaymsg、Bash 以及 Linux 主机构建依赖。测试自行建立临时运行目录和两块空白输出，使用软件渲染，不继承当前桌面的 Wayland 连接。该目标需显式构建，常规单元测试不会启动桌面。

~~~bash
cmake -S linux -B .build/linux -DCMAKE_BUILD_TYPE=Debug
cmake --build .build/linux --target test_wayland_capture
bash linux/tests/test_wayland_capture.sh .build/linux/test_wayland_capture
~~~

测试并行采集两种分辨率的画面，停用第二块输出，确认第一路仍能出帧，再尝试已失效的目标名称，确保不会采集其他屏幕。通用枚举要求合成器支持带名字的 wl_output v4、wl_shm 和 wlr-screencopy。Hyprland 仍使用原有接口创建与移除虚拟显示器。此测试不涉及真实桌面权限、GPU 导入或键鼠注入。

## 无 GPU 的 Linux 主机

构建时显式开启 TAILREMOTE_ENABLE_X264 才会链接系统的 x264 库。主机依次尝试 NVENC、VA-API、x264。最后一条路径只接受共享内存中的 32 位 RGB 图像，只编码 H.264。若首帧是 DMA-BUF，主机沿用已有的共享内存回退逻辑。硬件编码保持默认，使用软件编码前应单独测量目标机器的 CPU 占用。

在专用 Ubuntu 的隔离容器中安装 libx264-dev。端到端测试还需 libavcodec-dev 与 libavutil-dev。把 TAILREMOTE_TEST_MEDIA 打开后，测试会额外构建接收端，生产构建保持该开关关闭。

~~~bash
cmake -S linux -B .build/media -DCMAKE_BUILD_TYPE=Debug \
  -DTAILREMOTE_ENABLE_X264=ON -DTAILREMOTE_TEST_MEDIA=ON
cmake --build .build/media --target tailremote test_software_stream test_wayland_capture
ctest --test-dir .build/media -R '^test_software_stream$' --output-on-failure
bash linux/tests/test_wayland_capture.sh .build/media/test_wayland_capture
~~~

test_software_stream 把带行尾填充的合成 RGB 与 BGR 图像编码后，经本机回环送到 C 接收端，再用测试专用解码器核对颜色、帧序、时间戳、缩放、强制关键帧和中途调整码率。带此开关的双屏测试还会逐帧检查两条软件编码流。测试用解码库不会链接进主机。

## Windows 主机组件

Windows 主机和共享 C 库使用独立的构建目录。在专用 Ubuntu 测试机上准备 CMake、Ninja、GNU MinGW-w64 x64 POSIX 线程工具链、windres、bzip2 和已下载的 Mbed TLS 归档。下面的离线脚本使用仓库锁定的版本和 SHA-256，不访问网络，先生成带 CNG 适配的完整和服务端精简库，再构建桌面程序、CLI、安装引导程序以及单元测试和 HTTP 合同测试程序。输出目录应独立于正式构建。生成的安装引导程序不含发布载荷。

~~~bash
bash tests/windows/build-mingw.sh /cache/mbedtls-3.6.4.tar.bz2 .build/mingw
~~~

Windows 主机单测需要 TAILREMOTE_BUILD_TESTS。使用 GNU MinGW 工具链时，可单独生成以下测试，避免不相关的 WinRT 桌面采集依赖。MSVC 继续链接应用原有的 media 和 host 库。

~~~bash
cmake --build .build/mingw/win-unit --target test_wake_on_lan test_transfer_download test_input
cmake --build .build/mingw/win-unit --target test_encoder_async test_software_pipeline test_direct_network
cmake --build .build/mingw/win-unit --target test_session_bitrate test_privileged_boundaries
~~~

当工具链导入库提供了枚举接口、头文件却没有声明时，构建会按 [Microsoft 的 MFTEnum2 定义](https://learn.microsoft.com/en-us/windows/win32/api/mfapi/nf-mfapi-mftenum2)和 [mfapi.h 中的适配器标识](https://github.com/microsoft/win32metadata/blob/main/generation/WinSDK/RecompiledIdlHeaders/um/mfapi.h#L1844-L1856)补足声明。异步测试用模拟编码器验证阻塞与关闭。软件流水线需要实际可用的 Media Foundation H.264 编码器，两种测试单独记录。

MinGW 缺少 [Direct3D 11 与 WinRT 互操作头文件](https://github.com/microsoft/win32metadata/blob/main/generation/WinSDK/RecompiledIdlHeaders/um/windows.graphics.directx.direct3d11.interop.h#L13-L30)时，只为采集代码声明所需的设备创建入口和 DXGI 访问接口。编译图形采集库不代表在物理显示器上完成了采集验收。涉及文件权限和延迟清理的测试应使用可丢弃的测试环境。

图标缩放在旧版头文件中使用 [WIC 定义的高质量三次插值枚举值](https://learn.microsoft.com/en-us/windows/win32/api/wincodec/ne-wincodec-wicbitmapinterpolationmode)。[Windows HTTP 合同测试](../tests/windows/README.md)需要 Windows 版 Python，使用临时目录、进程和回环端口。

在隔离桌面运行 test_input.exe，默认用记录回调验证键鼠事件，再通过系统键盘布局核对西班牙语和美式字符。可分别指定 --events、--layout-es、--layout-us 来定位失败。三组都通过才算完整通过。Wine 使用的桌面布局和 Windows 原生布局可能不同，需单独记录环境和失败项。测试时不使用会实际发送键鼠输入的 --live 参数。

## 验收范围

Mac 的独立回环在随机本机端口运行实际直连认证逻辑，使用合成的显示器信息。测试分享链接、二维码、旧格式、把链接贴进口令框、错误口令和临时会话隔离。测试用输入接收器只计数，确认中英切换命令经可靠通道到达一次。系统输入源选择使用合成列表，测试不切换正在使用的键盘。三路视频并行时共用一组互不重复的光学编号，两条路径直接回环，一条有 80 ms 往返延迟和单包丢失。逐次关闭窗口后，每个保留窗口都必须继续收到本阶段新发送的至少 30 幅不同画面及对应光标。

C 测试覆盖多路径选择、重复应答、连接超时、序号回绕、受控丢包和关闭。原生接收端用合成标记识别不同画面，检查 80 ms 往返时延下 60 fps 单包重传、3% 随机丢包和关键帧突发丢包后的恢复，并测量 20 → 2 → 10 Mbps 的带宽变化。断网测试覆盖短时双向全丢、静默超时、资源释放和独立会话重建。容器内 C 回环只证明该运行环境中的协议链路。

正式切换前还要验证两台真实设备的系统音频、物理屏幕呈现、输入释放、断线重连、长时间帧节奏和局域网与隧道路径。Linux 真实桌面采集、Windows 原生图形栈和其他平台的控制端界面需要各自的运行验证。所有预览均应与日用安装隔离。
