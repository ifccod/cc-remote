# CC 远程 · 换机开发指南

**交接日期为 2026-12-19，代码基线为 `31e08a4`，开发分支为 `feature/stream-scale`。** 先在新的 Apple Silicon Mac 上跑通合成回环，再做[开发计划](cc-remote-3.0-plan.md)中的 P0。只做控制端开发时，无需停止原来提供远程访问的主机。

## 1. 先拿对分支

首次检出，在准备存放项目的目录运行。

```sh
git clone --branch feature/stream-scale https://github.com/ifccod/cc-remote.git
cd cc-remote
git status -sb
git merge-base --is-ancestor 31e08a4 HEAD && printf '包含本次交接代码\n'
```

已有克隆时先运行 `git status -sb` 和 `git remote -v`。先保存本地修改，确认 `origin` 指向 `ifccod/cc-remote`。若仍是改名前的个人 Fork，可执行 `git remote set-url origin https://github.com/ifccod/cc-remote.git`。保留 `LewisOrton/tailremote` 作为可选的 `upstream`。仅在工作区干净后运行下列命令。

```sh
git fetch origin
git switch feature/stream-scale
git merge --ff-only origin/feature/stream-scale
git log -2 --oneline
```

若有多个同名远端分支且本地尚未建分支，改用 `git switch --track origin/feature/stream-scale`。快进失败意味着分支已分叉，先查看 `git log --left-right --oneline HEAD...origin/feature/stream-scale`，不要强推或重置。推荐从交接分支新建 `git switch -c fix/retina-wake` 做第一项修复。已有开发仓库的本地 `main` 可能跟踪上游，推送前用 `git branch -vv` 核实。

| 容易混淆的对象 | 交接时的实际含义 |
| --- | --- |
| `origin/main` 与 `lanremote-v2.4.0` | 公开基线 `b88ef2a`，仅下载正式 Release 拿不到本轮代码 |
| `feature/stream-scale` | 本轮改动和文档，包含 `viewer-macos/Tests/NativeVideo.swift` 与 `tailrtc/src/video_depacketizer.c` |
| 本地 2.4.4 | 独立构建副本生成的签名体验包，未发布。仓库中两份 Info.plist 仍是 2.4.0，直接运行源码构建会显示这个版本 |
| 3.0.0 | 目标正式版，尚未打标签。更新器按数字比较版本，2.4.0 和 2.4.4 都可以直接升级 |
| CC 远程 / LanRemote / TailRemote | 产品名、兼容旧安装的内部可执行名、SwiftPM 模块名。不要通过全局替换统一三者 |

## 2. 用最少依赖证明能开发

目标为 Apple Silicon 原生终端、macOS 13 或以上、Swift 5.10 或以上。先检查工具。`uname -m` 应输出 `arm64`。缺少编译工具时安装 Xcode 或 Command Line Tools，缺少其余工具时可用 Homebrew 安装 `cmake node python`。本轮使用 Node 22 和 Python 3.13。所有命令都在仓库根目录运行。

```sh
uname -m
xcode-select -p
xcrun --show-sdk-version
swift --version
cmake --version
node --version
python3 --version
bash viewer-macos/build.sh --test-native
```

最后一项只需 Apple 编译工具和系统框架。它用合成图像检查 H.264、H.265 的编码、RTP 分包与重组、解码、分辨率变化、序号回绕和丢帧恢复。两种编码均应报告图案检查通过。无需凭据、网络、辅助功能或屏幕录制权限。

## 3. 建立完整开发环境

首次联网会从 GitHub 下载 Mbed TLS 3.6.4 和 WebRTC M158，脚本校验 SHA-256。Web 资源压缩可使用与 CI 相同的 esbuild。工具放进本机缓存目录，无需在仓库维护 npm 工程。

