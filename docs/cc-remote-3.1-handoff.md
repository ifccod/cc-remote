# CC 远程 3.1.0 签名机交接

> 本文记录历史版本。3.1.0 之后只构建一体版，当前构建与发布步骤见 [README](../README.md#从本机发布)。独立 Viewer 的构建和升级演练命令仅适用于旧标签。

开发机的工作已完成，接下来在**签名机**上完成双机验收、签名打包、回归和发布。正式证书私钥和 `~/Library/Application Support/LanRemote/signing-identity` 只在签名机上，必须在这里签名，才能延续已有应用的签名身份和自动更新兼容性。

## 当前状态

- 3.0.0 已发布：标签 `lanremote-v3.0.0`，`origin/main` 指向 `fcc5849`。
- 候选分支：`origin/perf/3.1`，包含：
  - 3.1 性能线：21 个提交，作者 Codex；
  - 3.0.1 修复：`fix/3.0.1`，合并提交 `353eaee`。
- 开发机验证（合并后）：
  - `HostHTTPServerTests` 225/225 通过；
  - `viewer-macos/build.sh --test` 通过；
  - `--unified --check` 通过，独立 Viewer 构建通过；
  - Node 22 网页测试 158/158，`minify-web.py --check` 通过。
  - **尚未做**：签名构建、双机实测、升级演练。
- 两份 `Info.plist` 的版本号仍是 `3.0.0`。

### 3.0.1 修复（用户反馈）

1. 已在 Tailscale 列表中的 Mac 不再重复出现在「附近设备」。
2. 禁止互相控制：控制端在 offer 中带上本机配对指纹。被控端发现自己正在控制对方时，返回 409 `reverse-control`；控制端也会提前拦截。需要两端都是新版才生效。
3. 主窗口底部新增「自动检查更新」开关，版本号旁写明「检查更新」。
4. 「直连网络」卡片显示 6 位访问口令，修复局域网首次连接时找不到口令的问题。
5. 连接时不再停在参数表单，默认用主显示器、「原始」画质直接连接；进入后再在浮条里调整。
6. 测试在 `TAILREMOTE_SETTINGS_PATH` 隔离模式下不读写登录钥匙串。原先 `DirectSameDeviceTests` 会读写正式 app 的配对钥匙串条目，并因弹出授权框卡住测试，签名机上尤其明显。

### 3.1 性能线

详细数据见 `docs/cc-remote-3.1-perf.md`。

- **手势**：
  - 修正旋转事件字段：原来误发成约 1500% 的缩放；
  - 提高滚轮精度：慢速滑动的小增量不再被取整丢掉；
  - 滚轮和指针移动避开可靠通道的队头阻塞；
  - 主机输入注入改到高优先级串行队列；
  - 捏合和旋转改用协商式二进制帧，新能力为 `gesture-binary`，旧主机回退到 JSON。
- **延迟和画质**：
  - 减少屏幕采集队列积压；
  - 修复播放延迟策略的 RTT 区间空洞；
  - 提高直连会话的初始码率；
  - 收紧直连的最大 QP。
- **包体**：精简运行时 WebRTC 产物，一体版约 6.57 MiB，Viewer 约 5.92 MiB。

## 发布前先问用户的决定

| 事项 | 建议 |
| --- | --- |
| 版本号 | 3.0.1 并入一起发，版本号 **3.1.0**，从 `perf/3.1` 发布。若用户只想先发小修，就从 `origin/fix/3.0.1` 发 3.0.1。 |
| 控制端去掉 WebRTC（包体可降到约 1.1–1.5 MiB） | 本版不做。自研接收路径在真实会话中达到功能对等后再决定，放 3.2 或之后。 |
| HEVC 4:4:4 | 本版不做，后续可作为隐藏实验开关。 |
| 独立 Viewer 包 `LanRemote-Viewer-*.zip` | 保留。已安装独立 Viewer 的用户只能通过它自动更新，它的 Bundle ID 与一体版不同。 |
| 公网打洞 | 不在本版。代码保存在 `next/nat-traversal` 和 `next/nat-traversal-ui` 两个分支。 |

后续规划：3.2 为 iPhone / iPad 原生控制端、Linux 兼容、Tesla 浏览器适配，并评估 CloudKit 用于发现和配对。

## 约束

- 测试时不要覆盖或运行 `macos/install.sh` 去替换日常在用的正式版。双机测试用构建目录里的 app，或拷到临时目录运行。
- 不改全局 IPv6、系统代理、路由；不依赖自建服务器。
- `--test`、`--unified`、Viewer 构建必须串行，不能同时跑。
- **公开发布（`--publish`、推送 `main`、打标签）必须先得到用户明确授权。**
- 报告和提交里不写真实 IP、`.ts.net` 域名、口令、邮箱。

## 步骤

### 1. 取代码和准备环境

```sh
git fetch origin
git switch perf/3.1 2>/dev/null || git switch -c perf/3.1 origin/perf/3.1
git pull --ff-only
git log --oneline -3
```

环境准备见 `docs/cc-remote-handoff.md` 第 2 节：

- 安装 Xcode、CMake、Node 22、esbuild 缓存；
- 运行 `bash tailrtc/scripts/build_mbedtls_min.sh`；
- WebRTC M158 的 zip 由脚本自动下载并校验 SHA-256。

注意事项：

- Swift 6.4 下 `--test` 依赖 `--build-system native`，脚本已处理。
- macOS 27 的 `ditto --arch arm64` 不会裁掉 x86_64。脚本已改用 `lipo -thin arm64`，`release-lanremote.sh` 也会拒绝非单架构的 WebRTC。

### 2. 自动化回归（临时签名，串行）

```sh
export ESBUILD_PATH="$HOME/Library/Caches/cc-remote-tools/node_modules/.bin/esbuild"
TAILREMOTE_SKIP_WEBRTC=1 swift test --package-path macos --disable-automatic-resolution --filter HostHTTPServerTests   # 应全部通过，约 20 秒；卡住通常是钥匙串授权框
~/.nvm/versions/node/v22.22.0/bin/node --test tests/*.test.mjs
python3 -I tests/macos/test_release_contract.py
bash viewer-macos/build.sh --test-native
bash viewer-macos/build.sh --test
SIGN_IDENTITY=- bash viewer-macos/build.sh --unified
SIGN_IDENTITY=- bash viewer-macos/build.sh
```

### 3. 双机实测（两台都跑本候选的一体版）

清单见 `docs/cc-remote-3.0-acceptance.md` A 部分，另外重点验证本版的改动：

- **3.0.1**：
  - 同一台 Mac 只在设备列表出现一次；
  - A 控制 B 时，在 B 上连接 A 被拒绝，并给出中文提示；
  - 直连卡片显示口令，用它可以在「附近设备」里连上；
  - 点「连接」直接进入画面，画质为「原始」；
  - 「自动检查更新」开关有效。
- **手势**：
  - 慢速双指滚动、惯性和回弹顺滑；
  - 在「预览」里双指旋转图片时，图片是旋转而不是放大；
  - 连续捏合缩放不卡顿；
  - 释放后没有卡住的修饰键。
- **性能**：
  - 局域网和 Tailscale 下，各看「性能与网络」面板 60 秒，记录码率、丢包、RTT 以及采集、编码、解码帧率；
  - 数据填进 `docs/cc-remote-3.1-perf.md`。
- **兼容**：
  - 3.1 控制 3.0.0 主机，3.0.0 控制 3.1 主机：输入和手势回退正常；
  - 浏览器连 3.1 主机，网页操控正常。

### 4. 写发布说明并改版本号

- 新建 `docs/cc-remote-3.1.0.md`，格式参照 `docs/cc-remote-3.0.0.md`。
  - 这份文件会写进 `latest.json`，显示在旧版的更新提示里。
  - 只写实测确认的内容，未实测的要如实说明。
- 把 `macos/Packaging/Info.plist` 和 `viewer-macos/Info.plist` 的 `CFBundleShortVersionString` 和 `CFBundleVersion` 都改成 `3.1.0`，共四处。
  - Bundle ID 和可执行文件名不改。
- 提交后，**经用户同意**再合入 `main` 并推送。
  - `release-lanremote.sh --publish` 要求 HEAD 等于 `origin/main`，且标签 `lanremote-v3.1.0` 尚不存在。

### 5. 签名构建、打包和发布

按 `docs/cc-remote-3.0-acceptance.md` B 部分「签名机-1」至「签名机-5」执行，把其中的 `3.0.0` 换成 `3.1.0`。

1. `unset SIGN_IDENTITY`，确认 pin 文件存在、工作树干净、四处版本号正确。
2. 正式签名串行构建 `--unified` 和 Viewer。`lipo -info` 应只显示 arm64。
3. 打包：
   - `bash scripts/release-lanremote.sh docs/cc-remote-3.1.0.md`
   - 校验 `SHA256SUMS`；
   - 两个 zip 都不超过 10 MiB；
   - 运行 `tests/macos/test_lanremote_release.sh`。
4. 用旧版（3.0.0、2.4.x）的**临时副本**演练升级：
   - 运行 `tests/macos/CheckUpgrade.swift`；
   - 不要动 `~/Applications` 里正在用的版本。
5. 用户明确授权后执行：
   - `bash scripts/release-lanremote.sh --publish docs/cc-remote-3.1.0.md`；
   - 用 `gh release view lanremote-v3.1.0` 核对 4 个资产；
   - 旧版「检查更新」能识别到 3.1.0。

## 已知问题

- 冷启动后第一个 Tailscale 7443 请求可能要等十几秒，之后正常。
- 开着代理 Fake-IP（198.18.0.0/15）时，浏览器打开 `.ts.net` 会失败；原生控制端不受影响。
- 主机侧注入 `rotate` 缺少独立单元测试。
- 历史问题，未修：
  - `Updater.swift` 里有一处硬编码的中文重启提示；
  - `viewer-macos/App.swift` 的 watchdog 有一个 Sendable 警告。
