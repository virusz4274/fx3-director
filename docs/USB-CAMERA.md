# Fujifilm X-S20 over USB

The X-S20 shares the main viewer, settings, guides, prompter, looks and Director controls with the Sony FX3. The USB driver requires **X-S20 firmware 3.30**. A data cable is enough for preview, manual controls and recording to the card. These work without Wi-Fi, Bluetooth, the Fujifilm SDK, OBS or AI.

## Connect in movie standby

1. Set the dial to the movie icon. Under **Network/USB Setting**, choose **Connection Mode → USB Tether Shooting Auto** and **USB Power Supply/Comm Setting → Auto**. See [Fujifilm’s tethering guide](https://fujifilm-dsc.com/en/manual/x-s20/connections/tethere/).
2. Close other camera control apps. Connect one powered-off X-S20 to the Mac by USB. Turn it on, close the menus and leave recording stopped. This is movie standby.
3. Choose **Fujifilm X-S20** above the setup instructions or in the top-left camera menu. The app can select it automatically when it detects an X-S20 without a Sony. With both connected, Sony takes priority during discovery.
4. Click **Connect in standby**. If you already have an HDMI picture with the X-S20 selected, use the same button below the picture to keep that preview. Allow **Removable Volumes** if prompted. If the connection times out, finish the prompt and try again. Check **System Settings → Privacy & Security → Files & Folders → FX3 Director** if needed.
5. Compare the settings with the camera. The preview starts automatically when available. Use **Disconnect** before switching to another tethering app.

**Launch shortcut.** With FX3 Director closed, double-click [USB Camera.command](../USB%20Camera.command) or launch with `--fujifilm`. Both open the main workspace with Fujifilm selected, microphone off and automatic OBS connection skipped. Normal startup also leaves OBS and microphone listening off for all cameras. If the app is running, use its camera menu. **Try demo** simulates the camera, including the timer.

## Change settings

Use the exposure controls below the picture or open **Studio** in the inspector for all available settings. A down arrow marks an editable setting. **Selecting a value applies it immediately.** The app pauses USB preview, checks the current value and available choices, sends a change and reads the result back. Wait for confirmation before making another change. Disconnecting leaves the new settings on the camera.

Choose **White balance → Kelvin** below the picture. Open **White balance** again to set the temperature or switch back to another mode. **Studio** also lists the two settings separately. Hover over a locked control for guidance.

| X-S20 control | Hardware checks on firmware 3.30 |
|---|---|
| ISO, shutter, aperture, white balance, temperature | Changed, read back and restored on the camera |
| Compensation, exposure mode, film simulation, focus mode | Shown when supported. Changes still need hardware verification |
| Battery, remaining movie minutes | Read-only camera estimates when available |

A dash means the value is unknown. A control can be read-only because of the current mode, lens, camera lock or an unfamiliar list of choices. Change settings only in standby. After a failed change, check the body before trying again.

## Record and monitor

Check **Destination → Camera card** below the picture. This is the default for the X-S20, even with OBS connected. Click **Record to card**, check the body’s recording indicator and wait for **Camera recording** and the Camera timer in the app. Press **Stop camera** once and allow a few seconds for the timer to settle. The driver checks the camera’s elapsed timer. Play the clip back on the camera to verify the file, picture and sound.

**USB preview must pause for card recording.** The app stops it automatically before starting a take and resumes it after a confirmed stop if USB view is selected. The 640 × 480 preview and its displayed fps describe the viewing feed only. A hardware test with USB preview running caused communication errors and the first stop failed. Control recovered after reconnecting. Start and stop were verified using the camera timer with USB preview off.

**If the connection drops or a stop is uncertain, check the camera immediately.** Stop on the body if it is still recording. Confirm standby before reconnecting. Avoid repeated record commands or unplugging while the camera is writing.

Use **Record to card** in the app while using USB preview. Starting a take on the body bypasses the preview pause. If the preview buffer stays busy after a disconnect, close other tethering apps. Once the camera is in standby and its card light is off, restart it and connect again. The driver refuses to start a movie over an occupied preview buffer, including when HDMI view is selected.

- For continuous monitoring, choose your HDMI capture card in the toolbar’s **Monitor** menu before recording. USB remains connected for control. Test this combination before a shoot. Simultaneous HDMI monitoring and X-S20 card recording are unverified.
- For a Mac recording, open **Output → Connect and set up OBS**, then choose **Destination → OBS**. Check for **Record in OBS** and verify the scene and inputs in OBS itself. Neither the OBS timer nor the prompter confirms a camera recording.
- **Director → Run this shot** can send stills to the [selected AI provider](AI.md) for setup and review. USB-only X-S20 card takes skip the review because the preview pauses. Check the original on the card. See [privacy and automatic lighting advice](../README.md#your-privacy).

## Development

From the project root, prepare the dependencies and stage a full-feature build as described in the [build guide](../CONTRIBUTING.md#build-and-verify-a-change). Run the offline checks or open the simulated workspace; close any other app copy before opening the latter.

```sh
zsh ./build-studio.zsh
app="$PWD/.local/build/FX3 Director.app"
"$app/Contents/MacOS/FX3Director" --selftest
"$app/Contents/MacOS/FX3Director" --fujifilm --demo
```

See [how the camera drivers work](HOW-IT-WORKS.md#camera-connections) for session ownership, PTP safeguards and protocol references.