```sh
export ESBUILD_VERSION=0.28.2
export CC_TOOLS="$HOME/Library/Caches/cc-remote-tools"
npm install --prefix "$CC_TOOLS" --no-save --ignore-scripts "esbuild@$ESBUILD_VERSION"
export ESBUILD_PATH="$CC_TOOLS/node_modules/.bin/esbuild"
"$ESBUILD_PATH" --version
bash tailrtc/scripts/build_mbedtls_min.sh
bash viewer-macos/build.sh --test
```

Mbed TLS 产物位于 `tailrtc/.deps/mbedtls-min/lib/`，包含 `libmbedtls_srv.a`。完整回环会链接这个目录里的三份静态库。WebRTC 下载缓存位于 `viewer-macos/.build/webRTC-M158.zip`，已有可信缓存时也可以设置 `WEBRTC_ZIP` 为其绝对路径。换终端后按需重新导出环境变量。

`--test` 依次检查 Bonjour 模拟、HTTP 信令、输入模拟、解码器实例隔离和本机回环。通过标志是 HEVC、默认 H.264、试验 H.264 各收到至少 30 帧，输入及释放校验为 `true`。默认路径的自研 H.264 计数应该为 0，试验路径应至少为 30。测试使用合成画面、临时虚拟屏配置和进程内主机，不会向真实桌面派发按键。需要能运行 AppKit 的登录会话。

### 构建和运行

在没有发布私钥的第二台 Mac 上，先临时签名。以下命令只在仓库生成应用并执行检查，不安装到 Applications。

```sh
SIGN_IDENTITY=- bash viewer-macos/build.sh --unified
codesign --verify --deep --strict macos/.build/LanRemote.app
SIGN_IDENTITY=- bash viewer-macos/build.sh
'viewer-macos/.build/LanRemote Viewer.app/Contents/MacOS/LanRemoteViewer' --check
```

| 目的 | 操作 |
| --- | --- |
| 先测试表单、手势或连接另一台主机 | `open 'viewer-macos/.build/LanRemote Viewer.app'`。独立 Viewer 不启动被控服务 |
| 测试工作台、Bonjour 或被控端 | 确保这台开发机没有正在使用的同类主机后，运行 `open macos/.build/LanRemote.app`。不要中断唯一的远程连接 |
| 比较两条 H.264 路径 | 退出独立 Viewer，运行 `CC_NATIVE_H264=1 'viewer-macos/.build/LanRemote Viewer.app/Contents/MacOS/LanRemoteViewer'`，连接时手选 H.264。再退出并去掉环境变量启动作为对照 |
| 仅构建上游风格的小主机 | `SIGN_IDENTITY=- bash macos/build.sh --release`。它与一体版共用输出路径，之后需重建一体版 |

**临时签名只用于开发。** 一体版与已安装应用共享 `com.ifccod.lanremote`、设置目录和监听端口。不要用临时签名包覆盖已授权应用，尤其不要在远程会话中直接运行 `macos/install.sh`。首次在新 Mac 上测试被控端，按系统提示授予该应用屏幕录制和辅助功能权限。仅测试普通控制端不必授予屏幕录制，系统快捷键接管需单独授权。不要拷贝其他机器的 TCC 数据、配置文件、本地管理密钥或签名私钥。

## 4. 沿一次连接定位代码

下表中的主机相对路径均以 `macos/Sources/TailRemote/` 为起点。控制端和网页给出仓库路径。

