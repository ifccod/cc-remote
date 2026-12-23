#!/bin/bash
# 把编译好的 Linux 控制端打成当前 Ubuntu 版本的 .deb，需要 dpkg-dev。
# 用法：build-deb.sh <cmake 构建目录> <输出目录>
set -euo pipefail
build=$(realpath "$1"); mkdir -p "$2"; out=$(realpath "$2")
root=$(realpath "$(dirname "$0")/..")
. /etc/os-release
arch=$(dpkg --print-architecture)
version=$(sed -n 's/^CC_VERSION:STRING=//p' "$build/CMakeCache.txt")
[[ -n $version ]]
debver=${version/-/"~"} # 测试版要排在正式版之前
id=com.ifccod.ccremote.viewer # 与 SDL_SetAppMetadata 一致，桌面才能把窗口和图标对上
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pkg=$work/pkg; share=$pkg/usr/share; doc=$share/doc/cc-remote-viewer

install -Dm755 -s "$build/cc-remote-viewer" "$pkg/usr/bin/cc-remote-viewer"
install -Dm644 "$root/web/icon.svg" "$share/icons/hicolor/scalable/apps/$id.svg"
install -Dm644 /dev/stdin "$share/applications/$id.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=CC Remote Viewer
Name[zh_CN]=CC 远程控制端
Comment=Control another computer running CC Remote
Comment[zh_CN]=控制另一台装有 CC 远程的电脑
Exec=/usr/bin/cc-remote-viewer
Icon=$id
Terminal=false
Categories=Network;RemoteAccess;
DESKTOP
install -Dm644 "$root/LICENSE" "$doc/copyright"
install -Dm644 "$root/THIRD_PARTY_LICENSES.md" "$doc/THIRD_PARTY_LICENSES.md"
install -Dm644 "$build/_deps/sdl3-src/LICENSE.txt" "$doc/licenses/SDL3.txt"
install -Dm644 "$build/_deps/imgui-src/LICENSE.txt" "$doc/licenses/Dear-ImGui.txt"
# json.hpp 单文件里没有许可证全文，正文与 Dear ImGui 的 MIT 相同，只有版权行不同。
sed 's/^Copyright (c).*/Copyright (c) 2013-2025 Niels Lohmann/' "$doc/licenses/Dear-ImGui.txt" >"$doc/licenses/nlohmann-json.txt"
chmod -R u=rwX,go=rX "$pkg"

# 直接链接的库从程序里读；SDL 运行时才加载的库和中文字体要手写。
mkdir "$work/debian"; : >"$work/debian/control"
libs=$(cd "$work" && dpkg-shlibdeps -O "$pkg/usr/bin/cc-remote-viewer" | sed -n 's/^shlibs:Depends=//p')
[[ -n $libs ]]
mkdir "$pkg/DEBIAN"
cat >"$pkg/DEBIAN/control" <<CONTROL
Package: cc-remote-viewer
Version: $debver~ubuntu$VERSION_ID
Architecture: $arch
Maintainer: ifccod <ifccod@users.noreply.github.com>
Section: net
Priority: optional
Homepage: https://github.com/ifccod/cc-remote
Installed-Size: $(du -sk "$pkg/usr" | cut -f1)
Depends: $libs, libwayland-client0, libwayland-cursor0, libwayland-egl1, libxkbcommon0, libdecor-0-0, libegl1, libgles2, libx11-6, libxext6, libxcursor1, libxi6, libxfixes3, libxrandr2, libxss1, libpulse0, fontconfig, fonts-noto-cjk | fonts-wqy-microhei | fonts-wqy-zenhei
Description: CC Remote viewer
 Shows and controls another computer running CC Remote, over the local network
 or Tailscale. The interface is in Chinese.
CONTROL
dpkg-deb --root-owner-group -Zxz --build "$pkg" "$out/cc-remote-viewer_$version-ubuntu${VERSION_ID}_$arch.deb"
