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
            guard take.record.shotID == shot?.id, manualTakeWithMarkers != take.record.id,
                  suppressedManualOBSClock != take.record.id else { return nil }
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
            : "Camera recording stopped. Check the clip and sound on the card."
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
        guard canStartTake else { return nil }
        return observed(canJoinOBSSection || targetsOBS ? .obs : .card)
    }

    /// Observe published recorder state only. No driver poll, device command,
    /// synchronous file write or recorder interlock is added to Stop.
    func startObservedTakeMonitor() {
        observationMonitor = Task { [weak self] in
            while !Task.isCancelled {
                if let director = self { director.observeExternalTakes() } else { return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    func observeExternalTakes() {
        let selected = shot.map { ObservedTakeTracker.Selection(id: $0.id, title: $0.title) }
        let cameraRoute = observed(.card)
        // Camera-only demo does not make a connected OBS instance simulated.
        // Do not label real external OBS activity as a no-video demo take.
        // An observation already in progress becomes unknown and an already
        // rolling OBS is not re-adopted when the camera leaves demo.
        let obsRoute = persists && camera.demo ? nil : observed(.obs)
        let cameraOwned = cameraRoute.map { current in
            manualTake?.stillRecording(current) == true || runningTake?.stillRecording(current) == true
        } ?? false
        let obsOwned = obsRoute.map { current in
            manualTake?.stillRecording(current) == true ||
                (runningTake?.route.since == nil && runningTake?.stillRecording(current) == true)
        } ?? false
        let now = Date()
        let cameraEvent = observedCameraTake.observe(cameraRoute, blocked: recorderBusy || camera.busy,
                                                     owned: cameraOwned, selection: selected, at: now)
        let obsEvent = observedOBSTake.observe(obsRoute, blocked: recorderBusy || obs.commandInFlight,
                                              owned: obsOwned, selection: selected, at: now)
        for record in [cameraEvent, obsEvent].compactMap({ $0 }) {
            // Capture origin at first observation; late callbacks keep it.
            captureAttemptOrigin(record)
            recordAttempt(record)
        }
    }

    /// Link a section only to the exact currently observed enclosing OBS file.
    func continuousOBSParent(for route: RecordingRoute) -> UUID? {
        guard route.destination == .obs else { return nil }
        if let take = manualTake, take.stillRecording(route) { return take.record.id }
        if let take = observedOBSTake.active, take.stillRecording(route) { return take.record.id }
        return nil
    }

    /// Only a known stream-only job may overlap an independently confirmed
    /// camera Stop. Unknown OBS work and recorder-owning jobs stay interlocked.
    var canStopConfirmedCamera: Bool {
        guard !recorderBusy, !camera.busy, camera.canRecord, camera.recording else { return false }
        return !obs.commandInFlight || (obs.commandKind == .stream && hasIndependentStreamJob)
    }

    /// If the camera tally is unknown, the normal Stop deliberately refuses
    /// to command it. A separately confirmed OBS recording can still be
    /// stopped explicitly without guessing or sending a camera command.
    var separateOBSStopRoute: RecordingRoute? {
        guard camera.recording, camera.recordingUnknown, !recorderBusy, !obs.commandInFlight,
              obs.recording, let route = observed(.obs), route.since != nil else { return nil }
        return route
    }

    /// The caller captures both recorder identities and the camera's last
    /// reported start. Recheck after scheduling; OBS itself refreshes and
    /// verifies its start again before issuing its one StopRecord request.
    func stopOBSSeparately(_ expected: RecordingRoute, cameraSince: Date) async {
        guard !Task.isCancelled, separateOBSStopRoute == expected,
              camera.recordingSince == cameraSince else { return }
        recorderBusy = true
        defer { recorderBusy = false }
        do {
            let path: String?
            if let take = manualTake, take.stillRecording(expected) {
                manualTake = nil
                takeMonitor?.cancel()
                path = try await end(take, explicit: true).outputPath
            } else {
                path = try await obs.stopRecording()
            }
            guard let stopped = observed(.obs), expected.sameRecorder(as: stopped), stopped.since == nil else {
                throw TakeCoordinator.Failure.uncertain
            }
            let message = path.map { "Saved \(($0 as NSString).lastPathComponent)" }
                ?? "OBS recording ended. Check the file in OBS."
            showOutcome(message, on: stopped)
            if camera.recordingUnknown {
                say(.problem, camera.isPhone
                    ? "OBS recording stopped. Check recording on the phone."
                    : "OBS recording stopped. Check recording on the camera.")
            }
            if let path, cleaner.auto && !obs.format.isPublic { cleaner.add([URL(fileURLWithPath: path)]) }
        } catch {
            say(.problem, error.localizedDescription)
        }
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
            showOutcome("Timed section ended about \(offset)s into the OBS recording. OBS keeps recording; no OBS marker was added.", on: current)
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
        recordAttempt(finished.record)
        return false
    }

    /// A failed disk write must not interrupt a recorder command. Keep the
    /// current evidence visible in memory and surface the persistence warning.
    func recordAttempt(_ record: TakeRecord) {
        let origin = attemptOrigin(record)
        restoreDemoIfNeeded()
        let previous = historyProblem
        guard acceptsAttemptCallback(record) else { return }
        if persists && origin == .live && camera.demo {
            recordLiveAttemptDuringDemo(record)
        } else {
            preserveBeforeDemo()
            historyStore.record(record, persist: persists && origin == .live)
            publishShotHistory()
        }
        announceHistoryProblem(after: previous)
    }

    func announceHistoryProblem(after previous: String?) {
        if previous != historyProblem, let problem = historyProblem,
           problem.contains(ShotHistoryStore.unverifiedUpdateMessage) || problem.contains(TakeJournal.cleanupWarning) {
            say(.problem, problem)
        }
    }

    /// Feedback belongs to the take evidence. Only an explicit checklist
    /// action can decide that a shot is done or select another shot.
    func recordReview(_ review: Review, for result: TakeRecord) {
        guard acceptsAttemptCallback(result) else { return }
        var record = result
        record.review = ([review.note] + review.fixes).joined(separator: "\n")
        record.keep = review.keep
        recordAttempt(record)
        say(.director, review.note)
        review.fixes.forEach { say(.change, "Next take: \($0)") }
    }

    func arm(_ plan: TakeCoordinator) async throws -> TakeCoordinator {
        var take = plan
        let start = try take.arm(current: selectedRoute, cancelled: Task.isCancelled)
        let destination = plan.route.destination
        try reserveAttempt(take.record)
        let simulatedNow = !persists || camera.demo
        guard !Task.isCancelled, selectedRoute == plan.route, shot?.id == plan.record.shotID,
              (attemptOrigin(plan.record) == .simulated) == simulatedNow else { throw TakeCoordinator.Failure.stale }
        recorderBusy = true
        defer { recorderBusy = false }
        recordAttempt(take.record)
        do {
            // Once a command is submitted let its driver complete verification
            // even if the job is cancelled. Cleanup checks the observed owner.
            if start {
                if destination == .card { try await camera.startRecording() }
                else { try await Task { try await obs.startRecording() }.value }
            }
            try take.confirm(observed(destination), at: Date(), offset: destination == .obs ? obs.seconds : nil)
            recordAttempt(take.record)
            return take
        } catch {
            take.uncertain()
            recordAttempt(take.record)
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
            recordAttempt(take.record)
            countCompletedTake(take)
            return take.record
        } catch {
            if take.phase == .stopping { take.uncertain() }
            recordAttempt(take.record)
            throw error
        }
    }

    /// A manual recording belongs to the shot selected when it began. A
    /// continuous OBS file with a counted section for that shot is not an
    /// additional take; sections on other shots do not suppress its count.
    func countCompletedTake(_ take: TakeCoordinator) {
        let record = take.record
        guard record.outcome == .stopped || record.outcome == .marked else { return }
        guard acceptsAttemptCallback(record) else { return }
        if record.outcome == .marked, let manualTake, manualTake.stillRecording(take.route) {
            manualTakeWithMarkers = manualTake.record.id
            if let id = record.shotID, manualTake.record.shotID == id {
                manualTakeWithSameShotMarkers = manualTake.record.id
            }
        }
        guard record.id != manualTakeWithSameShotMarkers, let id = record.shotID else { return }
        do { try incrementCompletedTake(for: id, record: record) }
        catch { say(.problem, error.localizedDescription) }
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
        let selected = shot
        let ledgerID: UUID?
        do { ledgerID = try prepareTakeLedger(for: selected?.id) }
        catch { say(.problem, error.localizedDescription); return }
        guard selectedRoute == route, shot?.id == selected?.id else { say(.problem, "The shot or recording destination changed."); return }
        let parent = continuousOBSParent(for: route)
        let plan = TakeCoordinator(route: route, owner: directed ? .directed : .timed,
                                   shotID: selected?.id, title: selected?.title ?? "Take", parentTakeID: parent,
                                   shotLedgerID: ledgerID)
        captureAttemptOrigin(plan.record)
        let length = timedShotDuration + Double(Self.extraShotSeconds)
        guard (3...602).contains(length) else { say(.problem, "Check the shot duration."); return }
        start("Setting up the shot") { [self] in
            takeFeedback = nil
            // Track a timed section locally without running an automatic setup
            // over a live recording or writing a marker into OBS.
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
            // From the start command through the take handoff and cleanup,
            // explicit Stop must not race this job's own recorder command.
            taskMayOwnRecorder = true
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
            let record = try await end(take)
            // The remaining review does not own or command the recorder.
            taskMayOwnRecorder = false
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
            recordReview(review, for: record)
        }
    }

    func toggleRecord() {
        guard !recorderBusy else { return }
        if camera.recording || obs.recording {
            let destination: RecordingRoute.Destination = camera.recording ? .card : .obs
            guard destination == .card || !obs.commandInFlight else { return }
            guard let current = observed(destination), current.since != nil else {
                say(.problem, "Check the recorder directly. Its status is uncertain.")
                return
            }
            guard destination != .card || canStopConfirmedCamera else { return }
            let job = task
            let mustWaitForRecorderJob = taskMayOwnRecorder
            let ownedCard = destination == .card && (runningTake?.stillRecording(current) == true)
            if busy != nil && !(destination == .card && hasIndependentStreamJob) { stopEverything() }
            if ownedCard { return }
            Task {
                // A cancelled look, format or other preparing job can remain
                // suspended indefinitely. Only await a job that may still
                // issue or clean up a recorder command.
                if mustWaitForRecorderJob { await job?.value }
                guard !recorderBusy, observed(destination) == current,
                      destination == .card ? canStopConfirmedCamera : !obs.commandInFlight else { return }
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
        guard !obs.commandInFlight else { return }
        guard let route = selectedRoute else { say(.problem, "Check the selected recording destination."); return }
        let selected = shot
        let ledgerID: UUID?
        do { ledgerID = try prepareTakeLedger(for: selected?.id) }
        catch { say(.problem, error.localizedDescription); return }
        guard selectedRoute == route, shot?.id == selected?.id else { say(.problem, "The shot or recording destination changed."); return }
        let plan = TakeCoordinator(route: route, owner: .manual, shotID: selected?.id,
                                   title: selected?.title ?? "Take", shotLedgerID: ledgerID)
        captureAttemptOrigin(plan.record)
        start("Starting") { [self] in
            takeFeedback = nil
            if route.destination == .obs, obs.format == .call, !Voice.onHeadphones {
                say(.problem, "Use headphones to keep the caller’s voice out of your microphone.")
            }
            taskMayOwnRecorder = true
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
