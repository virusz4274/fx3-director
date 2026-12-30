# USB Camera

The USB Camera window supports the Fujifilm X-S20 with firmware 3.30. It uses macOS ImageCaptureCore and PTP over USB. A data cable is enough. There is no extra SDK, package or Wi-Fi setup.

1. Set the dial to the movie icon. Under **Network/USB Setting**, select **Connection Mode → USB Tether Shooting Auto** and **USB Power Supply/Comm Setting → Auto**. [Fujifilm tethering guide](https://fujifilm-dsc.com/en/manual/x-s20/connections/tethere/)
2. Close other tethering apps. Connect one X-S20 by USB while the camera is off. Power on, leave the menus closed and stay in movie standby.
3. In FX3 Director choose **Window → USB Camera** or click **Fujifilm X-S20** on the connection screen. To open only this window, double-click **USB Camera.command**. This launch skips the Sony session, lights, OBS, microphone and AI director.
4. Click **Connect**. macOS may request **Removable Volumes** access for the USB camera. If the connection times out while the prompt is open, finish the prompt and click **Connect** again. You can review the choice under **System Settings → Privacy & Security → Files & Folders → FX3 Director**. Locally signed builds may prompt again after a rebuild.
5. The window refreshes ISO, aperture, shutter, white balance, temperature, exposure compensation, exposure mode, focus mode, film simulation, battery and remaining movie time. A dash means the value is unknown. Click **Disconnect** before switching to another tethering app.

Check recording on the camera itself. This window cannot start, stop or confirm SD recording. The FX3 director and recording controls in the main window remain separate.

Disconnect closes the camera session. macOS keeps the local device list available until the app quits so you can reconnect without unplugging. The window sends no camera commands while disconnected.

## USB preview

Click **Start preview** in movie standby. The entire frame fits in the window. The resolution and frame rate describe the preview feed. This does not establish recording quality or status. Click **Stop preview** to leave the settings connected. A confirmed setting change pauses preview and resumes it after readback.

The window keeps frames in memory. It does not route them to the FX3 colour pipeline, AI director or OBS. The X-S20 can deliver a 640 × 480 JPEG with black bars. The window hides stale frames after two seconds. Stop preview before using REC on the body. In hardware tests, concurrent preview interfered with stopping a recording. Simultaneous HDMI monitoring and other firmware versions remain unverified.

## Changing movie settings

Choose a setting with a menu, check that the camera is in movie standby and click **Apply in standby**. Select Kelvin white balance before adjusting temperature. Battery and remaining time are read-only. Choices come from the camera. Switching mode or locking ISO can make the menu unavailable. The camera retains the new value when you disconnect.

The app checks the current value and writable choices again before sending one change. It also compares two values observed in standby. These cannot establish recording status. The panel reads the setting back from the camera. If the connection drops or verification fails, check the value on the body before continuing.

Hardware tests on firmware 3.30 verified changes and restoration for ISO, aperture, shutter, Kelvin temperature and white balance. Changes to compensation, exposure mode, focus mode and film simulation still need hardware verification.

## Development

The optional movie driver verifies the camera timer on start and stop. It requires a stable zero timer and an empty preview buffer before starting. The timer cannot prove file quality. Command reference [mikefsq/ptp](https://github.com/mikefsq/ptp/blob/main/fuji/capture.go).

Run the regular build and offline checks. To exercise the window without a camera, run the demo from the repository root.

~~~sh
zsh ./build.sh
"FX3 Director.app/Contents/MacOS/FX3Director" --selftest
"FX3 Director.app/Contents/MacOS/FX3Director" --fujifilm --demo
~~~

A new camera implements **TetherCamera** and supplies a **TetherModel** with setup instructions and a driver factory. The controller serializes requests. A driver can use **TetherUSB** or provide its own connection. Validate model, firmware, operations and property formats before enabling features. PTP alone does not establish compatibility. The Sony flow keeps its own connection and uses the same setting label and readout type.

A driver can expose an optional **CameraStream** independently of editable settings. The X-S20 uses one volatile JPEG slot in store `0x10000002`. After checking the single handle `0x80000001`, store, format, protection, size and JPEG decode, the driver sends PTP DeleteObject to release that specific slot. It has no path for arbitrary object deletion. Stop uses the actual start response ID and checks that the slot is empty. See [mikefsq/ptp’s Fujifilm implementation](https://github.com/mikefsq/ptp/blob/main/fuji/capture.go) and the [libgphoto2 property definitions](https://github.com/gphoto/libgphoto2/blob/master/camlibs/ptp2/ptp.h) for protocol references.