| 环节 | 入口和排查重点 |
| --- | --- |
| 工作台 | `App.swift` 持有统一版 Viewer。`UI/MainWindow.swift`、`UI/MainWindowComponents.swift`、`UI/HubWorkbench.swift` 负责双栏、设备卡与快捷操作。`Bonjour.swift` 和 `PeerDiscovery.swift` 分别负责局域网和 Tailnet 发现 |
| 连接窗口 | `viewer-macos/App.swift` 的 `Viewer` 管窗口，`SessionWindow` 管单次会话。只改输入偏好不重连。视频选项变更先清理旧会话，窗口尺寸变化会触发智能适配 |
| 认证与信令 | `viewer-macos/Connection.swift` 的 `Endpoint`、`HostAPI`、`Receiver`，以及 `viewer-macos/Tailnet.swift`。主机对应 `Server.swift`、`TailHTTP.swift`、`HostController.swift`、`TSAccess.swift` |
| 显示器 | `Platform/PlatformDisplays.swift` 管虚拟模式、持久化、位置与恢复。`macos/Sources/VirtualDisplay/TVVirtualMonitor.m` 封装 CoreGraphics 虚拟显示接口，系统版本差异需要实机验证 |
| 媒体 | `Media/MediaEngine.swift` 与 `Media/TailRTCBackend.swift` 负责主机会话。发送端在 `tailrtc/src/`。控制端仍用 WebRTC 处理网络和 DataChannel。`macos/Tests/MediaTransportTests/ReceiverDecoder.swift` **也参与应用构建**，调用 `Media/NativeVideoDecoder.swift` |
| 显示与输入 | `viewer-macos/Desktop.swift` 显示最新画面并判定焦点。`viewer-macos/Input.swift` 编码按键、指针和手势。主机 `Platform/PlatformInput.swift` 应用输入，`Platform/MacKeyCodes.swift` 提供键码表 |
| 独立视频原型 | `tailrtc/src/video_depacketizer.{c,h}`、`viewer-macos/Tests/NativeRTP.h`、`viewer-macos/Tests/NativeVideo.swift`。当前仅验证独立视频路径，主程序依旧内嵌 WebRTC |
| 浏览器 | `web/app.js`、`web/session.js`、`web/codec.js` 处理协商，`web/display-mode.js` 与 `web/zoom.js` 负责智能适配与坐标映射。内置简中位于 `web/zh-Hans.js` |
| 升级 | `Updater.swift`、`UpdaterTypes.swift`、`macos/signing.sh`、`scripts/release-lanremote.sh`。`macos/Packaging/Info.plist` 和 `viewer-macos/Info.plist` 分别控制两款应用的版本 |

连接的典型顺序如下。

1. 局域网直连默认使用 IPv4 HTTP 7444，仅在可信局域网启用。需要口令时通过 `POST /api/auth` 建立临时会话。Tailscale Serve 使用 `https://设备域名.ts.net:7443` 和 Tailnet 访问控制。`127.0.0.1:17581` 为本机服务端口，不对外开放。不要将真实链接、令牌、Cookie 或 SDP 写进 Issue。
2. `GET /api/status` 读取显示器与编码能力。主动选择虚拟屏时才调用 `POST /api/displays`。`POST /api/offer` 携带 SDP、显示器、帧率和音画选项。原生端和网页均过滤 IPv6 媒体候选。macOS 主机编译时定义 `TAILRTC_IPV4_ONLY=1`，其他平台仍需分别检查。
3. 首个视频帧到达且可靠的 `input` 通道已打开后发送 `video-ready`。普通指针移动可走无序的 `mouse` 通道。拖动、点击、按键、滚轮和释放走可靠通道。缩放使用 `magnify` 的 begin、change、end 三阶段。
4. 移出、失焦、点击工具条或按 `⌃⌥Esc` 时释放输入。手动暂停后首次左键点击仅恢复接管。断线和刷新清理输入、接收器与旧定时器，再通过 `DELETE /api/sessions/<id>` 回收会话。排查重连时检查旧回调是否仍引用新窗口。

## 5. 改完怎么验证

**交接基线检查记录（2026-12-19，当前 `feature/stream-scale`）**　`bash viewer-macos/build.sh --test` 通过，包含 Bonjour、IPv4、HTTP 信令、输入模拟、H.264/H.265 工厂和三路本机回环。`TAILREMOTE_SKIP_WEBRTC=1 swift test --package-path macos --disable-automatic-resolution` 全量 220/220 通过。测试中的 HostController、HostHTTPServer、AppDelegate 和 AppUpdater 用例统一继承 `SettingsIsolatedTestCase`，每个用例设置带 UUID 的临时 `TAILREMOTE_SETTINGS_PATH`，结束时恢复环境并删除目录。全量测试前后均执行 `ls ~/Library/Application\ Support/LanRemote`，目录均不存在，确认没有创建或修改用户真实配置。

