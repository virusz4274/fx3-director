import AppKit
import StudioCore

extension Director {
    static let countdownSeconds = 5
    static let extraShotSeconds = 2
    var timedShotDuration: Double { shot?.duration ?? 15 }

    /// Read the take clock without starting a recorder or a separate reader.
    /// In continuous OBS recordings, each marked section has its own start.
    var shotScrollStart: Date? {
        guard countdown == nil else { return nil }
        if let take = runningTake {
            guard take.record.shotID == shot?.id, take.stillRecording(observed(take.record.destination)) else { return nil }
            return takeSince
        }
        if let take = manualTake, take.stillRecording(observed(take.record.destination)) {
            guard take.record.shotID == shot?.id, manualTakeWithMarkers != take.record.id else { return nil }
            return take.record.started
        }
        // A take started on the camera body also drives the preview.
        // Wait for arm() to confirm app-started takes before running the reader.
        guard !recorderBusy else { return nil }
        return observed(.card)?.since
    }

    private var cardStopMessage: String {
        camera.demo ? "Demo ended. No video was saved."
            : camera.isPhone ? "Phone recording stopped. Check the clip and sound in Blackmagic Camera."
            : "Camera timer stopped. Check the clip and sound on the card."
    }

    private func observed(_ destination: RecordingRoute.Destination) -> RecordingRoute? {
        switch destination {
        case .card:
            guard camera.isReady, !camera.recordingUnknown else { return nil }
            return .init(destination: .card, camera: camera.sessionID, recorder: camera.sessionID,
                         format: "", since: camera.recordingSince)
        case .obs:
            guard obs.isReady, !obs.recordingUnknown else { return nil }
            return .init(destination: .obs, camera: camera.sessionID, recorder: obs.sessionID,
                         format: obs.format.rawValue, since: obs.recordingSince)
        }
    }

    private var selectedRoute: RecordingRoute? {
        canStartTake ? observed(targetsOBS ? .obs : .card) : nil
    }

    /// Keep the outcome visible through a review or a continuous OBS recording.
    /// History only describes what happened. Live state belongs to the recorder.
    private func showOutcome(_ text: String, on route: RecordingRoute) {
        let note = Note(kind: .take, text: text)
        notes.append(note)
        takeFeedback = (note, route)
    }

    var currentTakeNote: Note? {
        guard let feedback = takeFeedback, !uncertain,
              observed(feedback.route.destination) == feedback.route else { return nil }
        return feedback.note
    }

    var activityNote: Note? {
        if let last = notes.last, last.kind == .problem { return last }
        if let result = currentTakeNote { return result }
        guard busy == nil, !isRecording, let last = notes.last,
              last.kind != .take, last.kind != .you else { return nil }
        return last
    }

    func reportTakeResult(_ take: TakeCoordinator) {
        let result = take.record
        guard let current = observed(result.destination), take.route.sameRecorder(as: current) else {
            say(.problem, TakeCoordinator.Failure.uncertain.localizedDescription)
            return
        }
        switch result.outcome {
        case .marked:
            guard let offset = result.offset, current.since != nil,
                  take.route.since == nil || take.route.since == current.since else { return }
            showOutcome("Timed section marked in OBS at \(offset)s.", on: current)
        case .stopped, .cancelled:
            if result.destination == .card, current.since == nil {
                showOutcome(cardStopMessage, on: current)
            }
        case .interrupted:
            if current.since != nil {
                say(.problem, TakeCoordinator.Failure.interrupted.localizedDescription)
            } else if result.destination == .card {
                showOutcome(camera.demo || camera.isPhone ? cardStopMessage : "Take ended on the camera. Check the clip and sound on the card.", on: current)
            } else {
                showOutcome("OBS recording ended. Check the file in OBS.", on: current)
            }
        default: break
        }
    }

    /// Observing the original recorder go idle is different from losing its
    /// connection or seeing a replacement take. Never send Stop on this path.
    private func stillRecording(_ take: TakeCoordinator) -> Bool {
        let current = observed(take.route.destination)
        guard !take.stillRecording(current) else { return true }
        var finished = take
        _ = try? finished.requestStop(current, at: Date())
        reportTakeResult(finished)
        log(finished.record)
        return false
    }

    private func log(_ record: TakeRecord) {
        guard persists && !camera.demo else { return }
        do { try journal.write(record) }
        catch { say(.problem, "Could not update the local take log. Check Application Support.") }
    }

