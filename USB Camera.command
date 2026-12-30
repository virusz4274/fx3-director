#!/bin/zsh
# Open the main workspace with Fujifilm selected. Reuse an existing studio.
set -e
cd "${0:A:h}"
app="$PWD/FX3 Director.app"
if [[ ! -x "$app/Contents/MacOS/FX3Director" || "Sources/FX3Director/TetherPanel.swift" -nt "$app/Contents/MacOS/FX3Director" ]]; then
    zsh ./build.sh
fi
open "$app" --args --fujifilm
