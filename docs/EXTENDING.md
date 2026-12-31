# Extending the studio

The app controls one selected USB camera, an independent preview route and several lighting endpoints. Hardware access stays in the macOS executable. [StudioCore](../Sources/StudioCore) contains the value types, command validation, camera lease, lighting planner, take state machine and AI model selection rules. A compiled-in adapter can reuse the existing menus and workflows. No runtime plugin loader is required.

## Operation matrix

| Adapter | Available operations | Evidence and limits |
| --- | --- | --- |
| Sony FX3 | USB settings, preview, card start and stop with recording property checks | Existing driver with new offline lifecycle checks. Recheck on the target body. |
| Fujifilm X-S20 | Firmware-gated settings, preview, timer observation and card control | [Hardware history and limitations](USB-CAMERA.md). Preview pauses for card takes. |
| Optional libgphoto2 | Recognised settings read through an explicitly opened helper | [Experimental](GPHOTO.md). No new body qualified. No writes, preview or movie commands. |
| HDMI | Independent latest frame from a selected capture input | Preview only. Verify input matching on the actual rig. |
| OBS | Separate recorder, locally tracked continuous sections, stream, explicit managed setup | Simulated status and stop tests. Check profile, video input and microphone before a real take. |
| amaran Desktop | Reported power, brightness and white temperature. Colour where supported | HSI acknowledgement alone cannot confirm colour. |
| LEDLYD | Verified brightness and white or HSI controls on each connected lamp | Current-session capability checks. No power or effects commands. |
| WLED | Master and segment brightness and power, eligible solid RGB segments | [Local JSON adapter](LIGHTS.md). Tested with simulated controllers. |
| Codex and Claude Code | Provider-scoped models, efforts, script, look, direction, review and lighting advice | [Runtime requirements and verification](AI.md). Live inference needs separate qualification. |

## Add a camera

1. For a tethered model implement [TetherCamera](../Sources/FX3Director/TetherCamera.swift). Supply an explicit open, a current reading list and an idempotent close. Return only choices that are currently writable. Keep the default throwing setter for read-only cameras. Supply a stable private identity when available.
2. Add a [CameraSource](../Sources/FX3Director/CameraProviders.swift) to the registration list. Give it a unique profile ID, a setup description and a factory. Use `usesUSB: true` for USB hardware. The shared lease prevents another backend claiming the port until the owner closes. Keep simulated providers independent of USB.
3. Implement `CameraStream`, `CameraMovieObserver` and `CameraMovie` only for qualified operations. A recording observer can report an external take without exposing start or stop. Provide a reconciliation check for devices with delayed status. The tether loop serializes reads, pending commands and preview. Keep native preview cleanup inside the adapter.
4. Map measurements to the common field keys in `CameraReadout`. The snapshot records the device, connection generation, revision, current value and offered choices. The driver still has to recheck the live descriptor at the write and confirm the result.
5. Keep the source ID stable. The active equipment profile uses it for the camera’s **Allow AI adjustments** choice. Respect the permission at request time and recheck before automated changes. A switch cannot grant a capability the driver lacks.

A minimal read-only fixture in the executable can use the existing ISO control.

```swift
@MainActor final class MeterCamera: TetherCamera {
    func open() async throws {}
    func readings() async throws -> [CameraReadout] {
        [.init(id: "iso", title: "ISO", value: "400")]
    }
    func close() async throws {}
}

let fixture = CameraSource(
    id: "example.meter", name: "Meter",
    model: TetherModel(name: "Meter", setup: "Offline fixture", make: { MeterCamera() })
)
```

See [the third camera fixture](../Sources/FX3Director/TetherTests.swift) and [helper protocol tests](../Tests/FX3DirectorTests/CameraProviderTests.swift). Exercise stale callbacks, reconnects, two identical bodies, unavailable writes and a failed close before trying real hardware. Never infer a movie capability from still capture or live view.

## Add a light

Implement `LightSession` from [Lighting.swift](../Sources/StudioCore/Lighting.swift). Register an instance with `StudioLighting.register` when explicitly connected. Publish an endpoint per controllable channel. A device identity survives an address or nickname change. A new connection needs a fresh generation. A changed segment layout must invalidate old targets.

The [fixture provider](../Tests/StudioCoreTests/LightingTests.swift) demonstrates different capabilities under the same display name. Validate the patch, check the supplied permission closure before writing, and return an observed receipt. Serialize each physical device and any shared socket. On a lost reply, read again before accepting another edit. Never replay a write after reconnect. Save role requests separately from the local role-to-endpoint bindings. AI adjustment choices follow endpoint IDs across role changes. Use `aiBaseline` for temporary aliases on unassigned lights and `baseline` for saved roles.

## Add an advisor

Implement `AIProvider` and register it in `StudioAdvisor`. Discovery must return visible provider IDs and invocation values without sending a prompt. Validate runtime, account and tool restrictions before an inference request. Preserve the requested ID and any reported model separately. Use [the protocol fixtures](../Tests/FX3DirectorTests/AIProviderTests.swift) to replay all five tasks with synthetic images. Unknown models, new effort values and unsupported image inputs must leave manual use available.

## Recording and storage

[DirectorTakes.swift](../Sources/FX3Director/DirectorTakes.swift) pins the route before countdown. [TakeCoordinator](../Sources/StudioCore/Takes.swift) distinguishes the recorder session and its observed start. A job may finish its own card take. A locally tracked section never owns the continuous OBS recording and does not insert a marker into it. A dropped response requires fresh evidence. The local journal uses one file per take and writes the outcome before review. Review frames must be fresh, captured during the take and from the expected source.

[DirectorScenes.swift](../Sources/FX3Director/DirectorScenes.swift) validates a proposal before sending edits. Required lamp changes are planned before the first camera write. A subsequent device failure can leave earlier changes in place. Recheck dependencies, especially white balance before temperature. Legacy camera values that cannot be matched are reported and skipped. See [local files and rollback](SETUP.md#7-first-shoot).

## Offline verification

Use a recent Swift 6 toolchain with Swift Testing. The app package keeps the Swift 5.9 manifest and macOS 14 deployment target.

```zsh
zsh ./build-studio.zsh
app="$PWD/.local/build/FX3 Director.app"
BLACKMAGIC_TEST_BUNDLE="$app" swift test --skip 'LocalSocketTests|MCPSelfTestIsolationTests|privateSelfTestArgumentIsExplicitDemoOnlyAndFailsClosed|GemmaRuntimeTests'
codesign --verify --deep --strict "$app"
plutil -lint "$app/Contents/Info.plist"
binary="$app/Contents/MacOS/FX3Director"
"$binary" --selftest
"$binary" --directortest
"$binary" --shottest
```

Prepare the local dependencies and run the camera update check first; for repeat builds, select an unused candidate path as described in the [build guide](../CONTRIBUTING.md#build-and-verify-a-change). These modes use simulated cameras and local AI fixtures. The packaged `--mcptest` currently fails before opening a socket: validation of its private pathname cannot prevent a same-user replacement between the check and bind or connect. Some Swift socket fixtures have the same limitation and are excluded above; neither the filtered run nor the disabled flag verifies the signed MCP helper/bridge end to end. The optional bridge test runs with `node --test tools/claude-catalog.test.mjs`. Other flags can open real devices, reconfigure OBS, start recording or send AI requests. Keep hardware checks separate and record the model, firmware, backend and observed result for each operation. Verify media and sound by playing back the actual file.
