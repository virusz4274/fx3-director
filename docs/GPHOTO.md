# Experimental libgphoto2 provider

The native camera providers work independently of [libgphoto2](https://github.com/gphoto/libgphoto2). The full-feature staged build includes an experimental helper that can read selected settings from an additional USB camera. No additional model has been qualified on hardware in this project.

**Scope.** The helper reads ISO, aperture, shutter and white balance when it finds an unambiguous text, radio or menu widget with a recognised name. Individual values depend on the camera, firmware and operating mode. It has no API for setting changes, triggers, movie status, USB preview, file transfer or deletion. HDMI monitoring is separate. Keep the Sony FX3 and Fujifilm X-S20 on their native drivers.

**Opening is an explicit action.** Initialising a [PTP driver](https://github.com/gphoto/libgphoto2/blob/v2.5.34/camlibs/ptp2/library.c) can change how the camera operates even when the client only reads settings. Use only with an idle test camera and permission for that test. Keep other camera clients closed. If the camera is busy, leave existing owners and system services alone.

## Local development build

The [separate Swift package](../Helpers/GPhoto/Package.swift) uses a local C library, its camera and port modules, and pkg-config. Prepare the pinned project-local installation at `.local/gphoto` using the [gPhoto build procedure](../tools/gphoto/README.md); [version 2.5.34](https://github.com/gphoto/libgphoto2/releases/tag/v2.5.34) is the initial compile reference. The current gPhoto recipe requires Apple silicon macOS and a canonical checkout path without whitespace. Prepare the other full-feature dependencies and follow the camera-update check in the [contribution guide](../CONTRIBUTING.md#build-and-verify-a-change), then build from the repository root. If the default candidate already exists, choose an unused alternate target as described there and set `app` to that path:

```zsh
zsh ./build-studio.zsh
# Set app to the candidate actually built, including any alternate name.
app="$PWD/.local/build/FX3 Director.app"
"$app/Contents/Helpers/StudioGPhoto" --version
```

The helper's version command reads library metadata without opening a camera. This local candidate depends on `.local/gphoto` at its absolute path, including its modules; moving the checkout requires rebuilding the installation and app. It is not a redistributable bundle. Before redistributing, resolve the [module and library paths](https://github.com/gphoto/libgphoto2/blob/v2.5.34/README.packaging), review the [library licence](https://github.com/gphoto/libgphoto2/blob/v2.5.34/COPYING), each camera and port module's notices, dependency terms and source obligations, sign nested code and test on a clean Mac. Module terms can differ from the library licence: the standard set includes `dimagev`, whose source headers specify GPL-2-or-later, and libgphoto2_port includes a Library GPL v2 notice.

When updating the helper, follow the [camera dependency procedure](../tools/camera-updates/README.md) for both CineRemote and libgphoto2. Review USB and PTP changes, rebuild the helper with the updated library and modules, and compare its version output with the project-local installation. Repeat the offline provider tests below. Preserve the [gPhoto credits](../ACKNOWLEDGEMENTS.md), library and dependency notices, and required sources; review distribution obligations independently.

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

Run `swift test --filter CameraProviderTests` from the repository root for simulated replies, stale session rejection, duplicate fields and the read-only contract. These source-level tests and the native camera providers work without the helper; the full-feature staged build needs the prepared installation. To verify that installation and require all cached source archives, run:

```zsh
zsh tools/gphoto/verify.zsh --require-archives
```

The verifier compiles a temporary module probe but does not enumerate ports or open cameras. See the [gPhoto build procedure](../tools/gphoto/README.md) for its checks and archive requirements. For a new hardware qualification, obtain authorisation and record the model, firmware, USB mode, library version, settings before and after, and successful close and immediate reopen. Qualify each future operation independently. A settings read cannot establish movie control or recording.
