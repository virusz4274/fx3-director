# Lighting and saved looks

Light controls work without a camera, OBS or an AI provider. A **role** is the job a light does in a scene. Open **Lights** in the inspector to see each lamp’s readings and assign roles. A local identifier suffix helps distinguish lamps with the same name. Neither that suffix nor the name selects a lamp.

Role assignments and per-light AI permissions belong to the active [equipment profile](SCENES.md). Named scenes can omit individual controls and mark a light optional. The Day and Night slots keep their original quick recall behaviour.

1. Connect a light using the instructions below. Confirm the reading on the device.
2. Choose **Assign role** beside a lamp and select **Key**, **Fill**, **Background**, **Rim**, **Hair**, **Accent**, **Practical** or **Ambient**. Reassigning moves the role and clears its AI permission. Choose **Remove assignment** to keep only manual controls.
3. Use the on/off, brightness or colour controls where supported. A brightness-only edit keeps the current colour mode. Changes are live. Integrated edits are locked during countdown, recording, streaming and uncertain recording status.
4. When saving a look, use connected, assigned lights with valid readings. The app saves those readings by role. Device bindings stay in local preferences. Loading the look requires the assigned lights and compatible values. A missing required light prevents the scene from starting. The single lamp in a legacy look maps to an optional **Key**. Until assigned, that lamp is skipped.
5. To let the Director change a particular light, enable **Allow AI adjustments** below the assigned lamp’s controls. This is off by default. You can turn it off even while adjustments are locked. Revoking permission blocks future changes and leaves commands already sent in effect. The Director receives the permitted roles, settings and ranges. Device identities, nicknames and network addresses stay local. A model request goes through the same hardware checks as a manual edit.

A scene applies one light at a time. A failed required update stops later work. Earlier changes may remain. Check the reported readings before trying again. **Restore lights** offers a separate operation for confirmed changes from the previous scene while the same sessions and readings are available. It restores only previously observed fields. The app never automatically restores values or repeats an ambiguous write.

## LEDLYD

In **Lights**, choose **Add LEDLYD** to open **LEDLYD Integration** and connect each lamp once. The inspector shares its live controls and readings with that window. Disconnect other controllers, including the phone app, first. Closing the integrated window leaves the studio in charge of connected lamps. Choose **Disconnect** or **Disconnect all** to release them. The standalone LEDLYD launcher owns only its own lamps and releases them on close. The demo uses simulated lamps and temporary preferences.

A compatible lamp must report HSI in this connection before colour controls become available. A white-only lamp has no power, colour or effects command. Brightness runs from 1 to 100 percent. White temperature uses 100 K steps. Confirm a lower limit on the physical lamp before explicitly saving it. Names, existing presets and per-device minima remain in the LEDLYD preferences.

## amaran Desktop

Keep Desktop open with the desired lights paired. The studio communicates with Desktop on this Mac. Intensity is read in tenths of a percent. The studio checks available power, intensity and white-temperature readings. Desktop can acknowledge an HSI request but cannot confirm its hue and saturation. A subsequent save omits unverified colour. A required change acknowledged without readback still needs a physical check.

## WLED on a trusted LAN

**Experimental.** This adapter has been tested with simulated JSON responses. Physical controller and firmware compatibility remain unverified. WLED HTTP traffic is unencrypted. Use only a controller and network you trust.

- On the controller, disable outgoing UDP sync. Stop realtime input and playlists. Use existing, non-overlapping linear segments and set the intended segment to a solid colour. Use transitions no longer than five seconds.
- Choose **Lights → WLED controllers…**, enter a private IPv4 address without a scheme, path or port, and click **Connect**. An unsent address stays in the current window when you switch sections or hide the inspector. Allow local network access if macOS asks. The app reads the controller on demand. It does not scan the network. Reconnect explicitly after relaunching the app.
- **WLED master** controls power and brightness for the whole strip. Use a **WLED segment** to control only that segment. Solid RGB requires an RGB-only capability report for the segment. RGBW, effects, preset recall, CCT, matrices and layout changes are outside this adapter. Brightness is rounded to the nearest positive 8-bit level. Use power to turn the light off.
- Choose **Refresh** after an external edit. Verify role assignments after layout changes. Controller identity and segment number and bounds determine a binding. A different layout can require reassignment. If a request times out, the app checks state before accepting more work. When the reading cannot be confirmed, refresh or reconnect. Never assume an error means the lamp stayed unchanged.

The adapter uses the [WLED JSON API](https://kno.wled.ge/interfaces/json-api/) and [existing segments](https://kno.wled.ge/features/segments/). It reads `GET /json`, sends a minimal delta to `POST /json/state` with UDP notification suppression requested, and re-reads state after the transition. It refuses outgoing sync even with suppression requested.

## Adding a provider

Implement `LightSession` from [Lighting.swift](../Sources/StudioCore/Lighting.swift). Expose an endpoint for each independently controllable output, use a stable provider-scoped local identity and start a new generation on reconnect. Supply only supported ranges and modes. Keep transport details, conversion, serialization and readback inside the adapter. Check the supplied permission closure immediately before writing. Publish confirmed readings separately from pending requests. Invalidate outstanding operations on close.

Register the session with `StudioLighting.register` at composition time and forward observation changes to the studio. No device-specific code belongs in the Director or the portable scene. Exercise unsupported requests, link loss, stale reports and mixed-role scenes with a fake transport. [LightingTests.swift](../Tests/StudioCoreTests/LightingTests.swift) defines a hardware-free provider. [LightingAdapterTests.swift](../Tests/FX3DirectorTests/LightingAdapterTests.swift) covers BLE and WLED together. Run the lighting suite with `swift test --filter lighting`. The separate `--lighttest` flag operates physical hardware.
