#!/bin/zsh
# Builds "FX3 Director.app" in this folder. Run: zsh build.sh
set -e
cd "${0:A:h}"
if [[ -n "${STUDIO_GEMMA_MODELS:-}" && "$STUDIO_GEMMA_MODELS" != /* ]]; then
    echo "Set STUDIO_GEMMA_MODELS to an absolute model directory." >&2
    exit 1
fi
# Opt in with a local virtual environment. Never install packages at build time.
if [[ -n "${BLACKMAGIC_PYTHON:-}" ]]; then
    if [[ "$BLACKMAGIC_PYTHON" != /* || ! -x "$BLACKMAGIC_PYTHON" ]]; then
        echo "Set BLACKMAGIC_PYTHON to the absolute path of the prepared interpreter. See docs/BLACKMAGIC.md." >&2
        exit 1
    fi
    "$BLACKMAGIC_PYTHON" -I -B Helpers/Blackmagic/bridge.py --check
fi
# Some SwiftPM builds report the deployment target as the SDK. AppKit uses
# the linked SDK to select system styling, independently of the minimum OS.
sdk="$(xcrun --sdk macosx --show-sdk-version)"
swift build -c release --sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$sdk"
APP="FX3 Director.app"
# This variant uses an existing local libgphoto2 installation and its modules.
# Build before touching the current app so missing dependencies leave it usable.
if [[ "${WITH_GPHOTO:-0}" == 1 ]]; then
    if ! command -v pkg-config >/dev/null || ! pkg-config --exists libgphoto2; then
        echo "The optional camera helper requires pkg-config and libgphoto2. See docs/GPHOTO.md." >&2
        exit 1
    fi
    swift build --package-path Helpers/GPhoto -c release
    HELPER="$(swift build --package-path Helpers/GPhoto -c release --show-bin-path)/StudioGPhoto"
    "$HELPER" --version
fi
# This optional local build uses the reviewed ARM64 llama.cpp installation.
# The model files are downloaded on request and always live outside the app.
if [[ "${WITH_GEMMA:-0}" == 1 ]]; then
    /usr/bin/python3 -B Helpers/Gemma/package.py "$APP"
elif [[ -f "$APP/Contents/Helpers/StudioGemma" ]]; then
    /usr/bin/python3 -B Helpers/Gemma/package.py --remove "$APP"
fi
if [[ "${WITH_GPHOTO:-0}" == 1 ]]; then
    mkdir -p "$APP/Contents/Helpers"
    cp "$HELPER" "$APP/Contents/Helpers/StudioGPhoto.new"
    codesign --force -s - "$APP/Contents/Helpers/StudioGPhoto.new"
    mv -f "$APP/Contents/Helpers/StudioGPhoto.new" "$APP/Contents/Helpers/StudioGPhoto"
else
    rm -f "$APP/Contents/Helpers/StudioGPhoto"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
# Preserve an already running client's executable while replacing the bundle.
cp .build/release/StudioMCP "$APP/Contents/Helpers/StudioMCP.new"
codesign --force -s - "$APP/Contents/Helpers/StudioMCP.new"
mv -f "$APP/Contents/Helpers/StudioMCP.new" "$APP/Contents/Helpers/StudioMCP"
"$APP/Contents/Helpers/StudioMCP" --version
cp Credits.html LICENSE ACKNOWLEDGEMENTS.md "$APP/Contents/Resources/"
# Include the installed library's own notice when supplied by its package.
notice="$APP/Contents/Resources/libgphoto2-COPYING"
copying=""
if [[ "${WITH_GPHOTO:-0}" == 1 ]]; then
    copying="$(pkg-config --variable=prefix libgphoto2)/share/doc/libgphoto2/COPYING"
fi
if [[ -f "$copying" ]]; then
    cp "$copying" "$notice"
else
    rm -f "$notice"
fi
# Keep any running instance mapped to its original executable.
cp .build/release/FX3Director "$APP/Contents/MacOS/FX3Director.new"
mv -f "$APP/Contents/MacOS/FX3Director.new" "$APP/Contents/MacOS/FX3Director"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>FX3Director</string>
<key>CFBundleIdentifier</key><string>com.saadsells.fx3director</string>
<key>CFBundleName</key><string>FX3 Director</string>
<key>NSHumanReadableCopyright</key><string>Copyright © 2026 Saad Sells</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSLocalNetworkUsageDescription</key><string>Show your prompter in a local browser when you choose Browser, and read and adjust WLED controllers you select.</string>
<key>NSBluetoothAlwaysUsageDescription</key><string>Find and connect to LEDLYD lights you select. Adjust brightness, white temperature and supported colours live.</string>
<key>NSCameraUsageDescription</key><string>Connect to your camera to read settings and show the live picture.</string>
<key>NSMicrophoneUsageDescription</key><string>Test your prompter microphone, follow your voice while reading or talk to the Director. Audio is processed on this Mac.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Follow your script as you speak or recognise Director commands on this Mac.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
if [[ -n "${STUDIO_GEMMA_MODELS:-}" ]]; then
    plutil -insert StudioGemmaModels -string "$STUDIO_GEMMA_MODELS" "$APP/Contents/Info.plist"
fi
# Start with a clean resource directory when switching variants or versions.
phone="$APP/Contents/Resources/Blackmagic"
rm -rf "$phone"
if [[ -n "${BLACKMAGIC_PYTHON:-}" ]]; then
    src="Helpers/Blackmagic"
    mkdir -p "$phone/vendor/cineremote/proto"
    cp "$src"/{bridge.py,requirements-mac.lock} "$phone/"
    cp "$src/vendor/cineremote.json" "$phone/vendor/"
    cp "$src/vendor/cineremote"/{LICENSE,__init__.py,proto_msgs.py,rtc_compat.py,session.py,signaling.py} "$phone/vendor/cineremote/"
    cp "$src/vendor/cineremote/proto"/{camera_control.proto,common.proto,main_messages.proto,media_sync.proto,settings.proto,schema.pb} "$phone/vendor/cineremote/proto/"
    plist="$APP/Contents/Info.plist"
    plutil -insert StudioBlackmagicPython -string "$BLACKMAGIC_PYTHON" "$plist"
    plutil -insert NSBonjourServices -json '["_bmd-cam-control._tcp"]' "$plist"
    plutil -replace NSLocalNetworkUsageDescription -string "Show the prompter in a local browser when selected, connect to Blackmagic Camera phones and adjust WLED controllers." "$plist"
fi
codesign --force -s - "$APP"
echo "Built $APP"
