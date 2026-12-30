#!/bin/zsh
# Builds "FX3 Director.app" in this folder. Run: zsh build.sh
set -e
cd "${0:A:h}"
swift build -c release
APP="FX3 Director.app"
mkdir -p "$APP/Contents/MacOS"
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
