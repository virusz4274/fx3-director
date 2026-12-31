import Foundation
import StudioCore

extension Tests {
    @MainActor static func tethered() async -> Bool {
        var count = 0, failures = 0
        func check(_ label: String, _ passed: Bool) {
            count += 1
            if !passed { failures += 1; print("FAIL \(label)") }
        }
        checkTetherUSB(check)
        await checkFujiCamera(check)
        await checkFujiISO(check)
        await checkFujiExposure(check)
        await checkFujiStatus(check)
        await checkFujiMovie(check)
        await checkFujiPreview(check)
        checkCameraColour(check)
        await checkDirectorCamera(check)
        await checkStudioCamera(check)
        await checkTetherController(check)
        await checkAdditionalCamera(check)

        print("USB camera checks \(count - failures)/\(count) passed")
        return failures == 0
    }
}

@MainActor private func waitForCamera(_ ready: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(3)
    while !ready() {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

/// Inspect prompts, recipes and destinations without applying a look or starting a take.
@MainActor private func checkDirectorCamera(_ check: (String, Bool) -> Void) async {
    let frames = FrameStore()
    let camera = Camera(frames: frames, simulatedOnly: true)
    let director = Director(camera: camera, frames: frames)
    director.persists = false
    let night = Recipe.night[0]
    check("No recording destination is available before connection", !director.canStartTake)
    camera.wantsLiveView = false
    camera.startDemo()
    let sonyPrompt = director.cameraPrompt
    let sonySettings = director.settingsText
    check("Director describes the Sony body and its profile and Kelvin controls",
          sonyPrompt.contains("Sony FX3") && sonyPrompt.contains("S-Cinetone") &&
          sonySettings.contains("profile: now PP11") && sonySettings.contains("2500K to 9900K"))
    check("The original Sony recipe is unchanged", night.forCamera(camera) == night.camera)
    check("Sony can record to the camera without OBS", director.canStartTake && !director.recordsInOBS)
    director.obs.state = .ready // In-memory state only. No OBS connection or commands.
    check("Sony retains its OBS default when ready", director.recordsInOBS && director.canStartTake)

    await camera.select(.fuji, demo: true, connect: false)
    check("An offline Fuji never falls back to ready OBS without consent",
          !director.preferOBS && !director.recordsInOBS && !director.canStartTake)
    camera.wantsLiveView = false
    camera.startDemo()
    guard await waitForCamera({ camera.isReady }) else {
        check("Director can read the Fuji demo", false)
        await camera.finish()
        return
    }
    let prompt = director.cameraPrompt
    let settings = director.settingsText
    check("Director describes Fuji film simulation without Sony instructions",
          prompt.contains("Fujifilm X-S20") && prompt.contains("film simulation") &&
          !prompt.contains("S-Cinetone") && !prompt.contains("PP11"))
    check("Director offers the Fuji body's actual choices and units",
          settings.contains("profile: now PROVIA") && settings.contains("ETERNA") &&
          settings.contains("shutter: now 1/60 s") && settings.contains("kelvin: now 5600 K") &&
          settings.contains("3500 K") && !settings.contains("2500K to 9900K") && !settings.contains("PP11"))
    let values = night.forCamera(camera)
    check("Fuji matches white balance, temperature, aperture and focus",
          values["wb"] == "Kelvin" && values["kelvin"] == "3500 K" &&
          values["iris"] == "f/2.8" && values["focus"] == "AF-C")
    check("Fuji skips PP11 and unsupported ISO and shutter values",
          values["profile"] == nil && values["iso"] == nil && values["shutter"] == nil)
    check("Fuji defaults to the camera even with OBS ready", !director.recordsInOBS && director.canStartTake)
    director.obs.recording = true
    check("An existing OBS file offers a section without changing the card preference",
          !director.recordsInOBS && director.canJoinOBSSection && director.canStartTake)
    director.obs.recordingUnknown = true
    check("An unconfirmed OBS file cannot receive a timed section", !director.canStartTake)
    director.obs.recordingUnknown = false
    director.preferOBS = true
    check("The Director can run a shot within a continuous OBS recording", director.recordsInOBS && director.canStartTake)
    director.obs.recording = false
    director.obs.state = .off
    check("Losing selected OBS cannot silently redirect a take to the card",
          director.targetsOBS && !director.recordsInOBS && !director.canStartTake)
    director.preferOBS = false
    check("Selecting the Fuji card restores recording availability", director.canStartTake)

    var fuji = night
    fuji.cameraName = camera.source.rawValue
    fuji.camera = ["mode": "Manual", "profile": "ETERNA", "iso": "400", "focus": "AF-C", "compensation": "+0.33 EV"]
    check("A Fuji recipe keeps its Fuji controls on the matching body", fuji.forCamera(camera) == fuji.camera)
    director.toggleRecord()
    let manual = await waitForCamera { camera.recording && director.busy == nil }
    director.start("Unrelated job") { try await Task.sleep(for: .seconds(10)) }
    director.stopEverything()
    check("Cancelling an unrelated job leaves a manual take alone", await waitForCamera {
        manual && director.busy == nil && camera.recording
    })
    director.toggleRecord()
    check("Explicit Stop ends the manual take", await waitForCamera { !camera.recording && !camera.busy })
    director.toggleRecord()
    director.stopEverything()
    check("Cancelling REC before the job starts never rolls the camera", await waitForCamera {
        director.busy == nil && !camera.recording && !camera.busy
    })
    await camera.select(.sony, demo: true)
    check("Returning to Sony restores the prompt and keeps only shared Fuji settings",
          director.cameraPrompt == sonyPrompt && director.settingsText == sonySettings &&
          fuji.forCamera(camera) == ["iso": "400", "focus": "AF-C"])
    await camera.finish()
}

@MainActor private func checkStudioCamera(_ check: (String, Bool) -> Void) async {
    let frames = FrameStore()
    let camera = Camera(frames: frames, simulatedOnly: true)
    let tether = camera.tether
    camera.startDemo()
    guard await waitForCamera({ camera.isReady && frames.live != nil }),
          let sonyFrame = frames.live, let sonyISO = camera.settings.first(where: { $0.id == "iso" }) else {
        check("Sony demo opens in the main viewer", false)
        await camera.finish()
        return
    }
    let sonyValue = try? await camera.set(sonyISO, to: "200")
    check("The default camera routes manual settings to the Sony demo",
          !camera.isFuji && camera.demo && frames.colour == .sony && !camera.props.isEmpty &&
          sonyValue == "200" && camera.value(.iso) == "200" && tether.phase == .idle)

    await camera.select(.fuji, demo: true, connect: false)
    check("Selecting Fuji clears the Sony image, controls and connection",
          camera.isFuji && !camera.isReady && camera.props.isEmpty && camera.settings.isEmpty &&
          frames.colour == .fuji && frames.live == nil && frames.image == nil)
    camera.startDemo()
    guard await waitForCamera({ camera.isReady && tether.frames.image != nil }),
          let fujiFrame = frames.live, let iso = camera.row("iso"), let ev = camera.row("compensation") else {
        check("Fuji demo opens in the main viewer", false)
        await camera.finish()
        return
    }
    check("The main viewer receives fresh Fuji frames and status",
          camera.demo && fujiFrame !== sonyFrame && fujiFrame === tether.frames.image &&
          camera.battery == 80 && camera.minutesLeft == 90 && camera.value(.iso) == "Auto" &&
          camera.settings.allSatisfy { $0.id != "battery" && $0.id != "remaining" })
    let old = try? await camera.set(sonyISO, to: "400")
    let unavailable = try? await camera.set(.iso, to: "401")
    check("Fuji rejects another body's menu and never rounds ISO",
          old == nil && unavailable == nil && camera.value(.iso) == "Auto")

    let routes: [(Setting, String, String, String)] = [
        (.iso, "iso", "800", "800"), (.iris, "aperture", "f/4", "f/4"),
        (.shutter, "shutter", "1/80", "1/80 s"), (.kelvin, "kelvin", "4500K", "4500 K"),
        (.wb, "whiteBalance", "Daylight", "Daylight"), (.focus, "focus", "MF", "MF"),
        (.profile, "filmSimulation", "ETERNA", "ETERNA"), (.mode, "program", "Program", "Program")
    ]
    for (setting, id, request, expected) in routes {
        let observed = try? await camera.set(setting, to: request)
        check("Fuji routes \(setting.title) to \(id)",
              observed == expected && camera.value(setting) == expected &&
              camera.row(id)?.value == expected && camera.options(setting).contains(expected))
    }
    let stale = try? await camera.set(iso, to: "200")
    let changed = try? await camera.set(ev, to: "+0.33 EV")
    check("Fuji rejects stale ISO and accepts its own compensation control",
          stale == nil && camera.value(.iso) == "800" && changed == "+0.33 EV" && camera.row(ev.id)?.value == changed)
    check("Verified edits resume the selected preview", await waitForCamera {
        frames.live != nil && frames.live !== fujiFrame && frames.live === tether.frames.image
    })

    camera.wantsLiveView = false
    frames.push(sonyFrame) // Stand in for a separately selected HDMI feed.
    tether.frames.onChange?(fujiFrame)
    tether.frames.onChange?(nil)
    check("Inactive USB callbacks cannot replace or erase HDMI",
          !tether.wantsPreview && tether.frames.image == nil && frames.live === sonyFrame)
    camera.wantsLiveView = true
    check("Switching back to USB publishes a new frame", await waitForCamera {
        frames.live != nil && frames.live !== sonyFrame && frames.live === tether.frames.image
    })

    do {
        try await camera.startRecording()
        check("A confirmed Fuji movie pauses USB preview",
              camera.recording && camera.recordingSince != nil && frames.live == nil && tether.frames.image == nil)
        let locked = try? await camera.set(.iso, to: "400")
        camera.disconnect()
        await camera.select(.sony, demo: true)
        check("Recording locks controls, disconnect and source selection",
              locked == nil && camera.options(.iso).isEmpty && camera.isFuji && camera.isReady && camera.recording)
        try await camera.stopRecording()
        check("Stopping resumes Fuji preview", await waitForCamera {
            !camera.recording && frames.live != nil && frames.live === tether.frames.image
        })
    } catch { check("Fuji recording cycle", false) }

    await camera.select(.sony, demo: true)
    let restored = await waitForCamera { !camera.isFuji && camera.isReady && frames.live != nil }
    let fresh = frames.live
    tether.frames.onChange?(fujiFrame)
    tether.frames.onChange?(nil)
    check("Returning to Sony starts a fresh demo and rejects delayed Fuji callbacks",
          restored && camera.demo && camera.value(.iso) == "400" && frames.colour == .sony &&
          frames.live === fresh && fresh !== sonyFrame && fresh !== fujiFrame &&
          tether.phase == .idle && tether.values.isEmpty && tether.frames.image == nil)
    await camera.finish()
    check("Shutdown clears the last live source", !camera.isReady && frames.image == nil && frames.live == nil)
}

/// The demo stream rejects edits while running. Inspect movie and close order too.
@MainActor private final class TetherProbe: TetherCamera, CameraMovie {
    let demo = DemoTetherCamera()
    var controls = true, confirm = true
    var seconds = 0, reads = 0, closes = 0, starts = 0, stops = 0
    var overlapped = false
    var pausePreflight = false, checkingStandby = false
    var observeOnly = false, statusLost = false
    var writes = 0
    var observation: (any CameraMovieObserver)? { controls || observeOnly ? self : nil }
    var preview: (any CameraStream)? { controls ? demo : nil }
    var movie: (any CameraMovie)? { controls ? self : nil }

    func open() async throws {}
    func close() async throws { closes += 1; if demo.active { overlapped = true } }
    func readings() async throws -> [CameraReadout] {
        reads += 1
        if !controls { return [.init(id: "iso", title: "ISO", value: "Auto")] }
        return try await demo.readings()
    }
    func set(_ field: CameraReadout, to requested: String) async throws -> String {
        writes += 1
        if !confirm { return requested } // An acknowledgement without a changed readback.
        return try await demo.set(field, to: requested)
    }
    func available() async throws -> Bool { true }
    func elapsed() async throws -> Int {
        guard !statusLost else { throw TetherError("Lost timer") }
        return seconds
    }
    func start() async throws -> Int {
        if demo.active { overlapped = true }
        checkingStandby = true
        defer { checkingStandby = false }
        if pausePreflight { try await Task.sleep(for: .seconds(5)) }
        starts += 1
        seconds = 1
        return seconds
    }
    func stop() async throws {
        if demo.active { overlapped = true }
        stops += 1
        seconds = 0
    }
}

@MainActor private func checkTetherController(_ check: (String, Bool) -> Void) async {
    let controller = TetherController()
    let probe = TetherProbe()
    var created = false
    let model = TetherModel(name: "Offline", setup: "", make: { created = true; return probe })
    controller.connect(model, demo: true, preview: false)
    controller.connect(model, demo: false)
    let ready = await waitForCamera { controller.phase == .ready }
    check("Demo and duplicate connection requests skip the driver factory",
          ready && controller.demo && !created && !controller.wantsPreview)
    await controller.shutdown()

    // Every connection below uses only the in-memory probe.
    probe.seconds = 17
    controller.connect(model, demo: false)
    let observing = await waitForCamera { controller.phase == .ready }
    check("A positive timer on connection suppresses preview, settings and duplicate start",
          observing && (controller.recordingSince?.timeIntervalSinceNow ?? 0) <= -17 &&
          controller.frames.image == nil && !probe.demo.active && probe.reads == 0 && probe.starts == 0)
    let duplicate: Void? = try? await controller.record(true)
    await controller.shutdown()
    check("Closing leaves an externally started movie alone",
          duplicate == nil && probe.seconds == 17 && probe.stops == 0 && probe.closes == 1)

    probe.seconds = 0
    controller.connect(model, demo: false)
    guard await waitForCamera({ controller.frames.image != nil }),
          let iso = controller.values.first(where: { $0.id == "iso" }) else {
        check("The probe opens a preview", false)
        await controller.shutdown()
        return
    }
    probe.confirm = false
    let rejected = try? await controller.set(iso, to: "400")
    check("An unconfirmed write fails and preview recovers", await waitForCamera {
        rejected == nil && controller.values.contains(iso) && probe.demo.active && controller.frames.image != nil
    })
    probe.confirm = true
    let applied = try? await controller.set(iso, to: "400")
    let stale = try? await controller.set(iso, to: "200")
    check("Settings wait for preview to stop, verify readback and reject stale controls", await waitForCamera {
        applied == "400" && stale == nil && probe.demo.active && controller.frames.image != nil
    })
    probe.pausePreflight = true
    let preflight = Task { try await controller.record(true) }
    let waiting = await waitForCamera { probe.checkingStandby }
    preflight.cancel()
    let started: Void? = try? await preflight.value
    check("Cancelling standby checks prevents the trigger and resumes preview", await waitForCamera {
        waiting && started == nil && !probe.checkingStandby && probe.starts == 0 &&
        controller.recordingSince == nil && controller.transition == nil && controller.frames.image != nil
    })
    probe.pausePreflight = false
    do {
        try await controller.record(true)
        check("Movie start waits for the active stream to stop",
              !probe.overlapped && probe.starts == 1 && !probe.demo.active && controller.frames.image == nil)
        try await controller.record(false)
        check("Movie stop restarts the requested preview", await waitForCamera {
            !probe.overlapped && probe.stops == 1 && probe.demo.active && controller.frames.image != nil
        })
    } catch { check("Controller movie cycle", false) }
    await controller.shutdown()
    check("Shutdown drains preview before closing the session",
          !probe.overlapped && !probe.demo.active && probe.closes == 2 && controller.phase == .idle &&
          controller.frames.image == nil && !controller.supportsPreview && !controller.wantsPreview &&
          !controller.canRecord && controller.recordingSince == nil && controller.values.isEmpty && !controller.applying)

    probe.controls = false
    controller.connect(model, demo: false)
    let readOnly = await waitForCamera { controller.phase == .ready }
    let movie: Void? = try? await controller.record(true)
    let edit = try? await controller.set(iso, to: "800")
    check("Missing movie, preview and write capabilities stay unavailable",
          readOnly && !controller.canRecord && !controller.supportsPreview && controller.frames.image == nil &&
          controller.values.first?.choices.isEmpty == true && movie == nil && edit == nil)
    await controller.shutdown()

    probe.observeOnly = true
    probe.seconds = 30
    let priorReads = probe.reads
    controller.connect(model, demo: false)
    check("A timer-only camera reports a take without enabling movie control", await waitForCamera {
        controller.recordingSince != nil && !controller.canRecord && probe.reads == priorReads
    })
    probe.statusLost = true
    check("Dropping the timer retains uncertainty past teardown", await waitForCamera {
        controller.phase == .idle && controller.recordingUnknown && controller.recordingSince == nil
    })
    controller.connect(model, demo: true)
    check("A demo cannot clear unknown recording status", controller.phase == .idle && controller.recordingUnknown)
    probe.statusLost = false
    probe.seconds = 0
    controller.connect(model, demo: false)
    check("Fresh status reconciles a lost take before readings resume", await waitForCamera {
        controller.phase == .ready && !controller.recordingUnknown && probe.reads > priorReads
    })
    await controller.shutdown()
}

/// A new read-only provider and two indistinguishable menus exercise the
/// registration boundary without using USB or launching any subprocess.
@MainActor private func checkAdditionalCamera(_ check: (String, Bool) -> Void) async {
    let camera = Camera(frames: FrameStore())
    let probe = TetherProbe()
    let model = TetherModel(name: "Fixture", setup: "", make: { probe })
    let source = CameraSource(id: "test.fixture", name: model.name, model: model)
    await camera.select(source)
    guard await waitForCamera({ camera.isReady }), let first = camera.row("iso"),
          let edit = try? camera.cameraSnapshot.request(key: "iso", value: .iso(400)) else {
        check("Typed camera snapshot is available", false)
        await camera.finish()
        return
    }
    check("Typed ISO matches the active native readout",
          edit.expected?.value == .auto && edit.target.token == "400" && first.choices.contains("400"))
    let previous = camera.sessionID
    await camera.select(source)
    let connected = await waitForCamera { camera.isReady }
    let stale = try? await camera.set(first, to: "400")
    let staleTyped = try? await camera.apply(edit)
    check("Identical menus from an older session cannot write",
          connected && previous != camera.sessionID && stale == nil && staleTyped == nil && probe.writes == 0)
    probe.controls = false
    await camera.select(source)
    let readOnly = await waitForCamera { camera.isReady }
    let denied = try? await camera.setExact(.iso, to: "400")
    check("A new registered read-only camera needs no preview or recording path",
          readOnly && camera.value(.iso) == "Auto" && camera.options(.iso).isEmpty && denied == nil &&
          probe.writes == 0 && !camera.supportsPreview && !camera.canRecord && camera.frames.colour == .neutral)
    await camera.finish()
}
