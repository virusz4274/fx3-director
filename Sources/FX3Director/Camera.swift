import Foundation
import ImageCaptureCore
import AppKit
import StudioCore

enum Link: Equatable {
    case searching, connecting(String), ready(String), problem(String)
}
struct CameraError: LocalizedError {
    let text: String
    init(_ t: String) { text = t }
    var errorDescription: String? { text }
}

@MainActor final class SonyCamera: NSObject, ObservableObject {
    @Published var link: Link = .searching
    @Published var props: [UInt16: SonyProp] = [:]
    @Published var recordingSince: Date?
    @Published var demo = false
    /// False when HDMI supplies the picture, so USB is left for control only.
    var wantsLiveView = true { didSet { if oldValue != wantsLiveView { previewGeneration = UUID() } } }
    private var previewGeneration = UUID()
    private(set) var sessionID = UUID()
    @Published private(set) var recordingUnknown = false
    @Published private(set) var changingMovie = false
    var onFuji: (() -> Void)?
    var onFirstScan: (() -> Void)?
    let frames: FrameStore

    private let browser = ICDeviceBrowser()
    private var device: ICCameraDevice?
    var localIdentity: String? { device?.uuidString }
    private var opening: ICCameraDevice?
    private var closing: ICCameraDevice?
    private var enumerating = false
    private var enabled = false
    private var openRequested = false
    private var lease: USBCameraLease?
    private var sending = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    private var timedOut = false
    private var notifiedFuji = false
    private var session: UInt64 = 0
    private var tid: UInt32 = 100
    private var loop: Task<Void, Never>?
    private var recovery: Task<Void, Never>?

    init(frames: FrameStore) { self.frames = frames; super.init() }

    var isReady: Bool { if case .ready = link { return true }; return false }
    var recording: Bool { props[Code.recState]?.current == 1 }
    var battery: Int? { props[Code.battery].map { Int($0.current) }.flatMap { (0...100).contains($0) ? $0 : nil } }
    var minutesLeft: Int? { props[Code.mediaTime].map { Int($0.current / 60) }.flatMap { $0 > 0 && $0 < 100_000 ? $0 : nil } }

    func value(_ s: Setting) -> String { props[s.code].map { s.label($0.current) } ?? "--" }
    func options(_ s: Setting) -> [String] {
        guard let p = props[s.code], p.writable else { return [] }
        var seen = Set<String>()
        return p.options.filter { s != .iso || ($0 >> 24) & 0xF == 0 }.map(s.label).filter { $0 != "--" && seen.insert($0).inserted }
    }

    // MARK: Connection

