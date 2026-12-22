# CC 远程控制端（Windows / Linux）

输入主机地址和口令，或粘贴 Tailscale 链接，显示远端画面并发送键鼠。剪贴板、声音、多窗口和设备配对还没有。

- 局域网：`http://IP:7444` 加六位口令，或主机复制的完整链接。这种连接是明文 HTTP，配对功能完成前无法核实主机身份，界面会提示。
- Tailscale：`https://主机名.ts.net:7443`，不用口令，总是校验证书。
- 鼠标移到窗口顶边会出现工具条，可以全屏或断开。口令不保存、不写日志。

## 编译

Linux（Ubuntu 24.04 以上）：

```sh
sudo apt install build-essential cmake ninja-build pkg-config libssl-dev libcurl4-openssl-dev libavcodec-dev \
  libwayland-dev libxkbcommon-dev wayland-protocols libegl-dev libgles-dev libdrm-dev libgbm-dev libdecor-0-dev libdbus-1-dev \
  libx11-dev libxext-dev libxcursor-dev libxi-dev libxrandr-dev libxfixes-dev libxss-dev libxtst-dev
cmake -S viewer-desktop -B build-viewer -G Ninja
cmake --build build-viewer
ctest --test-dir build-viewer --output-on-failure
```

Windows x64 在 Linux 上交叉编译，工具链见 `build-win.sh` 开头：

```sh
bash viewer-desktop/build-win.sh build-viewer-win
```

第三方源码固定了版本和 SHA-256，见 `CMakeLists.txt` 和 `build-win.sh`；FFmpeg 的编译参数在 `cmake/ffmpeg-win.sh`。

## 测试

- `unit`：地址解析、排队规则、主机签名校验、响应解析，以及键鼠报文与 Mac 版逐字节一致（标准答案由 `tests/input-golden.swift` 生成）。
- `loopback`：模拟主机加 UDP 代理，核对每帧图案、键鼠、错误口令、3% 丢包、断网恢复、断线和重连。只用软件解码，不开窗口。
