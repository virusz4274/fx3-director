@preconcurrency import AVFoundation
import CoreImage

/// A view-only HDMI feed. The selected camera supplies the colour profile.
@MainActor final class HDMI: NSObject, ObservableObject {
    /// Reopening even the same card creates a new stream. Queued callbacks
    /// from an earlier stream must never replace a fresh USB or HDMI frame.
    struct Source: Equatable {
        let id: String
        let colour: CameraColour
        let calibration: CameraColour
        let selectedAt = ContinuousClock.now
        private let token = UUID()

        init(id: String, colour: CameraColour, matched: Bool = true) {
            self.id = id
            self.colour = colour
            calibration = matched ? colour : .neutral
        }

        @MainActor func deliver(_ image: CGImage, to frames: FrameStore, current: Source?,
                                captured: ContinuousClock.Instant = .now) {
            guard current == self, frames.colour == colour else { return }
            frames.push(Grade.off.apply(image, hdmi: true, colour: calibration), source: .hdmi(token),
                        captured: captured, calibration: calibration)
        }
    }

    @Published var devices: [AVCaptureDevice] = []
    @Published private(set) var source: Source?
    var activeID: String? { source?.id }
    @Published var error: String?
    private let camera: Camera
    private var frames: FrameStore { camera.frames }
    private var session: AVCaptureSession?
    private let queue = DispatchQueue(label: "hdmi")
    private var sink: Sink?

    init(camera: Camera) {
        self.camera = camera
        super.init()
        rescan()
    }

    func rescan() {
        guard !camera.simulatedOnly else { return }
        devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
        if let activeID, !devices.contains(where: { $0.uniqueID == activeID }) {
            disconnected(activeID)
        }
    }

    func disconnected(_ id: String) {
        devices.removeAll { $0.uniqueID == id && !$0.isConnected }
        guard activeID == id else { return }
        useUSB()
        error = "HDMI disconnected. Reconnect the input, then choose Monitor → Rescan inputs and select it again."
    }

    func useUSB() {
        stop()
        // Only request preview. The tether controller keeps USB paused during
        // X-S20 recording, and resumes it after a confirmed stop.
        camera.wantsLiveView = true
    }

    func select(_ selection: Source) {
        stop()
        camera.wantsLiveView = false
        frames.clear()
        source = selection
    }

    func use(_ d: AVCaptureDevice) async {
        guard !camera.simulatedOnly else { return }
        rescan()
        guard d.isConnected, devices.filter({ $0.uniqueID == d.uniqueID }).count == 1 else {
            error = "The selected capture input is unavailable."
            return
        }
        // Manual viewing remains available on any connected capture input.
        // Apply calibrated correction only for the verified rig route.
        let bound = Rig.mine.card?.uniqueID
        let selection = Source(id: d.uniqueID, colour: frames.colour, matched: camera.isReady && bound == d.uniqueID)
        select(selection)
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        guard source == selection else { return }
        guard d.isConnected else { disconnected(d.uniqueID); return }
        guard frames.colour == selection.colour, !Task.isCancelled else { useUSB(); return }
        guard allowed else {
            useUSB()
            error = "Allow FX3 Director under System Settings > Privacy & Security > Camera."; return
        }
        do {
            let input = try AVCaptureDeviceInput(device: d)
            let session = AVCaptureSession()
            let sink = Sink { [weak self] image, captured in
                guard let self else { return }
                selection.deliver(image, to: self.frames, current: self.source, captured: captured)
            }
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(sink, queue: queue)
            guard session.canAddInput(input) else { throw CameraError("That capture device can't be used.") }
            session.addInput(input)
            guard session.canAddOutput(out) else { throw CameraError("That capture device can't show a preview.") }
            session.addOutput(out)
            self.sink = sink
            self.session = session
            queue.async { session.startRunning() }
        } catch { useUSB(); self.error = error.localizedDescription }
    }
    func stop() {
        error = nil
        guard source != nil else { return }
        source = nil
        frames.clear()
        if let session { queue.async { session.stopRunning() } }
        session = nil
        sink = nil
    }

    private final class Sink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        typealias Delivery = @MainActor @Sendable (CGImage, ContinuousClock.Instant) -> Void
        let deliver: Delivery
        init(deliver: @escaping Delivery) { self.deliver = deliver }
        private let ctx = CIContext()
        private var last: ContinuousClock.Instant?
        private let capacity = DispatchSemaphore(value: 1)
        func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
            let captured = ContinuousClock.now
            guard last.map({ $0.duration(to: captured) > .milliseconds(30) }) ?? true,
                  let pb = CMSampleBufferGetImageBuffer(sb),
                  capacity.wait(timeout: .now()) == .success else { return }
            last = captured
            var i = CIImage(cvPixelBuffer: pb)
            let k = min(1, 1280 / i.extent.width)
            i = i.transformed(by: .init(scaleX: k, y: k))
            if let cg = ctx.createCGImage(i, from: i.extent) {
                DispatchQueue.main.async { [deliver, capacity] in
                    defer { capacity.signal() }
                    guard captured.duration(to: .now) < .seconds(2) else { return }
                    deliver(cg, captured)
                }
            } else { capacity.signal() }
        }
    }
}