`~/.nvm/versions/node/v22.22.0/bin/node --test tests/*.test.mjs` 为 158/158，通过。`python3 -IB scripts/minify-web.py --check web` 验证 19 个 JS 文件，通过。`python3 -I tests/macos/test_release_contract.py` 5 项通过。IPv4 sanitizer CMake 构建和 `ctest` 4/4 通过，默认双栈构建和 `ctest` 4/4 通过。`a8273e0` 独立 worktree 复现了 UpdaterMenu 旧断言失败，原因是更新器已经在 release notes 后追加重启/断开提示，当前测试已按实际安全提示更新，完整套件不再失败。

未在第二台 Mac 上验证真实睡眠唤醒、Tailscale 双机链路、系统截获手势和从零下载依赖。测试输出中的 `sandbox_extension_consume`、端口占用日志和 Swift Sendable 警告均未造成测试失败。

```sh
node --test tests/*.test.mjs
python3 -IB scripts/minify-web.py --check web
python3 -I tests/macos/test_release_contract.py
git diff --check
```

网页压缩只对 `web` 使用 `--check`，构建脚本会在应用资源副本中执行实际压缩。改 C 层后，在已构建 Mbed TLS 的前提下执行以下独立检查。

```sh
cmake -S tailrtc -B .build/rtc-ipv4 -DCMAKE_BUILD_TYPE=Debug \
  -DTAILRTC_ENABLE_SANITIZERS=ON -DCMAKE_C_FLAGS=-DTAILRTC_IPV4_ONLY=1
cmake --build .build/rtc-ipv4 --target test_video_depacketizer test_session test_sdp test_stun
UBSAN_OPTIONS=halt_on_error=1 ctest --test-dir .build/rtc-ipv4 --output-on-failure \
  -R '^(test_video_depacketizer|test_session|test_sdp|test_stun)$'
```

如需验证其他平台的默认双栈行为，另用 `.build/rtc-default` 构建并去掉 `-DCMAKE_C_FLAGS=...`，避免继承旧 CMake 缓存。完整 Xcode 环境还可执行 `TAILREMOTE_SKIP_WEBRTC=1 swift test --package-path macos --disable-automatic-resolution --filter HostHTTPServerTests`。只有 Command Line Tools 时可能缺少 XCTest 或 `PlatformPath`，此时保留失败记录并使用上面的独立回环。不要把两者混作同一项测试。

| 现象 | 优先检查 |
| --- | --- |
| `database is locked` | `--test` 和 `--unified` 共用 `macos/.build`，串行执行。并行开发使用独立工作树 |
| 缺 `libmbedtls_srv.a` | 从仓库根目录运行上面的最小 Mbed TLS 构建，确认没有用环境变量改写默认目录 |
| `--check` 通过但主界面缺控制入口 | 核实最后一次构建使用 `--unified`，确认启动的是当前构建路径 |
| `.ts.net` 经代理无法打开 | 核实节点在线、Serve 端口与证书，检查 `Tailnet.swift` 能否解析已知节点的真实 IPv4。保留域名和 TLS 校验，不改系统代理或全局 IPv6 |
| 连接后只有黑屏 | 分开核查屏幕录制、显示器有效性、IPv4 候选、首帧和 `input` 通道。先用 H.264 默认路径做对照 |
| 找不到固定签名身份 | 第二台机器用 `SIGN_IDENTITY=-` 做开发构建。保留原签名机钥匙串，不能靠同名证书或复制指纹恢复私钥 |

## 6. 两台机器协作与发布

推荐让修复分支先回到本仓库的 `feature/stream-scale`。第二台 Mac 的 GitHub 登录和 Git 推送凭据需要单独配置。可用 `gh repo view ifccod/cc-remote --json viewerPermission` 核实当前账号有写权限。若没有，先保留本地提交，确认登录账号或请仓库维护者授予协作权限。仓库沿用的 `.github/workflows/close-prs.yml` 在启用时会自动关闭外部贡献者的 PR。

