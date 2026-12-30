import Foundation
import ImageCaptureCore
import AppKit

enum Link: Equatable {
    case searching, connecting(String), ready(String), problem(String)
}
struct CameraError: LocalizedError {
    let text: String
    init(_ t: String) { text = t }
    var errorDescription: String? { text }
}

/// Newest picture, kept apart from Camera so 20 fps updates don't redraw the whole window.
@MainActor final class FrameStore: ObservableObject {
    @Published var image: CGImage?
    var stamp = Date.distantPast
    var colour: CameraColour = .sony {
        didSet { if colour != oldValue { clear() } }
    }
    /// The colour look. `image` is what gets recorded in OBS; `live` stays the plain camera picture, for measuring.
    @Published var grade: Grade = .off { didSet { redo() } }
    /// Colour correction on top of the look.
    @Published var adjust = Adjust.none { didSet { redo() } }
    private func redo() { if let raw { image = grade.apply(raw, adjust, colour: colour) } }
    private var raw: CGImage?
    func push(_ i: CGImage) { raw = i; image = grade.apply(i, adjust, colour: colour); stamp = Date() }
    func clear() { raw = nil; stamp = .distantPast; image = nil }
    /// A frame older than two seconds isn't "live" and must not be judged.
    var live: CGImage? { Date().timeIntervalSince(stamp) < 2 ? raw : nil }
    var graded: CGImage? { live == nil ? nil : image }
}

@MainActor final class SonyCamera: NSObject, ObservableObject {
    @Published var link: Link = .searching
    @Published var props: [UInt16: SonyProp] = [:]
    @Published var recordingSince: Date?
    @Published var demo = false
    /// False when HDMI supplies the picture, so USB is left for control only.
    var wantsLiveView = true
    var onFuji: (() -> Void)?
    var onFirstScan: (() -> Void)?
    let frames: FrameStore

    private let browser = ICDeviceBrowser()
    private var device: ICCameraDevice?
    private var opening: ICCameraDevice?
    private var closing: ICCameraDevice?
    private var enumerating = false
    private var enabled = false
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

    func start() {
        guard !demo else { return }
        enabled = true
        if recovery == nil {
            recovery = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(6)) } catch { return }
                    guard let self, self.enabled, !Task.isCancelled else { return }
                    if case .problem = self.link, self.device != nil { self.reconnect() }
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
        guard enabled, !demo else { return }
        reset()
        discover()
    }

    /// Keep discovery warm so returning to Sony doesn't require unplugging USB.
    func suspend() {
        enabled = false
        recovery?.cancel()
        recovery = nil
        demo = false
        reset()
    }

    func shutdown() {
        suspend()
        browser.delegate = nil
        if browser.isBrowsing { browser.stop() }
    }

    private func reset(removed: Bool = false) {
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
    }

    private func release(_ d: ICCameraDevice) {
        closing = d
        let finished: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.closing === d else { return }
            self.closing = nil
            self.discover()
        }
        d.requestCloseSession(options: nil) { _ in DispatchQueue.main.async { finished() } }
    }

    private func discover() {
        guard enabled, !demo, !enumerating, device == nil, opening == nil, closing == nil else { return }
        let cameras = (browser.devices ?? []).compactMap { $0 as? ICCameraDevice }
        if let sony = cameras.first(where: { $0.usbVendorID == 0x054C }) {
            adopt(sony)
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
                if success, d.hasOpenSession { self.release(d) } else { self.discover() }
                return
            }
            guard success, d.hasOpenSession else {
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
            if let p = props[Code.priority], p.writable, p.options.contains(1), p.current != 1 {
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
                if self.wantsLiveView, let data = try? await self.send(Op.getObject, [Code.liveViewHandle]),
                   let jpg = PTP.jpeg(in: data), let img = await decodeJPEG(jpg) {
                    guard self.session == ticket, !Task.isCancelled else { return }
                    if self.wantsLiveView, self.frames.colour == .sony { self.frames.push(img) }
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
        if recording { if recordingSince == nil { recordingSince = Date() } } else { recordingSince = nil }
    }

    private func send(_ op: UInt16, _ params: [UInt32], out: Data? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard enabled, let device else { throw CameraError("The camera is not connected.") }
        let ticket = session
        tid &+= 1
        let cmd = PTP.command(op, params, tid: tid)
        let result: Data = try await withCheckedThrowingContinuation { c in
            let once = Once()
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if once.claim() { c.resume(throwing: CameraError("The camera didn't answer in time.")) }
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
    func set(_ s: Setting, to wanted: String) async throws -> String {
        let ticket = session
        if recording { throw CameraError("Settings are locked while recording.") }
        if s == .kelvin, value(.wb) != "Kelvin" { _ = try await set(.wb, to: "Kelvin") }
        if s == .kelvin { // The kelvin control unlocks a moment after white balance switches.
            for _ in 0..<10 where props[s.code]?.writable != true {
                try await Task.sleep(for: .milliseconds(150))
                try checkSession(ticket)
            }
        }
        try checkSession(ticket)
        guard let p = props[s.code] else { throw CameraError("\(s.title) isn't available on this camera.") }
        guard let v = p.match(wanted, for: s) else { throw CameraError("\(s.title) can't be \(wanted) right now.") }
        if v == p.current { return s.label(v) }
        guard p.writable else { throw CameraError("\(s.title) is locked by the camera's current mode or lens.") }
        if demo {
            props[s.code]?.current = v
            if s == .wb { props[Setting.kelvin.code]?.writable = s.label(v) == "Kelvin" }
            return s.label(v)
        }
        _ = try await send(Op.setProp, [UInt32(s.code)], out: p.encode(v))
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
        try await Task { try await self.beginRecording(ticket) }.value
    }
    func stopRecording() async throws {
        let ticket = session
        try await Task { try await self.endRecording(ticket) }.value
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
            if recording == want { return true }
            try await Task.sleep(for: .milliseconds(150))
        }
        try checkSession(ticket)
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
                   let i = Demo.frame(self, tick: n) { self.frames.push(i) }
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
        if d === opening { opening = nil }
        if d === closing { closing = nil }
        if d.usbVendorID == 0x04CB, d.usbProductID == 0x02F7 { notifiedFuji = false }
        guard d === device else { return }
        let was = recording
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
