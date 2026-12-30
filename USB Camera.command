#!/bin/zsh
# Open only the USB Camera window, even when the studio or light panel is running.
set -e
cd "${0:A:h}"
app="$PWD/FX3 Director.app"
if [[ ! -x "$app/Contents/MacOS/FX3Director" || "Sources/FX3Director/TetherPanel.swift" -nt "$app/Contents/MacOS/FX3Director" ]]; then
    zsh ./build.sh
fi
open -n "$app" --args --fujifilm
