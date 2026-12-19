#!/bin/bash
set -eu
cd "$(dirname "$0")"
./build.sh
app="$HOME/Applications/LanRemote.app"
mkdir -p "$HOME/Applications"
if [[ -e "$app" ]] && [[ "$(defaults read "$app/Contents/Info" CFBundleIdentifier)" != com.ifccod.lanremote ]]; then
    echo "Another app occupies $app." >&2
    exit 1
fi
rsync -a --delete .build/LanRemote.app/ "$app/"
codesign --verify --deep --strict "$app"

cli_target="$app/Contents/MacOS/LanRemote"
if [[ -d /opt/homebrew/bin && -w /opt/homebrew/bin ]]; then
    ln -sf "$cli_target" /opt/homebrew/bin/lanremote
    printf 'Installed %s (CLI: /opt/homebrew/bin/lanremote)\n' "$app"
else
    mkdir -p "$HOME/.local/bin"
    ln -sf "$cli_target" "$HOME/.local/bin/lanremote"
    printf 'Installed %s (CLI: %s/.local/bin/lanremote)\n' "$app" "$HOME"
fi
