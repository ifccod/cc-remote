#!/usr/bin/env bash
# Usage: build-deb.sh <cmake build dir> <version> <output dir>
# Packages an already built Release host for the Ubuntu release this runs on.
# Needs dpkg-dev, python3, and ESBUILD_PATH/ESBUILD_VERSION like the Arch package.
set -euo pipefail
build=$(realpath "$1"); version=$2; mkdir -p "$3"; out=$(realpath "$3")
debver=${version/-/"~"} # a pre-release sorts before its release
root=$(realpath "$(dirname "$0")/../../..")
. /etc/os-release
arch=$(dpkg --print-architecture)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pkg=$work/pkg; share=$pkg/usr/share

install -Dm755 -s "$build/tailremote" "$pkg/usr/bin/tailremote"
install -Dm644 "$root/linux/packaging/tailremote.desktop" "$share/applications/tailremote.desktop"
install -Dm644 "$root/linux/packaging/tailremote-host.service" "$pkg/usr/lib/systemd/user/tailremote-host.service"
sed -i -e 's/^Description=.*/Description=CC Remote host/' -e 's/^WantedBy=.*/WantedBy=graphical-session.target/' \
    "$pkg/usr/lib/systemd/user/tailremote-host.service"
install -d "$share/tailremote/web" "$share/icons/hicolor/scalable/apps" "$share/icons/hicolor/180x180/apps" "$share/doc/tailremote"
cp -r "$root/web/." "$share/tailremote/web/"
python3 "$root/scripts/minify-web.py" "$share/tailremote/web"
ln -s /usr/share/tailremote/web/icon.svg "$share/icons/hicolor/scalable/apps/tailremote.svg"
ln -s /usr/share/tailremote/web/icon-180.png "$share/icons/hicolor/180x180/apps/tailremote.png"
cp "$root/LICENSE" "$share/doc/tailremote/copyright"
cp "$root/THIRD_PARTY_LICENSES.md" "$share/doc/tailremote/"
chmod -R u=rwX,go=rX "$pkg"

# Linked libraries come from the binary; the rest are loaded at run time.
mkdir "$work/debian"; : >"$work/debian/control"
libs=$(cd "$work" && dpkg-shlibdeps -O "$pkg/usr/bin/tailremote" | sed -n 's/^shlibs:Depends=//p')
[[ -n $libs ]]
mkdir "$pkg/DEBIAN"
cat >"$pkg/DEBIAN/control" <<CONTROL
Package: tailremote
Version: $debver~ubuntu$VERSION_ID
Architecture: $arch
Maintainer: ifccod <ifccod@users.noreply.github.com>
Section: net
Priority: optional
Homepage: https://github.com/ifccod/cc-remote
Installed-Size: $(du -sk "$pkg/usr" | cut -f1)
Depends: $libs, curl, libcurl4t64 | libcurl4, libxkbcommon0, libcairo2, libpangocairo-1.0-0, libwayland-cursor0, pipewire
Recommends: libva2, libva-drm2, libgbm1, wireplumber, wl-clipboard, libnotify-bin, zenity
Suggests: tailscale
Description: CC Remote desktop host
 Shares this desktop with your other devices over Tailscale or the local
 network. Supports GNOME on Wayland as well as Hyprland and wlroots.
CONTROL
cat >"$pkg/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e
if [ "$1" = configure ] && [ -z "$2" ] && command -v systemctl >/dev/null; then
    systemctl --global enable tailremote-host.service >/dev/null 2>&1 || true
    echo "CC Remote starts with your next login. To start it now, run without sudo:"
    echo "  systemctl --user daemon-reload && systemctl --user start tailremote-host.service"
fi
POSTINST
cat >"$pkg/DEBIAN/postrm" <<'POSTRM'
#!/bin/sh
set -e
if [ "$1" = purge ] && command -v systemctl >/dev/null; then
    systemctl --global disable tailremote-host.service >/dev/null 2>&1 || true
fi
POSTRM
chmod 755 "$pkg/DEBIAN/postinst" "$pkg/DEBIAN/postrm"
dpkg-deb --root-owner-group -Zxz --build "$pkg" "$out/tailremote_$version-ubuntu${VERSION_ID}_$arch.deb"