公开提交前，在 GitHub 的 Emails 设置中复制自己的 noreply 地址，用 `git config --local user.email '替换为自己的 GitHub noreply 地址'` 仅配置当前仓库。以已创建的 `fix/retina-wake` 为例，确认分支正确、已审核并提交需要的文件后执行下列命令。

```sh
git status -sb
git push -u origin fix/retina-wake
git rev-parse HEAD
```

换到另一台机器后运行 `git fetch origin`，再用 `git switch fix/retina-wake` 和 `git merge --ff-only origin/fix/retina-wake` 接续，核对提交号。准备合并时让仓库维护者审核 `ifccod/cc-remote` 内从 `fix/retina-wake` 到 `feature/stream-scale` 的改动。若用 GitHub CLI 创建 PR，显式指定 `-R ifccod/cc-remote --base feature/stream-scale --head fix/retina-wake`，避免默认选中上游仓库。

3.0 验收完成后，由维护者把开发分支上审核过的候选版本合并到本 Fork 的 `main`。CI 的自动推送触发器只匹配 `main` 中指定路径。开发分支可以在 Actions 启用时手动运行 `CI Checks`，逐项记录实际结果和对应 SHA。正式发布前再核对 `origin/main` 的最终提交及其检查结果。

正式签名留在原签名机。新 Mac 可以完成全部代码开发并推送，再由原签名机检出审核后的提交。现有更新器校验证书、Bundle ID、版本和 SHA-256。不要把 3.0 测试构建提前装成 `3.0.0` 或 `3.0.0-beta`，当前 `SemVer.parseStrict` 会忽略后缀，正式版可能被视为同版本。版本切换和发布检查见[3.0 计划](cc-remote-3.0-plan.md)。

### 给下一次开发会话的提示词

> 先阅读 `docs/cc-remote-handoff.md` 和 `docs/cc-remote-3.0-plan.md`，检查当前分支和未提交修改，确认包含 `31e08a4`。先跑 `--test-native` 和 `--test` 建立基线，再按 P0-1 排查虚拟屏唤醒后 1× 的问题。先增加可复现的测试，区分系统模式、状态接口和实际串流尺寸。保留现有授权、签名、网络和输入释放行为。未验证的实机结果单独标记，不要覆盖已安装应用或发布正式版本。

**第二台 Mac 基线（2026-12-19，提交 `731530e` 前后）**　Apple Silicon arm64，Xcode `/Applications/Xcode.app`，macOS SDK 27.0，Swift 6.4，CMake 4.4.4，Node 20.19.5，Python 3.10.11，esbuild 0.28.2。`viewer-macos/build.sh --test-native` 通过，Mbed TLS 3.6.4 最小构建通过（上游 `x509_crt.c` 有既有未初始化变量警告）。Claude 的 `370f641` 修复 Swift 6.4 SwiftPM 产物布局后，`bash viewer-macos/build.sh --test` 通过，包含 Bonjour、IPv4、HTTP 信令、手势、H.264/H.265 工厂及两条编解码回环。`SIGN_IDENTITY=- bash viewer-macos/build.sh --unified`、主机 `--check` 和临时签名验证通过。完整 `HostHTTPServerTests` 共 215 项，214 项通过，`UpdaterMenuTests.testMenuUpdateAvailableStartsInstallAndShowsProgress` 因测试期望旧的 release notes 字符串而失败，失败输出含应用重启提示。该项已在干净的 `a8273e0` 临时 worktree 复跑，仍以同样断言失败，确认为既有基线问题。`~/.nvm/versions/node/v22.22.0/bin/node --test tests/*.test.mjs` 共 158 项全部通过。此前 Node 20.19.5 的 156/158 结果是环境差异，Node 20 缺少 `navigator` 全局并触发前台 watchdog 断言差异。完整 XCTest 已在此 Xcode 环境执行，未进行第二台真实 Mac 睡眠唤醒和双机实测。
