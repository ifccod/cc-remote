#!/usr/bin/env bash
# Usage: test_gnome.sh <test_gnome binary> [more test commands...]
# Starts its own D-Bus, PipeWire and headless GNOME Shell; the real desktop is not touched.
set -euo pipefail
if [[ -z ${CC_GNOME_INNER:-} ]]; then
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    mkdir -m 700 "$work/run"
    env -u WAYLAND_DISPLAY -u DISPLAY CC_GNOME_INNER=1 HOME="$work" XDG_RUNTIME_DIR="$work/run" \
        XDG_CONFIG_HOME="$work/config" XDG_CURRENT_DESKTOP=GNOME GSETTINGS_BACKEND=memory \
        LIBGL_ALWAYS_SOFTWARE=1 NO_AT_BRIDGE=1 dbus-run-session -- "$0" "$@"
    exit
fi
trap 'kill $(jobs -p) 2>/dev/null; wait' EXIT
# PipeWire loads and unloads its own plugins, which ASan builds report as leaks.
printf 'leak:pw_context_new\nleak:libspa-support\nleak:pw_context_connect\n' >"$HOME/lsan"
export LSAN_OPTIONS="suppressions=$HOME/lsan:print_suppressions=0"
export WAYLAND_DISPLAY=cc-gnome-test
export DBUS_SYSTEM_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS # the shell needs one, but not the real one
pipewire >"$HOME/pipewire.log" 2>&1 &
sleep 0.5
wireplumber >"$HOME/wireplumber.log" 2>&1 &
gnome-shell --headless --no-x11 --wayland-display="$WAYLAND_DISPLAY" \
    --virtual-monitor 1280x720 --virtual-monitor 1920x1080 >"$HOME/shell.log" 2>&1 &
owned() { gdbus call --session -d org.freedesktop.DBus -o /org/freedesktop/DBus \
    -m org.freedesktop.DBus.NameHasOwner "$1" 2>/dev/null | grep -q true; }
for _ in $(seq 60); do owned org.gnome.Mutter.RemoteDesktop && owned org.gnome.Shell && break; sleep 0.5; done
owned org.gnome.Mutter.RemoteDesktop || { tail -40 "$HOME/shell.log"; exit 1; }
: >"$HOME/window.log"
python3 "$(dirname "$0")/test_gnome_window.py" "$HOME/window.log" >"$HOME/window.err" 2>&1 &
sleep 3
# The shell starts in its overview, which would swallow the input.
gdbus call --session -d org.gnome.Shell -o /org/gnome/Shell -m org.freedesktop.DBus.Properties.Set \
    org.gnome.Shell OverviewActive '<false>' >/dev/null
sleep 1
"$@" "$HOME/window.log" || { code=$?; for f in window.log window.err shell.log; do echo "--- $f"; tail -n 25 "$HOME/$f"; done; exit $code; }
