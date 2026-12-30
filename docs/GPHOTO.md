# Experimental libgphoto2 provider

The native build works independently of [libgphoto2](https://github.com/gphoto/libgphoto2). An optional Mac build can read selected settings from an additional USB camera. No additional model has been qualified on hardware in this project.

**Scope.** The helper reads ISO, aperture, shutter and white balance when it finds an unambiguous text, radio or menu widget with a recognised name. Individual values depend on the camera, firmware and operating mode. It has no API for setting changes, triggers, movie status, USB preview, file transfer or deletion. HDMI monitoring is separate. Keep the Sony FX3 and Fujifilm X-S20 on their native drivers.

**Opening is an explicit action.** Initialising a [PTP driver](https://github.com/gphoto/libgphoto2/blob/v2.5.34/camlibs/ptp2/library.c) can change how the camera operates even when the client only reads settings. Use only with an idle test camera and permission for that test. Keep other camera clients closed. If the camera is busy, leave existing owners and system services alone.

## Local development build

Use a Mac with a compatible libgphoto2 installation, its camera and port modules, and pkg-config. The [separate Swift package](../Helpers/GPhoto/Package.swift) uses the installed C library. The public headers of [version 2.5.34](https://github.com/gphoto/libgphoto2/releases/tag/v2.5.34) are the initial compile reference. Check which version is active before building from the repository root.

```zsh
command -v swift zsh pkg-config
swift --version
pkg-config --modversion libgphoto2
WITH_GPHOTO=1 zsh ./build.sh
"./FX3 Director.app/Contents/Helpers/StudioGPhoto" --version
```

The helper's version command reads library metadata without opening a camera. The regular `zsh ./build.sh` restores the native-only bundle. The optional variant depends on the local installation and modules. Before redistributing, resolve the [module and library paths](https://github.com/gphoto/libgphoto2/blob/v2.5.34/README.packaging), review the [license and notices](https://github.com/gphoto/libgphoto2/blob/v2.5.34/COPYING) and dependency terms, sign nested code and test on a clean Mac.

When updating the helper, compare the installed version with the [latest stable libgphoto2 release](https://github.com/gphoto/libgphoto2/releases/latest). Review USB and PTP changes, rebuild the helper with the updated library and modules, and compare its version output with `pkg-config`. Repeat the offline provider tests below. Keep the [gPhoto credits](../ACKNOWLEDGEMENTS.md) and library notices with the build.

## Select one camera

Add the following keys to your private `~/Library/Application Support/FX3 Director/rig.json`, preserving the existing settings. Replace the examples with the exact model and current address returned by your libgphoto2 installation. An address can change after reconnecting. Leave only one camera of that model connected.

```json
{
  "gphotoModel": "Example camera model",
  "gphotoPort": "usb:001,002"
}
```

Relaunch and select the gPhoto entry from the camera menu. It appears only with the helper and a valid model and USB address. Choose **Connect in standby** when ready. The app reserves USB ownership before launching its helper. It reads a fresh configuration roughly every three seconds until disconnected. Missing, mismatched and duplicate candidates fail closed. A foreign session, malformed response or timeout invalidates that connection. Verify the camera and address before reconnecting.

## Verify without a camera

Run `swift test --filter CameraProviderTests` from the repository root for simulated replies, stale session rejection, duplicate fields and the read-only contract. The app and offline tests never need this helper installed. For a new hardware qualification, record the model, firmware, USB mode, library version, settings before and after, and successful close and immediate reopen. Qualify each future operation independently. A settings read cannot establish movie control or recording.