    func start(open: Bool = true) {
        guard !demo else { return }
        enabled = true
        openRequested = open
        if recovery == nil {
            recovery = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(6)) } catch { return }
                    guard let self, self.enabled, !Task.isCancelled else { return }
                    if case .problem = self.link, self.device != nil, !self.recordingUnknown,
                       !self.recording, !self.changingMovie { self.reconnect() }
                }
            }
        }
        if browser.isBrowsing { discover(); return }
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
        enumerating = true
        browser.start()
    }

    func reconnect() {
        guard !demo else { return }
        if !enabled { start(); return }
        openRequested = true
        reset()
        discover()
    }

    /// Keep discovery warm so returning to Sony doesn't require unplugging USB.
    func suspend() {
        enabled = false
        recovery?.cancel()
        recovery = nil
        reset()
        demo = false
    }

    func shutdown() {
        suspend()
        browser.delegate = nil
        if browser.isBrowsing { browser.stop() }
    }

    private func reset(removed: Bool = false) {
        if !demo && (recording || changingMovie) { recordingUnknown = true }
        sessionID = UUID()
        session &+= 1
        loop?.cancel()
        loop = nil
        let old = device
        device = nil
        old?.delegate = nil
        notifiedFuji = false
        props = [:]
        recordingSince = nil
        link = .searching
        if wantsLiveView, frames.colour == .sony { frames.clear() }
        // A pending open releases its own session when the callback arrives.
        if !removed, let old, old !== opening, old.hasOpenSession { release(old) }
        else if opening == nil, closing == nil { returnLease() }
    }

    private func returnLease() {
        lease?.release()
        lease = nil
    }

    func drain() async {
        suspend()
        let deadline = ContinuousClock.now + .seconds(6)
        while (opening != nil || closing != nil), ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        }
    }

    private func release(_ d: ICCameraDevice) {
        closing = d
        let finished: @MainActor @Sendable (Bool) -> Void = { [weak self] success in
            guard let self, self.closing === d else { return }
            guard success else {
                self.link = .problem("Check the Sony camera. USB closure could not be confirmed.")
                return
            }
            self.closing = nil
            self.returnLease()
            self.discover()
        }
        d.requestCloseSession(options: nil) { error in
            let success = error == nil
            DispatchQueue.main.async { finished(success) }
        }
    }

    static func supports(name: String?) -> Bool {
        guard let name else { return false }
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return ["ILME-FX3", "ILME-FX3A", "SONY ILME-FX3", "SONY ILME-FX3A",
                "SONY FX3", "SONY FX3A", "FX3", "FX3A"].contains(normalized)
    }

    private func discover() {
        guard enabled, !demo, !enumerating, device == nil, opening == nil, closing == nil else { return }
        let cameras = (browser.devices ?? []).compactMap { $0 as? ICCameraDevice }
        let matches = cameras.filter {
            $0.usbVendorID == 0x054C && Self.supports(name: $0.name)
                && $0.capabilities.contains(ICDeviceCapability.cameraDeviceCanAcceptPTPCommands.rawValue)
        }
        if matches.count > 1 {
            link = .problem("More than one FX3 is connected. Leave only the intended camera connected.")
        } else if let sony = matches.first {
            if openRequested { adopt(sony) }
            else { link = .searching }
        } else if !notifiedFuji, cameras.contains(where: { $0.usbVendorID == 0x04CB && $0.usbProductID == 0x02F7 }) {
            notifiedFuji = true
            onFuji?()
        }
    }

    private func adopt(_ d: ICCameraDevice) {
        guard enabled, device == nil, !demo else { return }
        guard !d.hasOpenSession else {
            link = .problem("The Sony camera is already in use. Close the other USB session and reconnect.")
            return
        }
        sessionID = UUID()
        do { lease = try USBCameraLease(device: DeviceID(d.uuidString ?? sessionID.uuidString)) }
        catch { link = .problem(error.localizedDescription); return }
        timedOut = false
        session &+= 1
        let ticket = session
        device = d
        opening = d
        d.delegate = self
        link = .connecting(d.name ?? "Camera")
        let opened: @MainActor @Sendable (Bool) -> Void = { [weak self] success in
            guard let self, self.opening === d else {
                if success, d.delegate == nil, d.hasOpenSession { d.requestCloseSession(options: nil) { _ in } }
                return
            }
            self.opening = nil
            guard self.enabled, self.session == ticket, self.device === d else {
                if success, d.hasOpenSession { self.release(d) }
                else { self.returnLease(); self.discover() }
                return
            }
            guard success, d.hasOpenSession else {
                self.device = nil
                d.delegate = nil
                self.returnLease()
                self.link = .problem("Couldn’t open the Sony camera. Check USB remote shooting mode and reconnect.")
                return
            }
            self.loop = Task { [weak self] in await self?.handshake(ticket) }
        }
        d.requestOpenSession(options: nil) { error in DispatchQueue.main.async { opened(error == nil) } }
    }

    private func checkSession(_ ticket: UInt64) throws {
        try Task.checkCancellation()
        guard ticket == session else { throw CancellationError() }
    }

    private func handshake(_ ticket: UInt64) async {
        guard ticket == session, let d = device else { return }
        let name = d.name ?? "Sony camera"
        do {
            _ = try await send(Op.sdioConnect, [1, 0, 0])
            _ = try await send(Op.sdioConnect, [2, 0, 0])
            for attempt in 1... {
                if let info = try? await send(Op.getExtDeviceInfo, [0x12C, 1]), info.count > 2 { break }
                if attempt == 10 { throw CameraError("no device info") }
                try await Task.sleep(for: .milliseconds(200))
            }
            _ = try await send(Op.sdioConnect, [3, 0, 0])
            for attempt in 1... {
                await refresh()
                try checkSession(ticket)
                if props[Setting.iso.code] != nil { break }
                if attempt == 10 { throw CameraError("no settings reported") }
                try await Task.sleep(for: .milliseconds(300))
            }
            // Give the computer control priority, where the body has that switch.
            if openRequested, !recording, !recordingUnknown,
               let p = props[Code.priority], p.writable, p.options.contains(1), p.current != 1 {
                _ = try? await send(Op.setProp, [UInt32(Code.priority)], out: p.encode(1))
            }
            try checkSession(ticket)
            link = .ready(name)
            run(ticket)
        } catch {
            guard ticket == session, !Task.isCancelled else { return }
            link = .problem("Found \(name), but it isn't accepting control. Set its USB mode to Remote Shooting (PC Remote), then press Reconnect.")
        }
    }

    private func run(_ ticket: UInt64) {
        loop = Task { [weak self] in
            var lastProps = Date.distantPast, failures = 0
            while !Task.isCancelled {
                guard let self, self.session == ticket, self.device != nil else { return }
                if Date().timeIntervalSince(lastProps) > 0.4 {
                    let ok = await self.refresh()
                    guard self.session == ticket, !Task.isCancelled else { return }
                    lastProps = Date()
                    failures = ok ? 0 : failures + 1
                    if failures > 8 { self.link = .problem("The camera stopped answering. Check the cable, then press Reconnect."); return }
                }
                let generation = self.previewGeneration
                let captured = ContinuousClock.now
                if self.wantsLiveView, let data = try? await self.send(Op.getObject, [Code.liveViewHandle]),
                   let jpg = PTP.jpeg(in: data), let img = await decodeJPEG(jpg) {
                    guard self.session == ticket, !Task.isCancelled else { return }
                    if self.wantsLiveView, generation == self.previewGeneration, self.frames.colour == .sony {
                        self.frames.push(img, source: .usb(self.sessionID), captured: captured)
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                } else {
                    try? await Task.sleep(for: .milliseconds(60))
                }
            }
        }
    }

    @discardableResult private func refresh() async -> Bool {
        let ticket = session
        guard let data = try? await send(Op.getAllProps, []), session == ticket, !Task.isCancelled else { return false }
        let p = PTP.parseProps(data)
        guard !p.isEmpty else { return false }
        setProps(p)
        return true
    }
    private func setProps(_ p: [UInt16: SonyProp]) {
        props = p
        guard let state = p[Code.recState]?.current, state == 0 || state == 1 else {
            recordingUnknown = true
            recordingSince = nil
            return
        }
        recordingUnknown = false
        if recording { if recordingSince == nil { recordingSince = Date() } } else { recordingSince = nil }
    }

    private func send(_ op: UInt16, _ params: [UInt32], out: Data? = nil,
                      onSend: CameraWriteCheck? = nil) async throws -> Data {
        try Task.checkCancellation()
        let ticket = session
        // A main actor can re-enter across await. Never interleave a poll with a
        // PTP command awaiting its response, even when a take is cancelled.
        if sending { await withCheckedContinuation { waiters.append($0) } }
        sending = true
        defer {
            if waiters.isEmpty { sending = false }
            else { waiters.removeFirst().resume() }
        }
        try checkSession(ticket)
        guard enabled, !timedOut, let device else { throw CameraError("The camera is not connected.") }
        if op == Op.setProp, recording || recordingUnknown { throw CameraError("Check recording on the camera.") }
        try onSend?()
        tid &+= 1
        let cmd = PTP.command(op, params, tid: tid)
        let result: Data = try await withCheckedThrowingContinuation { c in
            let once = Once()
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                if once.claim() {
                    if let self, self.session == ticket {
                        self.timedOut = true
                        if self.changingMovie || self.recording { self.recordingUnknown = true }
                        self.link = .problem("The camera didn't answer in time. Check USB and reconnect.")
                    }
                    c.resume(throwing: CameraError("The camera didn't answer in time."))
                }
            }
            device.requestSendPTPCommand(cmd, outData: out) { data, response, error in
                guard once.claim() else { return }
                if let error { return c.resume(throwing: error) }
                let r = [UInt8](response)
                let code = r.count >= 8 ? UInt16(r[6]) | UInt16(r[7]) << 8 : 0
                guard code == 0x2001 else { return c.resume(throwing: CameraError(String(format: "The camera refused (code 0x%04X).", code))) }
                c.resume(returning: data)
            }
        }
        try checkSession(ticket)
        return result
    }

    // MARK: Control

    /// Changes one setting and waits for the camera to report it back. Returns the value it really took.
    func set(_ s: Setting, to wanted: String, exact: Bool = false,
             onSend: CameraWriteCheck? = nil) async throws -> String {
        let ticket = session
        if recording || recordingUnknown { throw CameraError("Check recording before changing settings.") }
        if s == .kelvin, value(.wb) != "Kelvin" {
            guard !exact else { throw CameraError("Choose Kelvin white balance before temperature.") }
            _ = try await set(.wb, to: "Kelvin", onSend: onSend)
        }
        if s == .kelvin { // The kelvin control unlocks a moment after white balance switches.
            for _ in 0..<10 where props[s.code]?.writable != true {
                try await Task.sleep(for: .milliseconds(150))
                try checkSession(ticket)
            }
        }
        try checkSession(ticket)
        guard let p = props[s.code] else { throw CameraError("\(s.title) isn't available on this camera.") }
        guard let v = p.match(wanted, for: s), !exact || s.label(v) == wanted
        else { throw CameraError("\(s.title) can't be \(wanted) right now.") }
        if v == p.current { return s.label(v) }
        guard p.writable else { throw CameraError("\(s.title) is locked by the camera's current mode or lens.") }
        if demo {
            try onSend?()
            props[s.code]?.current = v
            if s == .wb { props[Setting.kelvin.code]?.writable = s.label(v) == "Kelvin" }
            return s.label(v)
        }
        _ = try await send(Op.setProp, [UInt32(s.code)], out: p.encode(v), onSend: onSend)
        for _ in 0..<14 {
            try await Task.sleep(for: .milliseconds(150))
            try checkSession(ticket)
            if props[s.code]?.current == v { return s.label(v) }
        }
        throw CameraError("\(s.title) stayed at \(value(s)); the camera didn't accept \(s.label(v)).")
    }

    // Start and stop run detached from the caller, so cancelling a take can't abandon a half-pressed button.
    func startRecording() async throws {
        let ticket = session
        try Task.checkCancellation()
        changingMovie = true
        defer { changingMovie = false }
        do { try await Task { try await self.beginRecording(ticket) }.value }
        catch { recordingUnknown = true; throw error }
    }
    func stopRecording() async throws {
        let ticket = session
        changingMovie = true
        defer { changingMovie = false }
        do { try await Task { try await self.endRecording(ticket) }.value }
        catch { recordingUnknown = true; throw error }
    }

    private func beginRecording(_ ticket: UInt64) async throws {
        try checkSession(ticket)
        if recording { return }
        guard isReady else { throw CameraError("Connect the FX3 by USB first.") }
        if demo { props[Code.recState]?.current = 1; recordingSince = Date(); return }
        try await button(2)
        if try await waitFor(recording: true, ticket) { return }
        try await button(1)
        if try await waitFor(recording: true, ticket) { return }
        throw CameraError("The camera didn't start recording. Check the card and that it's in movie mode.")
    }

    private func endRecording(_ ticket: UInt64) async throws {
        try checkSession(ticket)
        if !recording { return }
        if demo { props[Code.recState]?.current = 0; recordingSince = nil; return }
        // Some bodies stop on release, others need a second full press.
        try await button(1)
        if try await waitFor(recording: false, ticket) { return }
        try await button(2)
        try await Task.sleep(for: .milliseconds(200))
        try checkSession(ticket)
        try await button(1)
        if try await waitFor(recording: false, ticket) { return }
        throw CameraError("The camera is still recording. Press REC on the camera to stop it.")
    }
    private func button(_ v: UInt16) async throws {
        _ = try await send(Op.control, [UInt32(Code.movieButton)], out: withUnsafeBytes(of: v.littleEndian) { Data($0) })
    }
    private func waitFor(recording want: Bool, _ ticket: UInt64) async throws -> Bool {
        for _ in 0..<15 {
            try checkSession(ticket)
            if !recordingUnknown, recording == want { return true }
            try await Task.sleep(for: .milliseconds(150))
        }
        try checkSession(ticket)
        if recordingUnknown { throw CameraError("Check recording on the camera before continuing.") }
        return recording == want
    }

    // MARK: Demo

    func startDemo() {
        suspend()
        demo = true; recordingSince = nil
        props = Demo.props()
        link = .ready("Demo camera")
        loop = Task { [weak self] in
            var n = 0
            while !Task.isCancelled {
                guard let self, self.demo else { return }
                if self.wantsLiveView, self.frames.colour == .sony,
                   let i = Demo.frame(self, tick: n) { self.frames.push(i, source: .usb(self.sessionID)) }
                n += 1
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
    func stopDemo() {
        guard demo else { return }
        suspend()
        start()
    }
}

final class Once: @unchecked Sendable {
    private let l = NSLock(); private var done = false
    func claim() -> Bool { l.lock(); defer { l.unlock() }; if done { return false }; done = true; return true }
}

func decodeJPEG(_ d: Data) async -> CGImage? {
    await Task.detached {
        guard let s = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(s, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }.value
}

extension SonyCamera: @preconcurrency ICDeviceBrowserDelegate, @preconcurrency ICCameraDeviceDelegate {
    func deviceBrowser(_ b: ICDeviceBrowser, didAdd d: ICDevice, moreComing: Bool) {
        enumerating = moreComing
        if !moreComing { discover() }
    }
    func deviceBrowserDidEnumerateLocalDevices(_ browser: ICDeviceBrowser) {
        enumerating = false
        discover()
        if enabled && !notifiedFuji && !demo { onFirstScan?() }
        onFirstScan = nil
    }
    func deviceBrowser(_ b: ICDeviceBrowser, didRemove d: ICDevice, moreGoing: Bool) {
        gone(d)
        if !moreGoing, case .searching = link { discover() }
    }
    func didRemove(_ d: ICDevice) { gone(d) }
    private func gone(_ d: ICDevice) {
        if d === opening { opening = nil; returnLease() }
        if d === closing { closing = nil; returnLease() }
        if d.usbVendorID == 0x04CB, d.usbProductID == 0x02F7 { notifiedFuji = false }
        guard d === device else { return }
        let was = recording
        openRequested = false
        reset(removed: true)
        if was { link = .problem("The cable came out mid-take. The camera may still be recording, so check it.") }
    }
    func device(_ d: ICDevice, didOpenSessionWithError e: Error?) {} // Session completion captures its ticket.
    func device(_ d: ICDevice, didCloseSessionWithError e: Error?) {}
    func deviceDidBecomeReady(withCompleteContentCatalog d: ICCameraDevice) {}
    func cameraDevice(_ c: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    func cameraDevice(_ c: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ c: ICCameraDevice, didReceiveThumbnail t: CGImage?, for i: ICCameraItem, error: Error?) {}
    func cameraDevice(_ c: ICCameraDevice, didReceiveMetadata m: [AnyHashable: Any]?, for i: ICCameraItem, error: Error?) {}
    func cameraDevice(_ c: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ c: ICCameraDevice) {}
    func cameraDevice(_ c: ICCameraDevice, didReceivePTPEvent e: Data) {}
    func cameraDeviceDidRemoveAccessRestriction(_ d: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ d: ICDevice) {}
}
