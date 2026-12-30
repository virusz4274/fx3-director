#!/bin/zsh
# Builds "FX3 Director.app" in this folder. Run: zsh build.sh
set -e
cd "${0:A:h}"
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
    mkdir -p "$APP/Contents/Helpers"
    cp "$HELPER" "$APP/Contents/Helpers/StudioGPhoto.new"
    codesign --force -s - "$APP/Contents/Helpers/StudioGPhoto.new"
    mv -f "$APP/Contents/Helpers/StudioGPhoto.new" "$APP/Contents/Helpers/StudioGPhoto"
else
    rm -f "$APP/Contents/Helpers/StudioGPhoto"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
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
<key>NSLocalNetworkUsageDescription</key><string>Read and adjust WLED controllers you select on your local network.</string>
<key>NSBluetoothAlwaysUsageDescription</key><string>Find and connect to LEDLYD lights you select. Adjust brightness, white temperature and supported colours live.</string>
<key>NSCameraUsageDescription</key><string>Connect to your camera to read settings and show the live picture.</string>
<key>NSMicrophoneUsageDescription</key><string>Lets you talk to the director. Your voice is turned into text on this Mac and the sound is never saved.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Turns what you say to the director into text, on this Mac.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
codesign --force -s - "$APP"
echo "Built $APP"
