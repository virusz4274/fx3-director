# USB Camera

The USB Camera window supports the Fujifilm X-S20 with firmware 3.30. It uses macOS ImageCaptureCore and PTP over USB. A data cable is enough. There is no extra SDK, package or Wi-Fi setup.

1. Set the dial to the movie icon. Under **Network/USB Setting**, select **Connection Mode → USB Tether Shooting Auto** and **USB Power Supply/Comm Setting → Auto**. [Fujifilm tethering guide](https://fujifilm-dsc.com/en/manual/x-s20/connections/tethere/)
2. Close other tethering apps. Connect one X-S20 by USB while the camera is off. Power on, leave the menus closed and stay in movie standby.
3. In FX3 Director choose **Window → USB Camera** or click **Fujifilm X-S20** on the connection screen. To open only this window, double-click **USB Camera.command**. This launch skips the Sony session, lights, OBS, microphone and AI director.
4. Click **Connect**. The window refreshes ISO, aperture, shutter, white balance, temperature, exposure compensation and exposure mode. A dash means the value is unknown. Click **Disconnect** before switching to another tethering app.

Check recording on the camera itself. This window cannot start, stop or confirm SD recording. The FX3 director and recording controls in the main window remain separate.

Disconnect closes the camera session. macOS keeps the local device list available until the app quits so you can reconnect without unplugging. The window sends no camera commands while disconnected.

## Changing movie ISO

Choose ISO from the menu, check that the camera is in movie standby and click **Apply in standby**. The other six settings are read-only. Choices come from the camera. Switching mode or locking ISO can make the menu unavailable. The camera retains the new value when you disconnect.

The app checks the current value and writable choices again before sending one change. It also compares two values observed in standby. These cannot establish recording status. The panel reads ISO back from the camera. If the connection drops or verification fails, check the value on the body before continuing.

## Development

Run the regular build and offline checks. To exercise the window without a camera, run the demo from the repository root.

~~~sh
zsh ./build.sh
"FX3 Director.app/Contents/MacOS/FX3Director" --selftest
"FX3 Director.app/Contents/MacOS/FX3Director" --fujifilm --demo
~~~

A new camera implements **TetherCamera** and supplies a **TetherModel** with setup instructions and a driver factory. The controller serializes requests. A driver can use **TetherUSB** or provide its own connection. Validate model, firmware, operations and property formats before enabling features. PTP alone does not establish compatibility. The Sony flow keeps its own connection and uses the same setting label and readout type.
