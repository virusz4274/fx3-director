import AppKit
import StudioCore

extension Director {
    private var cardStopMessage: String {
        camera.demo ? "Demo ended. No video was saved."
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
            log(take.record)
            return take.record
        } catch {
            if take.phase == .stopping { take.uncertain() }
            log(take.record)
            throw error
        }
    }

    func cleanupTimedTake() async {
        guard let take = runningTake else { return }
        runningTake = nil
        do { _ = try await Task { try await self.end(take, cancelled: true) }.value }
        catch { say(.problem, error.localizedDescription) }
    }

    func runShot(directed: Bool = true) {
        guard let route = selectedRoute else { say(.problem, "Check the recording destination."); return }
        let plan = TakeCoordinator(route: route, owner: directed ? .directed : .timed,
                                   shotID: shot?.id, title: shot?.title ?? "Take")
        let length = (shot?.duration ?? 15) + 2
        guard (3...602).contains(length) else { say(.problem, "Check the shot duration."); return }
        start("Setting up the shot") { [self] in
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
            for n in stride(from: 5, to: 0, by: -1) {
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
                try await Task.sleep(until: began.advanced(by: .seconds(length * interval)), clock: .continuous)
                guard take.stillRecording(observed(route.destination)) else { throw TakeCoordinator.Failure.interrupted }
                if directed, interval < 1, let stamp = frames.stamp, stamp.source == preview,
                   stamp.captured >= began, let image = frames.graded { samples.append(image) }
            }
            takeSince = nil
            runningTake = nil
            var record = try await end(take)
            if persists && !obs.active { NSSound(named: "Glass")?.play() }
            if let id = record.shotID, shot?.id == id, !camera.demo || !persists { script?.shots[shotIndex].takes += 1 }
            say(.change, route.destination == .card
                ? cardStopMessage
                : "Take marked at \(record.offset ?? 0)s. OBS is still recording.")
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
            if review.keep, let id = record.shotID, shot?.id == id, let count = script?.shots.count {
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
                        if destination == .card { try await camera.stopRecording(); path = nil }
                        else { path = try await obs.stopRecording() }
                    }
                    if destination == .card {
                        say(.change, cardStopMessage)
                    } else if let path {
                        say(.change, "Saved \((path as NSString).lastPathComponent)")
                        if cleaner.auto && !obs.format.isPublic { cleaner.add([URL(fileURLWithPath: path)]) }
                    }
                } catch { say(.problem, error.localizedDescription) }
            }
            return
        }
        guard let route = selectedRoute else { say(.problem, "Check the selected recording destination."); return }
        let plan = TakeCoordinator(route: route, owner: .manual, shotID: shot?.id, title: shot?.title ?? "Take")
        start("Starting") { [self] in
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
                let current = observed(take.route.destination)
                guard !take.stillRecording(current) else { continue }
                manualTake = nil
                var finished = take
                _ = try? finished.requestStop(current, at: Date())
                log(finished.record)
                return
            }
        }
    }
}
