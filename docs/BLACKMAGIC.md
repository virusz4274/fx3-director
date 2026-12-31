# Use Blackmagic Camera on a phone

Use a phone as the camera with a [phone-enabled build](#build-a-phone-enabled-mac-app). The full-feature staged build includes the Remote Camera modules from [CineRemote](https://github.com/jimmyvegas29/cineremote) and connects to Blackmagic Camera on the phone. Add OBS if you want a separate recording on the Mac.

## Connect

1. Join the same trusted Wi-Fi network on both devices. Open Blackmagic Camera on the phone, in standby. Disconnect other remote controllers.
2. Under **Settings → Remote Camera Control**, choose **Remote Camera** and **Control and Monitor**. Set a remote password. Keep the app in the foreground.
3. In FX3 Director, choose **Blackmagic Camera** from the camera menu and click **Connect phone…**. Allow Local Network access if macOS asks.
4. Select a nearby phone. If the list stays empty, choose **Enter IP address** and enter the phone’s local Wi-Fi IPv4 address without a port. Enter the Remote Camera password. Choose **Save & Connect** to remember this phone on this Mac or **Connect Once** to leave saved details unchanged.
5. Choose **Phone** as the recording destination. **Record on phone** starts a movie in Blackmagic Camera. Use **Stop phone** and verify the resulting video and sound on the phone. Selecting **OBS** uses the Mac recorder and its own inputs.

The connection uses Bonjour (`_bmd-cam-control._tcp`), Remote Camera signalling on TCP port 2222, and negotiated WebRTC connections for media and data. Leave the separate HTTP server on port 4444 off. Wi-Fi client isolation can prevent connections even with a manual IP.

## Reconnect a saved phone

After a drop, check the phone’s recording indicator first. Keep Blackmagic Camera open. Select **Blackmagic Camera** again if you restarted FX3 Director. Check the name and address on the monitor and click **Reconnect**. You can also use the camera menu. FX3 Director waits for your click, pairs at the saved address, checks the identifier returned by the phone and reads its current recording status before enabling controls.

- **Another phone** — While disconnected, open **Saved phones…** and choose **Reconnect** beside the phone you want. Use **Nearby phones** or **Enter IP address** to add another. The last successfully used saved phone comes first next time.
- **New address or password** — Choose **Saved phones… → Update details…**. Check the address, enter the current password and choose **Save & Connect**. The app won’t try the saved password at a newly discovered address. If the paired identifier differs, it closes the connection. Confirm you have the right phone before replacing an entry.
- **Failed setup or update** — **Retry** reopens the attempted address and name with an empty password field. A failed attempt leaves saved details intact. Rediscovering a saved phone keeps its existing name unless you enter a new one.
- **Different phone at a saved address** — If the app verifies that another phone answered, **Update phone details…** replaces one-click reconnect for that phone in this session. Check the original phone’s Wi-Fi address and enter its password. The saved entry changes only after a successful **Save & Connect**. A timeout or missing identifier alone leaves **Reconnect** available.
- **Two phones swapped addresses** — Update either phone first. After a verified save, the other entry keeps its name and password and shows **Update address**. Use **Update details…** to confirm its new address and password. If you use **Connect Once** with a different phone at a saved address, the app blocks reuse of that address for the original phone during this session only.
- **Uncertain recording status** — Check and stop the take on the phone if necessary. Reconnect to that same phone to refresh its status. Use **Update details…** if its address or password changed. Switching and forgetting are unavailable until the recording status is known.
- **Remove a phone** — When disconnected, choose **Saved phones… → Forget…** and confirm. This removes the phone and its password from app preferences. Your phone settings and movies stay intact.

After successful pairing and initial readings, **Save & Connect** stores the name, address, identifiers and Remote Camera password together in app preferences on this Mac. **The password is saved in plain text.** Anyone who can read those preferences can see it. Watch for the save confirmation. If the phone supplies no usable identifier, the session works once.

If a saved phone has a name and address but no saved password, enter the Remote Camera password once and choose **Save & Connect**.

## What to expect

- The Wi-Fi preview is silent. The Mac receives the negotiated stream, discards audio and scales the preview to at most 1280 pixels on its long side. Check the phone for the original framing, resolution, orientation and audio settings. Use **Disconnect** to end the session. Switching to HDMI suspends delivery to the viewer and can keep the remote stream connected.
- Available readings include ISO, aperture, shutter, white balance, focus, lens, recording format, battery and time remaining. ISO is the only editable setting. The menu offers Auto and supported steps within the current range when the phone grants control and is idle. Changes require a matching readback.
- Recording status comes from the phone. The timer shows the approximate time observed by the Mac. Joining an existing take can defer preview until the phone returns to standby. A preview already running can continue during a take.
- If a command fails or the picture freezes, **check recording on the phone first**. Stop there if necessary. Reconnect to the same phone to refresh its state. FX3 Director does not replay a failed recording command or copy the movie to the Mac.
- The password goes to one local helper through a private pipe. It stays out of process arguments and scene files. The usual [AI and privacy settings](../README.md) apply when you use the director with a live picture.

## Build a phone-enabled Mac app

Use a local Python environment. The lock was tested with Python 3.15 on Apple silicon. Review any existing environment before changing it. To prepare a new environment from the repository root with an installed compatible interpreter, run:

```zsh
python3.15 --version
python3.15 -m venv .local/blackmagic
.local/blackmagic/bin/python -m pip install --only-binary=:all: -r Helpers/Blackmagic/requirements-mac.lock
.local/blackmagic/bin/python -m pip check
.local/blackmagic/bin/python -I -B Helpers/Blackmagic/test_bridge.py
```

Installing the locked packages may require network access. If a reviewed wheelhouse is already available, an offline installation can use `--no-index --find-links .local/blackmagic/wheelhouse` with the same `pip install` command. Also prepare the other full-feature dependencies and follow the camera-update check in the [contribution guide](../CONTRIBUTING.md#build-and-verify-a-change), then build and optionally test the packaged helper. If the default candidate already exists, choose an unused alternate target as described there and set `app` to that path:

```zsh
zsh ./build-studio.zsh
# Set app to the candidate actually built, including any alternate name.
app="$PWD/.local/build/FX3 Director.app"
BLACKMAGIC_TEST_BUNDLE="$app" swift test --filter BlackmagicCameraTests
```

The bridge tests use synthetic frames, messages and passwords with disposable preferences. The optional bundle check runs a disconnected status request and closes the helper; it never initiates pairing. These checks do not qualify a physical phone or the staged app on hardware.

The build checks the installed package versions, copies the bridge, approved protocol files and licence into the signed staged app, and records the absolute path of `.local/blackmagic/bin/python`. Keep that environment in place. This is a local developer build: moving the checkout or using another Mac requires recreating the environment and rebuilding. The wrapper also includes the [libgphoto2 helper](GPHOTO.md) and the local Gemma runtime.

## Compatibility and credits

An earlier standalone-client report covered Remote Camera pairing, live preview, ISO and a short phone recording on a Galaxy S23 Ultra running Blackmagic Camera for Android 3.6.1.0001. That history does not verify the current staged bundle on hardware. The integrated UI has offline coverage. Check it on the intended phone before relying on it for a shoot. Other devices and app versions remain unverified.

The [pinned modules](../Helpers/Blackmagic/vendor/cineremote.json) and schemas come from [CineRemote](https://github.com/jimmyvegas29/cineremote/tree/v1.1.12/cineremote) by jimmyvegas29 and CineRemote contributors, under the [MIT licence](../Helpers/Blackmagic/vendor/cineremote/LICENSE). This is a community implementation. When updating camera support, follow the [camera dependency procedure](../tools/camera-updates/README.md) for CineRemote and [libgphoto2](https://github.com/gphoto/libgphoto2), refresh the affected helper, pins and [credits](../ACKNOWLEDGEMENTS.md), then rebuild and rerun the offline checks.
