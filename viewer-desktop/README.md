# CC 远程控制端（Windows / Linux）

输入主机地址和口令，或粘贴 Tailscale 链接，显示远端画面、播放主机声音、发送键鼠并同步剪贴板文本。多窗口还没有。

- 局域网：`http://IP:7444` 加六位口令，或主机复制的完整链接。这种连接是明文 HTTP，没记住时无法核实主机身份，界面会提示。
- Tailscale：`https://主机名.ts.net:7443`，不用口令，总是校验证书。
- 鼠标移到窗口顶边会出现工具条，可以静音、全屏或断开；主机有多块屏幕时，在这里切换。主机上刚打开的窗口只在另一块屏幕时，画面会自动跟过去（目前只有 Mac 主机会通知）。口令不保存、不写日志。
- 连过的主机列在连接窗口里，点一下就连；没记住的会先要口令。这份列表和界面选项存在与配对记录同一目录的 `settings.json`，不含口令。
- 断线后自动重连，最多 5 分钟，可以随时取消。只对已记住或用 HTTPS 的主机这样做：没记住时无法核实对方身份，换了网络后同一地址可能是别人的设备。
- 光标由本机显示，形状跟随主机，移动没有画面延迟；主机只能把光标画进画面时，本机光标自动隐藏。
- 剪贴板：窗口得到焦点时把本机新复制的文本交给主机，失去焦点或在远端按下复制时取回主机的新文本，最多 2 MB。密码管理器标记的内容不会同步。局域网直连是明文 HTTP，剪贴板文本也是明文传输，不需要时可在连接前关掉。
- 自动记住：用口令连上一次，主机就记住这台电脑，以后不用口令；走 Tailscale、两边是同一个账号时，连口令也不用输。之后的请求都带签名，并核对主机对协商内容的签名，不符就断开。旧版主机不支持时，在工具条点“记住这台电脑”，与主机核对 6 位数字。协议见 `docs/cc-remote-pairing.md`。
- 主机移除了这台电脑后，会停下来等用户重新输口令；走 Tailscale 仍能连，但不会自动记回来。主机换了身份时先停下，由用户决定是否忘记旧记录。
- 配对私钥只存本机：Windows 在 `%LOCALAPPDATA%\CC Remote Viewer\pairings.dat`，用 DPAPI 加密；Linux 在 `~/.config/cc-remote-viewer/pairings.json`，权限 0600。

## 编译

Linux（Ubuntu 24.04 以上）：

```sh
sudo apt install build-essential cmake ninja-build pkg-config libssl-dev libcurl4-openssl-dev libavcodec-dev \
  libwayland-dev libxkbcommon-dev wayland-protocols libegl-dev libgles-dev libdrm-dev libgbm-dev libdecor-0-dev libdbus-1-dev \
  libx11-dev libxext-dev libxcursor-dev libxi-dev libxrandr-dev libxfixes-dev libxss-dev libxtst-dev libpulse-dev libasound2-dev
cmake -S viewer-desktop -B build-viewer -G Ninja
cmake --build build-viewer
ctest --test-dir build-viewer --output-on-failure
viewer-desktop/build-deb.sh build-viewer dist   # 可选，打成当前 Ubuntu 版本的 .deb
```

Windows x64 在 Linux 上交叉编译，工具链见 `build-win.sh` 开头：

```sh
bash viewer-desktop/build-win.sh build-viewer-win
```

第三方源码固定了版本和 SHA-256，见 `CMakeLists.txt` 和 `build-win.sh`；FFmpeg 的编译参数在 `cmake/ffmpeg-win.sh`。

## 测试

- `unit`：地址解析、画面和声音的排队规则、剪贴板同步规则、最近主机、响应解析，以及键鼠报文与 Mac 版逐字节一致（标准答案由 `tests/input-golden.swift` 生成）。
- `loopback`：模拟主机加 UDP 代理，核对每帧图案、左右声道音高、键鼠、剪贴板、错误口令、配对、自动记住、冒充和移除、3% 丢包、断网恢复、断线和重连。只用软件解码，不开窗口。