    private func arm(_ plan: TakeCoordinator) async throws -> TakeCoordinator {
        var take = plan
        let start = try take.arm(current: selectedRoute, cancelled: Task.isCancelled)
        let destination = plan.route.destination
        recorderBusy = true
        defer { recorderBusy = false }
        if take.record.shotID != nil { save() }
        log(take.record)
        do {
            // Once a command is submitted let its driver complete verification
            // even if the job is cancelled. Cleanup checks the observed owner.
            if start {
                if destination == .card { try await camera.startRecording() }
                else { try await Task { try await obs.startRecording() }.value }
            }
            try take.confirm(observed(destination), at: Date(), offset: destination == .obs ? obs.seconds : nil)
            log(take.record)
            return take
        } catch {
            take.uncertain()
            log(take.record)
            throw error
        }
    }

    @discardableResult private func end(_ original: TakeCoordinator, explicit: Bool = false,
                                        cancelled: Bool = false) async throws -> TakeRecord {
        recorderBusy = true
        defer { recorderBusy = false }
        var take = original
        let destination = take.route.destination
        do {
            if try take.requestStop(observed(destination), at: Date(), explicit: explicit, cancelled: cancelled) {
                let path: String?
                if destination == .card {
                    try await camera.stopRecording()
                    path = nil
                } else {
                    path = try await obs.stopRecording()
                }
                try take.confirmStop(observed(destination), at: Date(), path: path, cancelled: cancelled)
            }
            reportTakeResult(take)
            log(take.record)
            countCompletedTake(take)
            return take.record
        } catch {
            if take.phase == .stopping { take.uncertain() }
            log(take.record)
            throw error
        }
    }

    /// A manual recording belongs to the shot selected when it began. A
    /// continuous OBS file with counted sections is not an additional take.
    func countCompletedTake(_ take: TakeCoordinator) {
        let record = take.record
        guard record.outcome == .stopped || record.outcome == .marked,
              !camera.demo || !persists else { return }
        if record.outcome == .marked, let manualTake, manualTake.stillRecording(take.route) {
            manualTakeWithMarkers = manualTake.record.id
        }
        guard record.id != manualTakeWithMarkers, let id = record.shotID,
              let index = script?.shots.firstIndex(where: { $0.id == id }),
              let count = script?.shots[index].takes else { return }
        // The script loader rejects Int.max. Keep the last readable count.
        guard count < Int.max - 1 else {
            say(.problem, "This shot has reached the take count limit. Its saved count is unchanged.")
            return
        }
        script?.shots[index].takes = count + 1
    }

    func cleanupTimedTake() async {
        guard let take = runningTake else { return }
        runningTake = nil
        guard stillRecording(take) else { return }
        do { _ = try await Task { try await self.end(take, cancelled: true) }.value }
        catch { say(.problem, error.localizedDescription) }
    }

    func runShot(directed: Bool = true) {
        if directed, let issue = advisor.setupIssue(for: .look) { say(.problem, issue); return }
        guard let route = selectedRoute else { say(.problem, "Check the recording destination."); return }
        let plan = TakeCoordinator(route: route, owner: directed ? .directed : .timed,
                                   shotID: shot?.id, title: shot?.title ?? "Take")
        let length = timedShotDuration + Double(Self.extraShotSeconds)
        guard (3...602).contains(length) else { say(.problem, "Check the shot duration."); return }
        start("Setting up the shot") { [self] in
            takeFeedback = nil
            // A continuous OBS recording can receive a timed marker without
            // running an automatic setup over a live recording.
            if directed && route.since == nil {
                var ready = false
                for pass in 1...3 {
                    let look = try await lookOnce(pass == 1 ? nil : "Check the previous changes. Only correct remaining issues.")
                    ready = look.ready
                    if look.changes.isEmpty && look.lights.isEmpty { break }
                    try await Task.sleep(for: .seconds(1))
                }
                guard ready else { throw CameraError("Check the suggested fixes before recording.") }
                try await voice.finish()
            }
            for n in stride(from: Self.countdownSeconds, to: 0, by: -1) {
                countdown = n
                if persists && !obs.active { NSSound(named: "Tink")?.play() }
                try await Task.sleep(for: .seconds(1))
            }
            countdown = nil
            busy = "Recording"
            let take = try await arm(plan)
            runningTake = take
            takeSince = take.record.started
            let began = ContinuousClock.now
            let preview = frames.stamp?.source
            var samples: [CGImage] = []
            for interval in [0.2, 0.5, 0.8, 1.0] {
                // Check published state between samples so a body stop during
                // a long take is noticed without asking the device to poll more.
                let sampleTime = began.advanced(by: .seconds(length * interval))
                repeat {
                    let next = min(sampleTime, ContinuousClock.now.advanced(by: .milliseconds(500)))
                    try await Task.sleep(until: next, clock: .continuous)
                    guard stillRecording(take) else { runningTake = nil; return }
                } while ContinuousClock.now < sampleTime
                if directed, interval < 1, let stamp = frames.stamp, stamp.source == preview,
                   stamp.captured >= began, let image = frames.graded { samples.append(image) }
            }
            takeSince = nil
            runningTake = nil
            var record = try await end(take)
            if persists && !obs.active { NSSound(named: "Glass")?.play() }
            try Task.checkCancellation()
            guard directed, !samples.isEmpty, camera.sessionID == route.camera else { return }
            busy = "Reviewing the take"
            let review = try await advisor.ask(Review.self, task: .review, system: system, text: """
            \(context)
            These \(samples.count) stills are from the recorded take. Judge exposure, framing, eyeline and expression.
            Say whether to keep it or go again.
            """, images: samples, schema: Self.reviewSchema)
            try Task.checkCancellation()
            guard route.camera == camera.sessionID else { return }
            record.review = ([review.note] + review.fixes).joined(separator: "\n")
            record.keep = review.keep
            log(record)
            say(.director, review.note)
            review.fixes.forEach { say(.change, "Next take: \($0)") }
            if review.keep, !camera.demo || !persists, let id = record.shotID, shot?.id == id, let count = script?.shots.count {
                script?.shots[shotIndex].good = true
                if shotIndex + 1 < count { shotIndex += 1 }
            }
        }
    }

