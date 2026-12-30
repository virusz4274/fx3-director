@preconcurrency import AVFoundation
import CoreImage

/// A view-only HDMI feed. The selected camera supplies the colour profile.
@MainActor final class HDMI: NSObject, ObservableObject {
    /// Reopening even the same card creates a new stream. Queued callbacks
    /// from an earlier stream must never replace a fresh USB or HDMI frame.
    struct Source: Equatable {
        let id: String
        let colour: CameraColour
        private let token = UUID()

        @MainActor func deliver(_ image: CGImage, to frames: FrameStore, current: Source?) {
            guard current == self, frames.colour == colour else { return }
            frames.push(Grade.off.apply(image, hdmi: true, colour: colour))
        }
    }

    @Published var devices: [AVCaptureDevice] = []
    @Published private var source: Source?
    var activeID: String? { source?.id }
    @Published var error: String?
    let frames: FrameStore
    private var session: AVCaptureSession?
    private let queue = DispatchQueue(label: "hdmi")
    private var sink: Sink?

    init(frames: FrameStore) {
        self.frames = frames
        super.init()
        rescan()
    }
    func rescan() {
        devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
    }
    func use(_ d: AVCaptureDevice) async {
        stop()
        frames.clear()
        let selection = Source(id: d.uniqueID, colour: frames.colour)
        source = selection
        error = nil
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        guard source == selection else { return }
        guard frames.colour == selection.colour, !Task.isCancelled else { source = nil; return }
        guard allowed else {
            source = nil
            error = "Allow FX3 Director under System Settings > Privacy & Security > Camera."; return
        }
        do {
            let input = try AVCaptureDeviceInput(device: d)
            let session = AVCaptureSession()
            let sink = Sink { [weak self] image in
                guard let self else { return }
                selection.deliver(image, to: self.frames, current: self.source)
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
        } catch { source = nil; self.error = error.localizedDescription }
    }
    func stop() {
        guard source != nil else { return }
        source = nil
        frames.clear()
        if let session { queue.async { session.stopRunning() } }
        session = nil
        sink = nil
    }

    private final class Sink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        let deliver: @MainActor @Sendable (CGImage) -> Void
        init(deliver: @escaping @MainActor @Sendable (CGImage) -> Void) { self.deliver = deliver }
        private let ctx = CIContext(); private var last = Date.distantPast
        func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
            guard Date().timeIntervalSince(last) > 0.03, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
            last = Date()
            var i = CIImage(cvPixelBuffer: pb)
            let k = min(1, 1280 / i.extent.width)
            i = i.transformed(by: .init(scaleX: k, y: k))
            if let cg = ctx.createCGImage(i, from: i.extent) {
                let stamp = last
                DispatchQueue.main.async { [deliver] in
                    guard Date().timeIntervalSince(stamp) < 2 else { return }
                    deliver(cg)
                }
            }
        }
    }
}
