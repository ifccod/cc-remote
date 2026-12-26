<div align="center">

<br />

<img src="docs/assets/logo.png" width="88" height="88" alt="CC 远程" />

# CC 远程 · cc-remote

在局域网或 Tailscale 中，使用浏览器或原生 Mac 客户端远程操作电脑。主机、网页和 Mac 客户端默认使用简体中文。

[中文使用指南](docs/i18n/README.zh-CN.md) · [上游项目](https://github.com/LewisOrton/tailremote) · [安全说明](SECURITY.md) · [AGPL-3.0](LICENSE)

</div>

**[下载 CC 远程最新版](https://github.com/ifccod/cc-remote/releases/latest)** · Apple Silicon，macOS 13 或以上。两台 Mac 都可以安装 `CCRemote-版本号-arm64.zip`。同一个应用可主控也可被控。3.1.0 是最后一个提供独立 Viewer 的版本。旧版独立 Viewer 用户请手动下载并安装一次一体版，之后可在应用内更新。

本项目基于 Lewis Orton 的 TailRemote v2.3.1 开发。下方折叠的上游说明和性能基准不是本版实测。GitHub 发布包采用项目自签名证书，未通过 Apple 公证。首次安装请检查下载来源和 SHA256SUMS。建议把应用放在 `~/Applications`，不要和旧版 LanRemote 或上游主机同时运行。

## 安装与开发

已经使用 3.0.0 开发版的用户需手动换装一次[正式包](https://github.com/ifccod/cc-remote/releases/latest)，因为同版本号不会触发升级。之后可在应用内更新。更换签名后请复查系统权限。启用「同步剪贴板文本」后，接管与释放画面时会同步两端的文本，包括连接前复制的内容。不需要此功能时，请在连接前取消勾选。

正式源码以 `main` 和对应版本标签为准。[发布说明](docs/cc-remote-3.2.0.md) · [开发环境与构建](docs/cc-remote-handoff.md) · [开发计划](docs/cc-remote-3.0-plan.md) · [双机验收清单](docs/cc-remote-3.0-acceptance.md)

## 快速连接

- **局域网**：在被控端开启「直连网络」。同一局域网的另一台 Mac 在「快速连接」输入六位访问口令，点「连接」，核对直连地址并确认设备。口令不参与 Bonjour 广播，也不会向其他候选设备试发。若搜不到设备，请检查本地网络权限，或在被控端选择「直连网络 → 复制链接」，将完整链接粘贴到控制端或浏览器。含口令的链接不要公开或发到 Issue。
- **异地**：两端都开启 Tailscale，确保设备可以互访。复制 `https://设备域名.ts.net:7443` 链接，口令留空。用 IP 访问直连端口 7444 时仍需要直连口令。使用代理时请将 `+.ts.net` 排除出 Fake IP，并让 Tailscale 网段走直连。原生端会优先根据本机的 Tailscale 设备列表连接，并保留原域名证书验证。
- **多设备** 在「连接」菜单选「新建窗口」或「新建标签页」。远程控制中先按 `⌃⌥Esc` 释放输入，再用 `⌘N`、`⌘T` 或 `⌘W`。画质和显示器可直接在浮条上切换，码率上限、帧率、编码和声音在「更多 → 连接设置」里，更改后只重连当前桌面，画面不会闪回设置页。每台电脑的这些设置会分别记住。主机虚拟屏是共享资源，调整时也会影响正在观看同一虚拟屏的设备。
- **键鼠接管** 可分别设置系统快捷键、触控板手势和鼠标移入自动接管。仅修改这些开关会即时生效，视频保持连接。关闭自动接管后，首次左键单击只接管画面，移出或切换窗口后需再次点击。
- **触控板** 双指滚动始终保留。开启「转发双指手势」后，双指捏合会缩放远端内容，双指轻点两下会模拟一次放大，在原位置再做一次会模拟缩小。三指、四指手势由本机处理。要操作远端，请点浮条的「桌面操作」，选择上一个桌面、下一个桌面、调度中心、应用窗口或显示桌面。效果取决于远端 Mac 的快捷键和当前应用，本机系统手势设置保持不变。
- **更新** 旧测试版要手动安装一次。开启自动检查后，应用启动时检查本仓库的 `latest.json`，随后每小时判断距上次检查是否已满 6 小时。检查失败后，间隔满 30 分钟即可重试。Mac 唤醒约 30 秒后也会判断是否需要补查。用户确认后下载、校验 SHA-256、版本、应用标识和签名证书，替换并重新启动。可从应用菜单手动检查。不要在唯一的远程连接上尝试首次更换签名。

## 连接与语言设置

1. 在被控 Mac 上运行本分支构建的应用，按提示授予「屏幕录制」和「辅助功能」权限。
2. 在可信局域网中开启「直连网络」，将访问链接复制到另一台设备的浏览器。链接包含访问口令，请妥善保管，勿将直连端口暴露到公网。
3. 在远程画面顶部中央唤出工具栏，点击「拉满」或「省流」打开画质面板。

Mac 菜单栏的 CC 远程图标和网页画质面板中都有「语言 / Language」。两端分别记住选择，可切换为简体中文、English 或跟随系统（网页跟随浏览器）。中英文均可在无外网的局域网中使用。

## 网页有黑边时怎么选

桌面浏览器打开「显示器 → 缩放」。选「智能适配」后，Mac 主机会创建或调整虚拟屏，使桌面比例跟随浏览器可用区域。切换显示器或离开页面后停止跟随，虚拟屏会保留。虚拟屏是另一块桌面，原屏幕上的窗口可能需要移过去。

如果要留在当前屏幕，选「适应窗口」可显示完整画面并保留黑边，选「裁剪铺满」会切掉部分边缘，选「拉伸铺满」会改变画面比例。也可以选「实际尺寸」。

## 用另一台 Mac 控制

1. 在两端安装 `CC远程.app`。直连的认证和信令使用 HTTP，请仅在可信网络中使用。
2. 输入六位访问口令查找并确认附近设备，或粘贴完整链接，也可以填写 IP 地址和口令。连接后优先进入物理主屏，默认使用「均衡」画质（最高约 2560×1440），网络好时可在浮条改成「清晰」。连过的电脑会留在主窗口的「最近连接」里，只记地址、名称和设置，不记口令。已配对或通过 Tailscale 连接的电脑断线后会在原画面上自动重连。自动编码在主机支持且本机具备 HEVC 硬解能力时优先 H.265。
3. 窗口激活后，移入画面即可控制，移出、失焦或断开会释放键鼠。点击浮条上的「释放」，或按 **Control + Option + Esc** 暂停接管，点击画面恢复。勾选「接管系统快捷键」后，按提示给正在使用的应用授予辅助功能权限。未授权时保留窗口级快捷键，部分系统保留组合键仍可能由本机处理。

**移动浮条**：把鼠标移到画面顶边，拖动浮条左侧的把手。移动后，把鼠标移到新位置附近即可唤出。双击把手或右键选择「复位到顶部居中」。每个窗口的位置独立，新窗口仍从顶部开始。

**不想改变外接显示器排列时，请选物理屏。** 缩放控制端窗口不会在主机上新建显示器。之前保存的虚拟屏不会因升级被删除。要移除它，请先结束会话，在主机的 macOS 菜单栏点 CC 远程图标 →「移除本机虚拟显示器…」，确认后移除。虚拟屏上的窗口可能移到其他屏幕。

两端都升级到 3.1.10 后，在没有常驻虚拟屏的 Mac 上选择「临时虚拟屏 · 随窗口适配…」并确认，才会创建临时屏。最后一个使用它的会话结束后等待 3 秒再移除，期间重新接入会保留屏幕。若建屏后一直没有会话接入，约 30 秒后清理。已有常驻虚拟屏时只调整模式，不改变其保留设置。旧主机和网页的「智能适配」仍可能保留虚拟屏。

原生端虚拟屏适配使用 Retina 2×，窗口尺寸改变后会短暂重连。默认请求 60 Hz。使用本分支新版 Mac 主机时，显式选择 90 或 120 fps 会同时申请对应的虚拟屏刷新率。实际流畅度还受采集、编解码、网络和控制端屏幕限制。点浮条最前面的网络状态可查看每秒收到的解码帧数，无法据此推算打字延迟。

## 保持 Retina 2×，单独调整串流清晰度

如果降到 1× 后打字流畅但文字发虚，可以先保留显示器的 Retina 2×，在桌面浏览器的「画质 → 串流清晰度」里选择「均衡」。

| 档位 | 串流像素上限 | 适用场景 |
| --- | --- | --- |
| 原始（默认） | 沿用上游的尺寸选择 | 优先保留细节 |
| 均衡 | 3,686,400 像素（相当于 2560 × 1440） | 编写代码、阅读和打字 |
| 极速 | 2,073,600 像素（相当于 1920 × 1080） | 优先降低编码负担 |

档位按显示器保存，**下次重连或刷新页面生效**。切档不会主动断开连接，也不会修改远端桌面布局。上限按像素总量计算，画面按比例缩小到偶数尺寸，不放大低分辨率画面。可打开「性能浮窗」查看帧率、码率和网络状况。

## 在 Apple Silicon Mac 上构建

准备好 Swift、CMake、Python 3 和 Node.js 后，在仓库根目录执行以下命令。

```sh
bash tailrtc/scripts/build_mbedtls_min.sh
bash viewer-macos/build.sh
bash viewer-macos/build.sh --test
```

本地构建可把钥匙串中代码签名证书的 40 位十六进制 SHA-1 指纹单独写入 `~/Library/Application Support/LanRemote/signing-identity`。配置存在时，找不到对应私钥会停止构建。显式传入 `SIGN_IDENTITY` 会覆盖该设置，其中 `-` 表示临时签名。首次换用固定证书时，建议在被控 Mac 旁操作并重新检查两项权限。本地自签名适用于自用，未经过 Apple 公证。请保留签名机钥匙串中的原始身份，重新生成同名证书会改变身份。

正式版用 `bash viewer-macos/build.sh --unified-tailrtc` 构建，控制端使用自研 TailRTC，不含 Google WebRTC。需先运行 `tailrtc/scripts/build_mbedtls_min.sh`。`--unified` 保留 3.1 的 WebRTC 接收路径，便于对比和回退，首次构建会下载并校验 WebRTC M158。`--test` 依次运行 Bonjour 模拟、IPv4 地址和信令、手势、离屏布局、虚拟屏配置和双编码回环检查，不连接正在运行的主机。请等主机构建结束后再运行测试，两者使用相同的 SwiftPM 构建目录。

`bash viewer-macos/build.sh --test-native` 不下载或链接 Google WebRTC。它用合成画面验证 VideoToolbox 编码、TailRTC RTP 分包、独立重组和 H.264 / H.265 解码，并比对像素图案。此测试不包含网络、音频或输入通道。完整的原生接收、音频、弱网和多窗口检查用 `--test-tailrtc`。

统一应用的构建路径仍为 `macos/.build/LanRemote.app`，打包时改名为 `CC远程.app`。沿用 LanRemote 的 Bundle ID 和配置路径，方便迁移。单独运行 `bash macos/build.sh --release` 只构建主机，不含原生控制端。

## 从本机发布

签名机保管私钥，不向 GitHub 上传证书或钥匙串。每次先同步 `macos/Packaging/Info.plist` 中的 `CFBundleShortVersionString` 和 `CFBundleVersion`，更新发布说明 `docs/cc-remote-版本号.md`，另写一份给更新弹窗用的短说明 `docs/cc-remote-版本号.short.txt`（最多 200 字、12 行，不用粗体），重新构建一体版并运行上述测试。同一份签名应用提供两种格式，`CCRemote-版本号-arm64.zip` 兼容旧版，`CCRemote-版本号-arm64.tar.xz` 用于支持新格式的客户端在 macOS 14.8 及以上优先下载。XZ 下载失败，或摘要正确但解压失败时回退到 ZIP；摘要、身份、版本或签名不符时停止安装。另附 `SHA256SUMS` 和 `latest.json`。签名机可用 `brew install advancecomp xz` 启用增强压缩，缺少工具时使用系统压缩。以下命令默认仅打包，显式 `--publish` 会检查 origin 与 main、创建草稿、核对附件后设为最新正式版。发布前确保工作树干净，HEAD 已推送到 Fork 的 main，且版本标签不存在。

```sh
version=$(plutil -extract CFBundleShortVersionString raw -o - macos/Packaging/Info.plist)
bash scripts/release-lanremote.sh "docs/cc-remote-$version.md"
bash scripts/release-lanremote.sh --publish "docs/cc-remote-$version.md"
```

<details>
<summary>English · 上游项目说明与性能基准</summary>

<div align="center">

# TailRemote

**The fastest remote desktop. 0.5 MB native host (macOS · Windows · Omarchy) over Tailscale & LAN.**

**[iPad, Android & Steam Apps · Join TestFlight →](https://tailremote.com/apps)**

**[Website](https://tailremote.com)** &nbsp;·&nbsp; **[Docs](https://tailremote.com/docs)** &nbsp;·&nbsp; **[#1 Benchmark](https://tailremote.com/blog/fastest-remote-desktop-benchmark)** &nbsp;·&nbsp; **[Mac Benchmark](https://tailremote.com/blog/best-remote-desktop-for-mac-benchmark)** &nbsp;·&nbsp; **[SKILL.md](SKILL.md)** &nbsp;·&nbsp; **[Support](https://buymeacoffee.com/lewisorton)**

<sub>
<b>English</b> ·
<a href="docs/i18n/README.zh-CN.md">简体中文</a> ·
<a href="docs/i18n/README.zh-TW.md">繁體中文</a> ·
<a href="docs/i18n/README.ja.md">日本語</a> ·
<a href="docs/i18n/README.ko.md">한국어</a> ·
<a href="docs/i18n/README.de.md">Deutsch</a> ·
<a href="docs/i18n/README.fr.md">Français</a> ·
<a href="docs/i18n/README.es.md">Español</a> ·
<a href="docs/i18n/README.pt.md">Português</a>
</sub>

<br /><br />

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/hero-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/hero-light.svg" />
  <img src="docs/assets/hero-dark.svg" width="900" alt="TailRemote: under-0.5 MB native macOS, Windows, and Omarchy (Arch Linux · Hyprland) remote desktop host streaming 120fps hardware HEVC via P2P WebRTC to any browser over Tailscale or LAN" />
</picture>

</div>

<br />

> Every modern browser already decodes hardware HEVC over WebRTC. Your devices already share an encrypted WireGuard tunnel. Yet remote desktop software still demands 100 MB Electron clients, cloud accounts, and third-party relays.
>
> **TailRemote is the missing 0.5 MB native host.** Install it on macOS, Windows, or Omarchy (Arch Linux · Hyprland), open a link or scan a QR code on any desktop, iPad, or phone, and your screen is right there - at up to 120fps, peer-to-peer.

<br />

## Real-World Benchmark

<div align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-apps-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-apps-light.svg" />
  <img src="docs/assets/bench-apps-dark.svg" width="900" alt="TailRemote 9-App Benchmark (240 ms RTT)" />
</picture>

<sub>**[▶ 4K60 Video](https://www.youtube.com/watch?v=Bq3B-bukrRM)** · **[Full Report](https://tailremote.com/blog/fastest-remote-desktop-benchmark)** · **[Mac Benchmark](https://tailremote.com/blog/best-remote-desktop-for-mac-benchmark)** · **[Benchmark Repo](https://github.com/LewisOrton/remote-desktop-benchmark)**</sub>
</div>

<br />

## Quick Start

Ask your agent to install it:

```text
Read https://tailremote.com/SKILL.md and install TailRemote on this machine.
```

Or, if you prefer the traditional way:

| Platform | Requirements | Direct Download |
| :--- | :--- | :--- |
| **macOS** | macOS 13.0+ (Apple Silicon) | [TailRemote-arm64.dmg](https://github.com/LewisOrton/tailremote/releases/latest/download/TailRemote-arm64.dmg) (0.54 MB) · [R2 Mirror](https://dl.tailremote.com/releases/latest/TailRemote-arm64.dmg) |
| **Windows** | Windows 10 / 11 (x64) | [TailRemote-windows-x64-setup.exe](https://github.com/LewisOrton/tailremote/releases/latest/download/TailRemote-windows-x64-setup.exe) (0.52 MB) · [Portable .zip](https://github.com/LewisOrton/tailremote/releases/latest/download/TailRemote-windows-x64.zip) · [R2 Mirror](https://dl.tailremote.com/releases/latest/TailRemote-windows-x64-setup.exe) |
| **Omarchy** | Arch Linux · Hyprland (x86_64) | [Arch `.pkg.tar.zst`](https://github.com/LewisOrton/tailremote/releases/latest) (272 KB) · `pacman -U tailremote-*.pkg.tar.zst` |

1. **Install the host** on the machine you want to control - on macOS, drag **LanRemote.app** to `/Applications` and grant **Screen Recording** & **Accessibility**; on Windows, run the single-file installer (see [windows/README.md](windows/README.md)); on Omarchy (Arch Linux · Hyprland), install the `.pkg.tar.zst` package with `sudo pacman -U tailremote-*.pkg.tar.zst` and enable the user service with `systemctl --user enable --now tailremote-host.service`.
2. **Enable HTTPS Certificates** in your [Tailscale Admin Console](https://login.tailscale.com/admin/dns) - or switch TailRemote to **LAN / VPN** mode for local networks, Headscale, NetBird, ZeroTier, or custom WireGuard.
3. **Connect** by opening `https://<your-machine>.ts.net:7443` in any browser or scanning the QR code in TailRemote - no TailRemote viewer app needed (in Tailscale mode, your viewing device needs tailnet access; in LAN / VPN mode, open directly).

> **Restrictive Tailscale grants / firewalls:** the web UI uses `tcp:7443`, while WebRTC media uses ephemeral peer-to-peer UDP (`udp:*`). Allow both from viewer to host so ICE does not stall at `checking`.

<br />

## How It Compares

| | **TailRemote** | TeamViewer / AnyDesk | RustDesk | Parsec | Moonlight + Sunshine |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Browser viewer (no viewer app)** | **Yes (any browser)** | Web (account / cloud) | Web (Pro / preview) | No | No |
| **Host package size** | **0.54 MB** macOS / **0.52 MB** Win / **272 KB** Omarchy | ~100-200 MB+ | ~20-40 MB | ~25-70 MB | ~40-100+ MB |
| **No vendor cloud & no paywall** | **Yes** (AGPL-3.0, Tailscale / LAN) | No (paid / popups) | Self-host or relay | Account / Warp paid | **Yes** (LAN / VPN) |
| **Hardware HEVC up to 120fps** | **Yes** | No (office FPS) | Partial | **Yes** | **Yes** |
| **Virtual display + Match screen** | **Yes** (native / 1-click VDD) | Limited / paid | Manual setup | Paid (Warp) | Manual setup |
| **Remote unlock (Lock / UAC)** | **Yes** (native helper) | **Yes** | **Yes** | Limited | **Yes** |
| **Agent-ready CLI + `SKILL.md`** | **Yes** | No | No | No | No |
| **Ad-hoc support for non-tech users** | No (needs Tailscale or LAN/VPN) | **Yes** | **Yes** | Account | No (LAN / VPN) |
| **Linux host** | **Yes** (Omarchy · Arch / Hyprland) | **Yes** | **Yes** | Client only | **Yes** |
| **HDR / 4:4:4 / Gamepad streaming** | No (4:2:0 SDR desktop focus) | No | No | **Yes** (4:4:4 paid) | **Yes** |

<br />

## Under the Hood

<div align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/arch-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/arch-light.svg" />
  <img src="docs/assets/arch-dark.svg" width="900" alt="TailRemote zero-relay P2P architecture: any browser connects directly to the macOS, Windows, or Omarchy host via WebRTC DTLS/SRTP over Tailscale WireGuard or LAN with no cloud server" />
</picture>
<br /><br />
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/stack-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/stack-light.svg" />
  <img src="docs/assets/stack-dark.svg" width="900" alt="TailRemote zero-framework native stack: ScreenCaptureKit, DXGI, and Hyprland capture; VideoToolbox, NVENC/AMF/QSV, and VA-API HEVC encoding; and custom TailRTC without Electron or Qt" />
</picture>
<br /><br />
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://tailremote.com/api/size-history.svg?theme=dark" />
  <source media="(prefers-color-scheme: light)" srcset="https://tailremote.com/api/size-history.svg?theme=light" />
  <img src="https://tailremote.com/api/size-history.svg?theme=dark" width="900" alt="TailRemote release binary size history chart: signed macOS .dmg, Windows setup.exe, and Omarchy .pkg.tar.zst packages tracked against the 500 KB ceiling across releases" />
</picture>
</div>

<br />

- **Custom pure-C WebRTC engine (`TailRTC`)** - Replaces Google's multi-megabyte `libwebrtc` with a small C11 stack ([`tailrtc/`](tailrtc/README.md)) supporting hardware HEVC/H.264 video (`VideoToolbox`, NVENC, AMF, QuickSync, VA-API), Opus audio (Apple `AudioToolbox` on macOS, in-tree `TailOpus` on Windows & Linux), congestion control, and data channels. Brings the signed macOS `.dmg` down to **`0.54 MB`**.
- **Zero-framework native hosts** - Written directly against OS APIs: pure AppKit and `Network.framework` on macOS, pure Win32/Direct2D and Winsock2 on Windows (`0.52 MB` installer), and pure C11 Wayland Hub UI, PipeWire audio, Wayland input/clipboard, automatic display wake & sleep inhibit, and Wake-on-LAN on Omarchy (`Arch Linux · Hyprland`, `272 KB` `.pkg.tar.zst` package). No WebView, no FFmpeg, and no bundled runtime DLLs.
- **Built for desktop and touch** - Opens as a frameless desktop app window on macOS and Windows, or a native Wayland Hub UI on Omarchy; on phones and tablets, adds a smooth local cursor, floating touch controls with one-handed hold-and-slide drag, OS-aware modifier keys (`⌘ ⌃ ⌥ ⇧` / `Ctrl Win Alt`), **`Maxxing`** / **`Data Saver`** stream modes, and drag-and-drop file transfer (**Downloads**, **Desktop**, **Clipboard**).
- **Virtual displays & remote unlock** - Creates native HiDPI virtual displays on headless Macs, offers a 1-click signed virtual display driver on Windows, supports Hyprland headless virtual displays (`--headless`) on Omarchy, and includes an optional local background helper so you can unlock the Lock Screen and answer UAC prompts remotely.

### `TailRTC` vs. Google `libwebrtc` Benchmark

Measured on Apple M3 Pro (`macOS 27.2`, `swift test -c release`, commit `55cca6c`) on a high-entropy modern desktop workload (`1440p120 HEVC`, `4K60 HEVC`, and impaired `1440p60`), driving both Google `libwebrtc` and `TailRTC` into the same black-box `libwebrtc` receiver through a seeded UDP network-impairment proxy (full details in [tailrtc/README.md](tailrtc/README.md)):

<div align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-tailrtc-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-tailrtc-light.svg" />
  <img src="docs/assets/bench-tailrtc-dark.svg" width="900" alt="TailRTC vs. Google libwebrtc Release benchmark on Apple M3 Pro: -87% 1440p120 HEVC steady p99 latency (11.7 vs 87.3 ms, 120.3 fps, 0 drops), -84% 4K60 HEVC full p99 (23.9 vs 151.2 ms, 60.0 fps, 0 drops), -92% congestion step p95 latency (126 vs 1,723 ms), 8.2x FPS under 3% loss + 80 ms RTT, and -96% binary footprint (0.49 MB vs 12.1 MiB)" />
</picture>
</div>

<details>
<summary>View exact TailRTC vs. libwebrtc benchmark numbers</summary>

| Workload (Apple M3 Pro, Release) | TailRTC | Google libwebrtc M158 | Delta |
| --- | ---: | ---: | ---: |
| 1440p120 HEVC · Steady p99 (120.3 fps, 0 vs 20 drops) | **11.7 ms** | 87.3 ms | **-87%** |
| 1440p120 HEVC · Full p99 (351/351 vs 341/361 decoded) | **33.4 ms** | 159.8 ms | **-79%** |
| 4K60 HEVC · Full p99 (60.0 fps, 0 vs 11 drops) | **23.9 ms** | 151.2 ms | **-84%** |
| 1440p60 Step 20→4→15 Mbps · p95 (139 vs 2,930 drops) | **126 ms** | 1,723 ms | **-92%** |
| 1440p60 H.264 Clean LAN (0 drops) | **60.0 fps** | 0.5 fps | **120×** |
| 1440p60 · 3% Loss + 80 ms RTT (0 queue drops) | **39.6 fps** | 4.8 fps | **8.2×** |
| 79.8 KiB DataChannel Ordered Delivery (SCTP) | **24.9 ms** | 27.0 ms | **-8%** |
| Binary Footprint (compressed signed `.dmg` vs uncompressed arm64 `WebRTC.framework`) | **0.49 MB** | 12.1 MiB | **-96%** |

</details>

### `TailHTTP` Benchmark (macOS, Windows & Linux)

All three hosts replace third-party HTTP libraries (`FlyingFox 0.27.1` on macOS, `cpp-httplib 0.20.1` on Windows, and `GNU libmicrohttpd 1.0.11` on Linux) with purpose-built RFC 9112 HTTP/1.1 servers (`TailHTTP`, zero external HTTP dependencies) verified against black-box contract tests:

<div align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-tailhttp-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/bench-tailhttp-light.svg" />
  <img src="docs/assets/bench-tailhttp-dark.svg" width="900" alt="TailHTTP 3-OS loopback benchmark: macOS vs FlyingFox 0.27.1 (1,901 MiB/s download, 4.25x faster chunked upload, -97% peak RAM), Windows vs cpp-httplib 0.20.1 (715 MiB/s download, 6.46x faster concurrent API, -89% peak RAM), and Linux vs GNU libmicrohttpd 1.0.11 (3,750 MiB/s download, 325.6k req/s 32-client keep-alive, -57% peak RAM, -90% binary size)" />
</picture>
</div>

<details>
<summary>View exact TailHTTP loopback benchmark numbers (macOS · Windows · Linux)</summary>

| Platform & Baseline | Metric | TailHTTP | Baseline | Delta |
| --- | --- | ---: | ---: | ---: |
| **macOS** (M3 Pro, vs. FlyingFox 0.27.1) | 256 MiB Download | **1,901 MiB/s** | 1,163 MiB/s | **1.63×** |
| **macOS** | 256 MiB Upload | **1,025 MiB/s** | 528 MiB/s | **1.94×** |
| **macOS** | 64 MiB Chunked Upload | **513 MiB/s** | 121 MiB/s | **4.25×** |
| **macOS** | 256 MiB Peak RAM | **8.3 MiB** | 267.8 MiB | **-97%** |
| **macOS** | Stripped Binary | **1.47 MiB** | 2.28 MiB | **-35%** |
| **Windows** (i9-14900K, vs. cpp-httplib 0.20.1) | 256 MiB Download | **715 MiB/s** | 388 MiB/s | **1.84×** |
| **Windows** | 256 MiB Upload | **697 MiB/s** | 568 MiB/s | **1.23×** |
| **Windows** | Concurrent API + 256 MiB | **10.2k req/s** | 1.57k req/s | **6.46×** |
| **Windows** | 256 MiB Peak RAM | **30.8 MiB** | 283.4 MiB | **-89%** |
| **Windows** | 32-Client Keep-Alive | **16.8k req/s** | 14.7k req/s | **+15%** |
| **Linux** (Ryzen 5 4600H, vs. libmicrohttpd 1.0.11) | 256 MiB Download | **3,750 MiB/s** | 3,281 MiB/s | **+14%** |
| **Linux** | 256 MiB Upload | **2,929 MiB/s** | 2,561 MiB/s | **+14%** |
| **Linux** | 64 MiB Chunked Upload | **2,189 MiB/s** | 1,791 MiB/s | **+22%** |
| **Linux** | Concurrent API + 256 MiB | **216.9k req/s** | 181.7k req/s | **+19%** |
| **Linux** | 32-Client Keep-Alive (p99 0.35 vs 0.43 ms) | **325.6k req/s** | 277.7k req/s | **+17%** |
| **Linux** | 256 MiB Peak RAM | **2.62 MiB** | 6.14 MiB | **-57%** |
| **Linux** | Stripped Binary | **26.4 KiB** | 260.2 KiB | **-90%** |

</details>

<br />

## CLI & AI Agents

macOS, Windows, and Omarchy ship a clean `tailremote` CLI with plain-text output for humans and AI agents (see [SKILL.md](SKILL.md)):

```sh
tailremote start                                           # Start host silently & print URL (Omarchy: tailremote up)
tailremote status                                          # URL, displays, permissions, active sessions & peers
tailremote wake <peer|mac>                                 # Wake a sleeping peer over LAN or Tailnet relay (macOS / Windows)
tailremote display add --width 1920 --height 1080 --hidpi  # Create a 2x HiDPI virtual display (macOS)
tailremote stop                                            # Stop host (Omarchy: systemctl --user stop tailremote-host.service)
```

<details>
<summary><b>Build from source &amp; development</b></summary>

<br />

```sh
# macOS (Swift 5.10+ / Xcode Command Line Tools)
./macos/install.sh
open ~/Applications/LanRemote.app

# Windows (CMake 3.24+ / Visual Studio 2022 Build Tools)
.\windows\build.ps1 -Architecture x64

# Omarchy / Arch Linux (CMake + Ninja + Wayland + PipeWire)
./tailrtc/scripts/build_mbedtls_min.sh
cmake -S linux -B linux/build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build linux/build
```

See **[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)** for Apple notarization (`macos/release.sh`), benchmark harness, and E2E test instructions.

</details>

<br />

## Philosophy

Broader Linux desktop support beyond Omarchy / Hyprland is next.

TailRemote is an **opinionated, open-source** (not open-contribution) project maintained clean-room, so external pull requests and suggested code patches or implementations are not needed or accepted (PRs are closed automatically). What genuinely helps is opening an [Issue](https://github.com/LewisOrton/tailremote/issues) with clear bug reports and reproduction steps, test cases, real-world diagnostics (including `tailremote status`), or feature and design directions.

<br />

## Star History

<div align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://tailremote.com/api/stars.svg?theme=dark" />
  <source media="(prefers-color-scheme: light)" srcset="https://tailremote.com/api/stars.svg?theme=light" />
  <img src="https://tailremote.com/api/stars.svg?theme=dark" width="900" alt="TailRemote GitHub Star History chart" />
</picture>
</div>

<br />

## Support

If TailRemote replaced a paid remote desktop subscription or saved you a headache, consider supporting ongoing development:

[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-Support%20TailRemote-FFDD00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=000000)](https://buymeacoffee.com/lewisorton)

---

<div align="center">

<sub>
Licensed under <a href="LICENSE">AGPL-3.0</a> · <a href="SECURITY.md">Security</a> · <a href="THIRD_PARTY_LICENSES.md">Third-Party Licenses</a><br />
Built by <a href="https://lewiso.com/about">Lewis Orton</a> · <a href="https://x.com/mumblinglewis">X (@mumblinglewis)</a> · <a href="https://buymeacoffee.com/lewisorton">Support</a>
</sub>

</div>

</details>
