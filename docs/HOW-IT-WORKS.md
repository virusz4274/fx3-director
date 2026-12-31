# How it works

The native build uses Swift and macOS frameworks. The optional [libgphoto2 helper](GPHOTO.md) runs separately. See [Extending the studio](EXTENDING.md) for the shared contracts and tests.

## Camera connections

`StudioCamera.swift` routes the main viewer, manual controls, Director requests, saved sets and recording commands to one selected camera. Switching bodies clears old frames and restores separate colour settings. Passive discovery prefers a recognised FX3. Selecting a camera and opening its control session are separate actions. If only the X-S20 is detected, the workspace offers **Connect in standby**.

The X-S20 driver uses ImageCaptureCore and PTP. It checks the model, firmware 3.30 and advertised operations. `TetherController` serializes preview, reads and changes. It stops USB preview before a change, checks the resulting value and resumes preview in standby. Disconnect closes the session while keeping macOS device discovery available for a later connection.

- **Preview.** The X-S20 supplies a volatile JPEG in store `0x10000002`. The driver checks the single handle `0x80000001`, store, format, protection, size and JPEG decode before issuing PTP `DeleteObject` for that fixed preview slot. It accepts no caller-supplied deletion handle. Stop uses the actual transaction ID returned at start and checks that the slot is empty.
- **Movie.** The driver checks movie mode, a stable zero elapsed timer and remaining card time. It verifies the selected start or stop command before triggering once, then checks the camera timer for a positive value or repeated zeroes. The mode flag alone stays unchanged during recording. The timer can lag and cannot verify the card file.
- **Monitoring.** Simultaneous USB preview caused a stop failure in testing, so it stays off throughout an X-S20 card take. HDMI can supply independent frames, subject to hardware testing. Selecting an HDMI view leaves the recording destination unchanged. The connection button below the HDMI picture opens controls for the selected camera while keeping that input. See [recording and recovery](USB-CAMERA.md#record-and-monitor).

New drivers implement `TetherCamera` and supply a `TetherModel`. Preview and movie control are separate optional capabilities. Validate each body and firmware against hardware before enabling them. Protocol references include [mikefsq/ptp’s Fujifilm implementation](https://github.com/mikefsq/ptp/blob/main/fuji/capture.go) and [libgphoto2’s PTP definitions](https://github.com/gphoto/libgphoto2/blob/master/camlibs/ptp2/ptp.h).

## One round of directing

Select **Codex** or **Claude Code** in **Director → AI off**. The first successful check for a new provider enables [**Text & preview**](AI.md#choose-what-to-share). Listing models sends no prompt or still. Connecting equipment alone never starts direction. When you choose **Direct me**, the app follows these steps.

1. Take the newest still from the camera.
2. Measure brightness, blown-out areas, crushed blacks and colour balance locally.
3. With **Text & preview** enabled, send the selected provider the still, measurements, available controls and relevant conversation.
4. The provider returns structured suggestions for what to say, one thing to ask for and any proposed changes.
5. Validate the proposal against the current sessions, active equipment profile and [AI adjustment choices](AI.md#choose-what-the-director-can-adjust). Unassigned lights use temporary labels for direction. Apply permitted settings and check the resulting readings.
6. It speaks, then waits for you to answer or for the picture to change and settle.
7. Repeat, usually until it says you're ready.

A directed job keeps the selected provider, model and effort through review. With no fresh review frames, the app skips review and keeps the local take record. If you enable [**Alert me when lighting changes**](../README.md#your-privacy) under **AI sharing**, a sustained change can send a still for advice even while recording. Alerts never adjust equipment.

## Live LEDLYD controls
Each lamp has its own Bluetooth connection, target, confirmed reading and update task. **Add light** starts a separate search. Selecting a lamp changes which controls you see. A short rate limit combines rapid edits so each lamp receives its latest target. Finding, connecting, naming, refreshing and saving a reading never change the light.

White controls require a valid stored Kelvin value. A valid mode 2 report unlocks hue and saturation for that lamp until it disconnects. Presets use the same checks. Each command preserves the inactive mode’s fields and the lamp’s effect parameters.

Before each write the app compares a fresh ten-byte report with the last confirmed report. If they differ, it checks again after 250 ms. If they still differ, the app adopts the lamp’s latest values and drops the pending edit without writing.

While **Updating**, the lamp has one command in flight. The first check comes 250 ms after the write finishes. Subsequent checks wait 550 ms, 900 ms, 1 s, 1.5 s and 2 s. The app schedules retries within a seven-second window, allowing a read already underway to finish. Once the lamp confirms the command, the app sends the newest pending edit. If it keeps reporting a different value, the panel displays the actual reading and discards queued edits. Live controls remain available in both cases.

When a light moves down to 2600 or 2700 K after a lower request, the app may use that reading as a temporary slider minimum. This requires identical final reports, a match on every other command byte and no lower reading in the session. An unchanged reading alone cannot establish a limit. Only a user-selected minimum is saved locally per lamp. A lower white reading or **Reset range** clears the limit.

Each Bluetooth read or write can take up to six seconds. A transient failure starts up to three fresh connections to the selected peripheral by identifier, with waits of 0.8 s, 2 s and 4 s. Recovery never scans, selects a matching name or replays a write. A fresh reading is required before editing resumes. **Disconnect** cancels recovery. Access denials, incompatible reports and Bluetooth being switched off stop retries.

The Swift implementation is independent. Lumen’s [frame codec](https://github.com/ekakshjanweja/lumen/blob/main/lib/src/services/protocol/frame_codec.dart) and [compatibility notes](https://github.com/ekakshjanweja/lumen#which-lights-work) served as references for the connected-mode protocol.

## The files
| File | Job |
|---|---|
| `App.swift` | Main window, toolbar, inspector selection and keyboard shortcuts |
| `StudioMonitor.swift`, `RecordingBar.swift` | Preview, overlays, warnings, recording destination and timers |
| `StudioInspector.swift`, `StudioLightsRow.swift` | Camera, lighting, direction and output tools |
| `StudioCore/` | Device identities, typed capabilities, model choices, scene planning and take state |
| `Director.swift` | Job lifecycle, prompts, conversation and local drift detection |
| `DirectorScenes.swift`, `StudioStorage.swift` | Validate edits, apply sets, save versioned scenes and take records |
| `DirectorTakes.swift` | Pin recording destinations, record, stop, log and review |
| `StudioAdvisor.swift`, `AdvisorMenu.swift` | Provider selection, permissions and job state |
| `CodexProvider.swift`, `Claude.swift`, `AIProcess.swift` | Model discovery, isolated subprocesses and structured requests |
| `StudioJPEG.swift`, `AdvisorOutput.swift` | Local image encoding, measurements and response validation |
| `StudioCamera.swift`, `TetherPanel.swift` | Camera selection and controls in the main window |
| `CameraFrames.swift`, `Camera.swift`, `Sony.swift`, `HDMI.swift` | Shared frame store, Sony USB and HDMI viewer |
| `TetherCamera.swift`, `TetherController.swift`, `TetherUSB.swift` | Camera capabilities, session management and PTP transport |
| `FujiCamera.swift`, `FujiISO.swift`, `FujiExposure.swift`, `FujiStatus.swift` | X-S20 identity checks, settings and status |
| `FujiPreview.swift`, `FujiMovie.swift` | USB preview and card recording |
| `StudioLighting.swift`, `Amaran.swift`, `LEDLYDSession.swift`, `WLED.swift` | [Lighting sessions, bindings and readback](LIGHTS.md) |
| `LEDLYD.swift`, `LEDLYDBluetooth.swift`, `LEDLYDRig.swift`, `LEDLYDPanel.swift` | Per-lamp connections, white and colour controls, and presets |
| `LEDLYDTests.swift`, `LEDLYDRigTests.swift`, `LEDLYDRecoveryTests.swift` | Hardware-free LEDLYD checks included in `--selftest` |
| `OBS.swift`, `OBSSetup.swift`, `OBSRecorder.swift` | OBS connection, managed setup and output status |
| `Sets.swift` | The 26 looks |
| `Grade.swift`, `Correct.swift` | Colour looks, correction and matching |
| `Skin.swift` | Skin clean-up on finished videos |
| `Listener.swift`, `Voice.swift` | Hearing you and speaking to you |
| `Rig.swift` | Your desk: capture card, microphone, light |
| `Demo.swift` | The pretend camera |
| `Tests.swift`, `LightTests.swift` | Checks |

## Change how it directs
The director's instructions are in `Director.swift`, under `cameraPrompt` and `system`. Edit them and use the [staged build](../CONTRIBUTING.md#build-and-verify-a-change) to rebuild without replacing the existing app.

## Add a look
Copy a line in `Sets.swift`, then change the name, the room, the camera and the light.

## A known limit
The FX3 sends a slightly different picture over HDMI than over USB. `Grade.usb` corrects for that using measurements from one FX3 and capture card. The Fujifilm path skips this Sony correction. App colour looks apply to the viewer and connected OBS output. In-camera settings such as film simulation affect the card recording.
