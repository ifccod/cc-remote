#!/usr/bin/env bash
# Requires sway with its headless backend. No host compositor socket is reused.
set -euo pipefail
test -x "$1"
work=$(mktemp -d)
cleanup() {
    if [[ -n ${sway_pid:-} ]]; then
        kill "$sway_pid" 2>/dev/null || true
        wait "$sway_pid" || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT
unset DISPLAY WAYLAND_DISPLAY WAYLAND_SOCKET SWAYSOCK HYPRLAND_INSTANCE_SIGNATURE
export XDG_RUNTIME_DIR="$work" HOME="$work" XDG_CURRENT_DESKTOP=sway
export WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=2 WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1
cat > "$work/sway.conf" <<'CONF'
xwayland disable
output HEADLESS-1 mode 1280x720@60Hz pos 0 0
output HEADLESS-2 mode 960x540@60Hz pos 1280 0
output * bg #182537 solid_color
seat seat0 hide_cursor 1
CONF
sway -c "$work/sway.conf" >"$work/sway.log" 2>&1 </dev/null &
sway_pid=$!
for _ in {1..80}; do
    for sock in "$work"/wayland-*; do
        [[ -S "$sock" ]] && export WAYLAND_DISPLAY="${sock##*/}"
    done
    for ipc in "$work"/sway-ipc*.sock; do
        [[ -S "$ipc" ]] && export SWAYSOCK="$ipc"
    done
    [[ -n ${WAYLAND_DISPLAY:-} && -n ${SWAYSOCK:-} ]] && break
    kill -0 "$sway_pid"
    sleep 0.05
done
[[ -n ${WAYLAND_DISPLAY:-} && -n ${SWAYSOCK:-} ]]
coproc CAPTURE { timeout 15 "$1"; }
pid=$CAPTURE_PID
# Keep our own descriptors even if bash reaps a fast child before the read.
exec {from_capture}<&"${CAPTURE[0]}" {to_capture}>&"${CAPTURE[1]}"
read -r -t 8 result <&"$from_capture"
[[ "$result" == ready ]]
swaymsg -s "$SWAYSOCK" 'output HEADLESS-2 disable' >/dev/null
printf X >&"$to_capture"
read -r -t 6 result <&"$from_capture"
exec {from_capture}<&- {to_capture}>&-
wait "$pid"
echo "$result"
