# Lighting and saved looks

Light controls work without a camera, OBS or an AI provider. A **role** is the job a light does in a scene. Open **Lights** in the inspector to see each lamp’s readings and assign roles. A local identifier suffix helps distinguish lamps with the same name. Neither that suffix nor the name selects a lamp.

To use your lights again, choose **Studio → Reconnect saved lights**. The app reconnects saved LEDLYD lamps and WLED controllers one at a time and reads their current settings. It skips connected devices and leaves settings unchanged. For one device the button reads **Reconnect saved light**. **Lights** also offers the group action for two or more devices and a separate **Reconnect** beside each entry. Disconnect other LEDLYD controllers first and use WLED only on a trusted network.

1. Connect a light using the instructions below. Confirm the reading on the device.
2. To choose a role yourself, use **Assign role** beside a lamp and select **Key**, **Fill**, **Background**, **Rim**, **Hair**, **Accent**, **Practical** or **Ambient**. Changing or removing a role keeps the lamp’s AI adjustment choice in the active [equipment profile](SCENES.md).
3. Use the on/off, brightness or colour controls where supported. A brightness-only edit keeps the current colour mode. Changes are live. Integrated edits are locked during countdown, recording, streaming and uncertain recording status.
4. **Studio → Save this setup…** suggests free roles for connected lights with compatible readings. Uncheck any lights you want to skip. **Save scene** confirms new roles for the included lights. Day and Night quick sets capture only assigned lights. A legacy look uses an optional **Key** and skips it if unassigned.
5. **Allow AI adjustments** starts on for new supported lights and segments, even before you assign a role. Turn it off below a light’s controls to block future AI changes, including during a job. Commands already sent can still take effect. The Director receives permitted roles or temporary labels, settings and ranges. Device identities, nicknames and network addresses stay local. [Provider and sharing permissions](AI.md) are separate.

A scene applies one light at a time. A failed required update stops later work. Earlier changes may remain. Check the reported readings before trying again. **Restore lights** offers a separate operation for confirmed changes from the previous scene while the same sessions and readings are available. It restores only previously observed fields. The app never automatically restores values or repeats an ambiguous write.

## LEDLYD

In **Lights**, choose **Add LEDLYD light** to open **LEDLYD Integration**. Disconnect other controllers, including the phone app, then choose **Find lamps**. After the first valid reading, **Saved on this Mac** confirms that the lamp will stay in the list. Lamps added in an older build need to be connected once to create that entry. The studio and standalone window share this local list across equipment profiles. The demo uses simulated lamps and temporary preferences.

After a restart, choose **Reconnect** beside a saved lamp in **Lights** or select it in **LEDLYD Integration**. The app uses the lamp’s Bluetooth identifier and reads its current settings. It waits for that reading before showing controls or including the lamp in a scene. If reconnecting fails, check power and other controllers, then use **Add light** to search again. Use **Save reading…** to save brightness and colour as a preset, or [save a scene](SCENES.md) for several lights.

Closing the integrated window leaves the studio in charge of connected lamps. Closing the standalone window releases its lamps. **Disconnect** and **Disconnect all** release lamps and keep them listed. To take a disconnected lamp off the list, select **Remove** in **LEDLYD Integration** and confirm. Its nickname, presets and equipment profile assignments stay on this Mac.

A compatible lamp must report HSI in this connection before colour controls become available. A white-only lamp has no power, colour or effects command. Brightness runs from 1 to 100 percent. White temperature uses 100 K steps. Confirm a lower limit on the physical lamp before explicitly saving it. Names, existing presets and per-device minima remain in the LEDLYD preferences.

**Temporary minimum** applies to the current connection. When the lamp reports a supported lower stop, choose **Use … K as minimum for this light** to remember it. **Saved minimum** identifies that choice after reconnecting. **Reset range** clears the limit without changing the lamp. A fresh reading below a stored minimum clears a limit the lamp has disproved.

If the saved light list changed in another copy of FX3 Director, reopen the app to load the latest list. Reconnect and automatic recovery pause for outdated entries. If only a saved minimum changed, disconnect and reconnect that light to load its latest limit.

## amaran Desktop

Keep Desktop open with the desired lights paired. The studio communicates with Desktop on this Mac. Intensity is read in tenths of a percent. The studio checks available power, intensity and white-temperature readings. Desktop can acknowledge an HSI request but cannot confirm its hue and saturation. A subsequent save omits unverified colour. A required change acknowledged without readback still needs a physical check.

## WLED on a trusted LAN

**Experimental.** This adapter has been tested with simulated JSON responses. Physical controller and firmware compatibility remain unverified. WLED HTTP traffic is unencrypted. Use only a controller and network you trust.

- On the controller, disable outgoing UDP sync. Stop realtime input and playlists. Use existing, non-overlapping linear segments and set the intended segment to a solid colour. Use transitions no longer than five seconds.
- Choose **Lights → WLED controllers…**, enter a private IPv4 address without a scheme, path or port, and click **Connect**. Allow local network access if macOS asks. After a successful reading, the app saves the controller identifier and address locally. Unsent addresses stay in the current window.
- After relaunch or **Disconnect**, choose **Reconnect** on the same trusted network. The app makes no WLED request at launch. If a different controller answers at the saved address, the app stops. For a moved controller, enter its new address. For a replacement, use **Remove** on the disconnected entry before connecting it. Check role assignments after any hardware change.
- If a refresh or a check after an adjustment fails, the saved controller returns to the disconnected list. Check the strip and choose **Reconnect** for a fresh reading. The app never repeats the previous command automatically.
- **WLED master** controls power and brightness for the whole strip. Use a **WLED segment** to control only that segment. Solid RGB requires an RGB-only capability report for the segment. RGBW, effects, preset recall, CCT, matrices and layout changes are outside this adapter. Brightness is rounded to the nearest positive 8-bit level. Use power to turn the light off.
- Choose **Refresh** after an external edit. Verify role assignments after layout changes. Controller identity and segment number and bounds determine a binding. A different layout can require reassignment. If a request times out, the app checks state before accepting more work. When the reading cannot be confirmed, refresh or reconnect. Never assume an error means the lamp stayed unchanged.

The adapter uses the [WLED JSON API](https://kno.wled.ge/interfaces/json-api/) and [existing segments](https://kno.wled.ge/features/segments/). It reads `GET /json`, sends a minimal delta to `POST /json/state` with UDP notification suppression requested, and re-reads state after the transition. It refuses outgoing sync even with suppression requested.

## Adding a provider

Implement `LightSession` from [Lighting.swift](../Sources/StudioCore/Lighting.swift). Expose an endpoint for each independently controllable output, use a stable provider-scoped local identity and start a new generation on reconnect. Supply only supported ranges and modes. Keep transport details, conversion, serialization and readback inside the adapter. Check the supplied permission closure immediately before writing. Publish confirmed readings separately from pending requests. Invalidate outstanding operations on close.

Register the session with `StudioLighting.register` at composition time and forward observation changes to the studio. No device-specific code belongs in the Director or the portable scene. Exercise unsupported requests, link loss, stale reports and mixed-role scenes with a fake transport. [LightingTests.swift](../Tests/StudioCoreTests/LightingTests.swift) defines a hardware-free provider. [LightingAdapterTests.swift](../Tests/FX3DirectorTests/LightingAdapterTests.swift) covers BLE and WLED together. Run the lighting suite with `swift test --filter lighting`. The separate `--lighttest` flag operates physical hardware.
