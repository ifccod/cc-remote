# CC 远程 3.0.0 双机验收与签名发布清单

> 本文记录历史版本。3.1.0 之后只构建一体版，当前构建与发布步骤见 [README](../README.md#从本机发布)。独立 Viewer 的构建和升级演练命令仅适用于旧标签。

> 来源：统一验收报告第四节（验收提交 `8ac5bc2`，本机自动化全部通过）。当前候选提交在 `feature/stream-scale`，至少为 `3f23666`（已修复 macOS 27 上 WebRTC 未裁剪为 arm64 导致包体超限）。
> `scripts/release-lanremote.sh --publish` 要求 HEAD 与远端 `main` 一致，公开发布前须先合入 `main`。


### A. 需双机验收清单（两台真实 Mac：被控机 H + 控制机 C）

> **统一准备**：
> 1. 两台 Apple Silicon Mac 均运行同一候选提交构建的**一体版**（`LanRemote.app` / `CC远程.app`）；**不要**覆盖日常主力机正在用于远程维护的已安装应用，也不要修改系统全局手势、系统代理或路由设置。
> 2. 被控机 H 已授予该应用的「屏幕录制」与「辅助功能」权限，且连接至少 1 块实体显示器；控制机 C 具备内置或外接触控板与音频输出。
> 3. 测试全程使用空白测试桌面与测试用无敏感文本，**严禁在任何记录中贴真实 IP、`.ts.net` 域名、口令、Cookie 或 SDP**。

#### 双机-1｜Retina 2× 虚拟屏睡眠唤醒恢复（P0-1）
- **准备**：H 连接实体屏并开启被控；C 连接 H 后在显示器选择「智能适配」（2× 虚拟屏，例如逻辑 `1710×1074`、HiDPI 开、60 Hz），串流清晰度设为**原始**。记录 H 实体屏初始排列与分辨率。
- **操作**：
  1. 在 H 依次执行：正常退出重启应用 → 连续 **3 次** `pmset displaysleepnow` 休眠 10 秒后唤醒 → **屏幕休眠期间重启应用再唤醒** → 手动改 `1×` 后休眠唤醒 → 删除虚拟屏后休眠唤醒。
  2. 每次唤醒稳定后，在 H 终端执行只读核验命令：
     ```sh
     swift - <<'SWIFT'
     import AppKit
     for screen in NSScreen.screens {
         guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
               let m = CGDisplayCopyDisplayMode(id) else { continue }
         print("逻辑", m.width, m.height, "像素", m.pixelWidth, m.pixelHeight,
               "倍率", screen.backingScaleFactor, "刷新率", m.refreshRate,
               "休眠", CGDisplayIsAsleep(id) != 0)
     }
     SWIFT
     ```
- **通过标准**：
  - 连续 3 次睡眠唤醒及休眠期重启唤醒后，虚拟屏数量恒为 `1`，系统模式满足 `像素 == 2 × 逻辑`、`倍率 == 2.0`，C 端「原始」档位画面尺寸为 2× 像素，实体屏排列与模式未变；
  - 手动改 `1×`、删除虚拟屏均不被旧配置覆写；若遇系统限制无法进入 2×，C 端显示器列表明确显示 `⚠ 当前 1×，未达所选倍率`。

#### 双机-2｜可信设备配对（SAS v2）、免密重连与撤销即断（P1-2）
- **准备**：H 开启局域网直连（可信 Wi-Fi）及 Tailscale HTTPS（两条路径均测）；确认 C 当前未与 H 配对。
- **操作**：
  1. **首次配对**：C 输入口令连上 H 后点「设为可信主机…」，核对 C 与 H 弹窗上的 **6 位配对码是否完全一致**，先测 1 次在 H 点拒绝（确认未免密），再重新发起并在 H 点允许。
  2. **重启免密重连**：同时退出并重新打开 H 与 C，直接发起连接。
  3. **撤销即断与口令回退**：C 保持视频连接不断，在 H 菜单栏「可信设备」撤销 C → 观察当前会话是否**立即断开** → C 尝试无口令重连 → 再输入正确局域网直连口令重连。
  4. **Tailscale 路径复测**：通过 `.ts.net:7443` 重复「设为可信主机」状态轮询与撤销。
- **通过标准**：
  - 两端 6 位配对码一致，拒绝不落盘，允许后重启可免口令直连；
  - 撤销后活跃视频会话**立即断开**，免密重连被拒（`401`），且输入有效局域网直连口令可正常重新连上（不卡死 401）；
  - Tailscale HTTPS 路径配对轮询与撤销均正常（验证 F-01 修复）。

#### 双机-3｜远端光标、双向剪贴板与密码管理器过滤、滚轮惯性与双指旋转（P0-2）
- **准备**：在 H 打开空白桌面、文本编辑器（或浏览器输入框）、可旋转图片（预览 App）及 1Password / macOS 密码 App（或其他标记 `ConcealedType` 的工具）；C 打开「同步剪贴板文本」和「手势转发」。
- **操作**：
  1. **光标形状**：接管状态下依次悬停 H 桌面、文本框、网页链接、窗口左右/上下拉伸边缘、十字选区，再移到浮条或画面外。
  2. **双向剪贴板 + 敏感过滤**：
     - 在 C 复制一段普通测试文本 → 移入画面接管 → 在 H 粘贴；
     - 在 H 复制另一段测试文本 → 移出画面或 `⌃⌥Esc` 释放 → 在 C 粘贴；
     - 在 C 从密码管理器复制一条带 `ConcealedType` 标记的测试项（或终端临时写入带 `org.nspasteboard.ConcealedType` 的假文本）→ 移入画面 → 在 H 粘贴。
  3. **滚轮惯性与双指旋转**：在 H 网页/长文档中双指快速滑动观察惯性滚动与边界回弹；在 H 预览 App 打开图片双指旋转；实测双指捏合、双指双击、三/四指轻扫与浮条「桌面操作」5 项，按住修饰键移出/失焦/按 `⌃⌥Esc`。
- **通过标准**：
  - 本机硬件光标实时切换为工字/手形/拉伸箭头等形状，离开画面或移入浮条立即恢复标准箭头；
  - 普通测试文本双向同步正常无乱码；带 `ConcealedType` 的假密码**绝不会**出现在 H 剪贴板中；
  - 双指滚动具备自然惯性与回弹，预览 App 响应双指旋转；三/四指若被本机 macOS 拦截时，浮条「桌面操作」5 项可正常触发且无卡键、无残留 `Control`。

#### 双机-4｜浮条「性能与网络」、切换显示器与会话中静音（P1-1 / P1-4）
- **准备**：H 开启声音播放测试音频（且有多块显示器或 1 实体屏 + 1 虚拟屏）；C 连接时开启音频。
- **操作**：
  1. 点击浮条「静音主机声音」按钮切换静音/取消静音各 2 次；同时测试连接时未勾选音频时静音按钮是否隐藏。
  2. 点击浮条「切换显示器」菜单切换到另一块屏幕（验证只重连当前窗口）。
  3. 打开浮条「性能与网络」面板，观察持续滚动测试页 ≥ 60 秒，分别在局域网直连与 Tailscale 下核对面板全部 10 行指标；断线重连 1 次。
  4. **兼容性**：用 3.0 C 连 1 台 2.4.x 旧主机（验证输入回退、统计缺字段显示「未知」）；用浏览器（Safari / Chrome）连 3.0 H（验证原有网页操控与简中界面无回归）。
- **通过标准**：
  - 静音按钮点击后远端声音立即静音/恢复，不触发视频重连；未开音频时按钮隐藏；
  - 浮条切屏后仅重连当前窗口并正确切换画面；
  - 面板准确显示媒体路径（局域网 / Tailscale 直连 / DERP 区域代号）、RTT、码率、丢包、采集/编码/解码 fps，**绝不显示真实 IP 与设备域名**，重连后码率与丢包清零；
  - 2.4.x 旧主机与浏览器连接均正常，并将 60 秒性能与延迟数据填入 `docs/cc-remote-3.0-plan.md` 实测表。

#### 双机-5｜Bonjour 发现与权限恢复
- **准备**：两台 Mac 同在可信 Wi-Fi，H 开启局域网直连。
- **操作**：在 C 工作台查看「附近设备」，依次测试 H 关直连、改端口、休眠唤醒，以及在 C 系统设置关闭再恢复「本地网络」权限。
- **通过标准**：仅暴露临时别名、不含口令；改端口/休眠实时更新无重复；拒绝权限给出提示且不崩溃，恢复授权后可再次发现。

---

### B. 需签名机发布操作清单（仅在原签名 Mac 执行）

> **前提**：双机验收通过、候选提交已审核合并至 `origin/main` 且远端 GitHub Actions `CI Checks` 全绿；已保留一份可启动的旧正式版（如 2.4.4）应用备份副本用于升级演练与回滚。

#### 签名机-1｜同步四处版本号为 `3.0.0` 并确认干净提交
- **操作**：在发布提交中将 `macos/Packaging/Info.plist` 与 `viewer-macos/Info.plist` 的 `CFBundleShortVersionString` 和 `CFBundleVersion` 均改为 `3.0.0`（保留 `com.ifccod.lanremote` / `LanRemote` 与 `com.ifccod.lanremote.viewer` / `LanRemoteViewer`），合入 `main` 后在签名机检出并执行：
  ```sh
  unset SIGN_IDENTITY
  test -f "$HOME/Library/Application Support/LanRemote/signing-identity" && echo "pin-file-present"
  git status --porcelain --untracked-files=normal
  for p in macos/Packaging/Info.plist viewer-macos/Info.plist; do
    echo "=== $p ==="
    for k in CFBundleShortVersionString CFBundleVersion CFBundleIdentifier CFBundleExecutable; do
      echo "$k=$(plutil -extract "$k" raw -o - "$p")"
    done
  done
  ```
- **通过标准**：`pin-file-present`、工作树空、四处版本均为 `3.0.0`、`SIGN_IDENTITY` 未设置。

#### 签名机-2｜串行正式签名构建并核验单架构 `arm64`（防 macOS 27 `ditto` 坑）
- **操作**（**严禁设置 `SIGN_IDENTITY=-`，必须严格串行**）：
  ```sh
  bash viewer-macos/build.sh --unified
  bash viewer-macos/build.sh
  lipo -info macos/.build/LanRemote.app/Contents/Frameworks/WebRTC.framework/WebRTC
  lipo -info 'viewer-macos/.build/LanRemote Viewer.app/Contents/Frameworks/WebRTC.framework/WebRTC'
  ```
- **通过标准**：两次构建均通过固定证书签名与 `--check`；两条 `lipo -info` 均输出 **`Non-fat file: ... is architecture: arm64`**（`3f23666` 起两处 `build.sh` 已改用 `lipo -thin arm64`，`release-lanremote.sh` 也会拒绝非单架构 WebRTC；若仍含 `x86_64`，说明检出的提交不对）。

#### 签名机-3｜离线打包、包体门禁与发布脚本演练
- **操作**：
  ```sh
  bash scripts/release-lanremote.sh docs/cc-remote-3.0.0.md
  (cd .build/lanremote-3.0.0 && shasum -a 256 -c SHA256SUMS)
  python3 -I scripts/cc-package-size.py .build/lanremote-3.0.0/CCRemote-3.0.0-arm64.zip --max-mib 10
  python3 -I scripts/cc-package-size.py .build/lanremote-3.0.0/LanRemote-Viewer-3.0.0-arm64.zip --max-mib 10
  bash tests/macos/test_lanremote_release.sh   # 需要签名机上的 signing-identity 固定指纹文件
  ```
- **通过标准**：
  - 打印 `已打包至 .../.build/lanremote-3.0.0`，两份 ZIP 的 `SHA256SUMS` 均 `OK`；
  - 两份 ZIP 均满足 **`上限 10 MiB：达标`**（预期约 6.6–6.8 MiB）；
  - 输出 `离线演练通过，未调用真实 Git 或 GitHub。`。

#### 签名机-4｜同证书升级与错误摘要拒绝演练（仅操作旧版临时副本，绝不碰 `~/Applications`）
- **操作**（将旧包备份路径替换为实际路径）：
  ```sh
  TAILREMOTE_SKIP_WEBRTC=1 swift build --build-system native --package-path macos --product TailRemote
  b=$(TAILREMOTE_SKIP_WEBRTC=1 swift build --build-system native --package-path macos --show-bin-path)
  swiftc -I "$b" -I "$b/CTailRTC.build" -I "$b/VirtualDisplay.build" -I "$b/Modules" \
    tests/macos/CheckUpgrade.swift @"$b/TailRemote.product/Objects.LinkFileList" \
    tailrtc/.deps/mbedtls-min/lib/lib{mbedtls_srv,mbedx509,mbedcrypto}.a -o /tmp/check-upgrade-host
  /tmp/check-upgrade-host .build/lanremote-3.0.0/latest.json "/path/to/backup-2.4.4/CC远程.app"

  swiftc -D LANREMOTE_VIEWER \
    macos/Sources/TailRemote/{Updater,UpdaterTypes,NonModalAlert,UI/AppLanguage,UI/AppLanguageStrings}.swift \
    tests/macos/CheckUpgrade.swift -o /tmp/check-upgrade-viewer
  /tmp/check-upgrade-viewer .build/lanremote-3.0.0/latest.json "/path/to/backup-2.4.4/LanRemote Viewer.app"
  rm -f /tmp/check-upgrade-host /tmp/check-upgrade-viewer
  ```
- **通过标准**：分别输出 `CCRemote 2.4.4 → 3.0.0 校验和替换通过` 与 `LanRemote-Viewer 2.4.4 → 3.0.0 校验和替换通过`。

#### 签名机-5｜正式公开签发与发布后复核（需维护者明确授权）
- **操作**：
  ```sh
  test "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" && echo "head-matches-origin-main"
  git ls-remote --tags origin refs/tags/lanremote-v3.0.0
  # 确认上述无既有标签且已获授权后执行：
  bash scripts/release-lanremote.sh --publish docs/cc-remote-3.0.0.md
  gh release view lanremote-v3.0.0 --repo ifccod/cc-remote \
    --json isDraft,isPrerelease,tagName,targetCommitish,assets
  ```
- **通过标准**：`isDraft: false`、`isPrerelease: false`、4 个资产（`CCRemote-3.0.0-arm64.zip`、`LanRemote-Viewer-3.0.0-arm64.zip`、`SHA256SUMS`、`latest.json`）上传完整且 SHA-256 吻合；保留旧版备份前提下，一体版与独立 Viewer「检查更新」均可识别 `3.0.0` 且附件不含私钥/口令/截图/配置。

---