    func toggleRecord() {
        guard !recorderBusy, !obs.commandInFlight else { return }
        if camera.recording || obs.recording {
            let destination: RecordingRoute.Destination = camera.recording ? .card : .obs
            guard let current = observed(destination), current.since != nil else {
                say(.problem, "Check the recorder directly. Its status is uncertain.")
                return
            }
            let job = task
            let ownedCard = destination == .card && runningTake != nil
            if busy != nil { stopEverything() }
            if ownedCard { return }
            Task {
                await job?.value
                guard !recorderBusy, observed(destination) == current else { return }
                do {
                    let path: String?
                    if let take = manualTake, take.stillRecording(current) {
                        manualTake = nil
                        takeMonitor?.cancel()
                        path = try await end(take, explicit: true).outputPath
                    } else {
                        // An explicit Stop can end a body-started take. No job
                        // cleanup or timer can reach this path.
                        recorderBusy = true
                        defer { recorderBusy = false }
                        if destination == .card {
                            try await camera.stopRecording()
                            guard let stopped = observed(.card), current.sameRecorder(as: stopped), stopped.since == nil
                            else { throw TakeCoordinator.Failure.uncertain }
                            showOutcome(cardStopMessage, on: stopped)
                            path = nil
                        } else { path = try await obs.stopRecording() }
                    }
                    if destination == .obs {
                        guard let stopped = observed(.obs), current.sameRecorder(as: stopped), stopped.since == nil
                        else { throw TakeCoordinator.Failure.uncertain }
                        let message = path.map { "Saved \(($0 as NSString).lastPathComponent)" }
                        showOutcome(message ?? "OBS recording ended. Check the file in OBS.", on: stopped)
                        if let path, cleaner.auto && !obs.format.isPublic { cleaner.add([URL(fileURLWithPath: path)]) }
                    }
                } catch { say(.problem, error.localizedDescription) }
            }
            return
        }
        guard let route = selectedRoute else { say(.problem, "Check the selected recording destination."); return }
        let plan = TakeCoordinator(route: route, owner: .manual, shotID: shot?.id, title: shot?.title ?? "Take")
        start("Starting") { [self] in
            takeFeedback = nil
            if route.destination == .obs, obs.format == .call, !Voice.onHeadphones {
                say(.problem, "Use headphones to keep the caller’s voice out of your microphone.")
            }
            let take = try await arm(plan)
            if Task.isCancelled {
                _ = try await Task { try await self.end(take, cancelled: true) }.value
                return
            }
            manualTake = take
            monitor(take)
        }
    }

    /// Observe a manual take ending on the device, without sending another stop.
    private func monitor(_ take: TakeCoordinator) {
        takeMonitor?.cancel()
        takeMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, manualTake?.record.id == take.record.id else { return }
                guard !stillRecording(take) else { continue }
                manualTake = nil
                return
            }
        }
    }
}
