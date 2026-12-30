import AVFoundation
import CoreImage
import Vision

/// Softens spots on the face in a finished video. Works on a copy; the original is never changed.
///
/// Spots are small patches a little darker or redder than the skin around them. Finer detail (pores, hair) and stronger detail
/// (glasses, eyebrows, beard) are left alone, so the face keeps its texture instead of looking blurred.
final class SkinCleaner {
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
    private static let kernel = CIColorKernel(source: """
    kernel vec4 clean(__sample o, __sample s, __sample l, __sample m, __sample e, float k) {
        vec3 d = s.rgb - l.rgb;
        float y = dot(d, vec3(0.2126, 0.7152, 0.0722)), r = d.r - d.g, base = dot(l.rgb, vec3(0.2126, 0.7152, 0.0722));
        float skin = smoothstep(0.03, 0.10, l.r - l.b) * smoothstep(0.0, 0.04, l.r - l.g) * smoothstep(0.14, 0.26, base);
        float dark = smoothstep(0.004, 0.016, -y) * (1.0 - smoothstep(0.08, 0.14, -y));
        // A red patch is never brighter than its surroundings. Without this, clean skin beside glasses counts as red.
        float red = smoothstep(0.005, 0.016, r) * (1.0 - smoothstep(0.08, 0.14, r)) * (1.0 - smoothstep(0.0, 0.008, y)) * (1.0 - smoothstep(0.08, 0.14, -y));
        float calm = 1.0 - smoothstep(0.03, 0.14, e.r);
        return vec4(o.rgb - d * max(dark, red) * skin * m.r * calm * k, o.a);
    }
    """)
    /// Marks real features: glasses, brows, eyes, nostrils, lips, beard, the edge of the head. Blurred outwards, it keeps the effect clear of them.
    private static let features = CIColorKernel(source: """
    kernel vec4 features(__sample s, __sample l) {
        float y = abs(dot(s.rgb - l.rgb, vec3(0.2126, 0.7152, 0.0722)));
        float f = smoothstep(0.045, 0.075, y);
        return vec4(f, f, f, 1.0);
    }
    """)
    private var face = CGRect.zero, strength = 0.0, unseen = 0

    /// `box` is a new face position in pixels, or nil when none was found this time.
    private func track(_ box: CGRect?) {
        if let b = box {
            unseen = 0
            // Follow quick moves, but smooth out the detector's jitter.
            let jump = face == .zero || abs(b.midX - face.midX) > b.width * 0.3
            let t = jump ? 1.0 : 0.5
            face = CGRect(x: face.minX + (b.minX - face.minX) * t, y: face.minY + (b.minY - face.minY) * t, width: face.width + (b.width - face.width) * t, height: face.height + (b.height - face.height) * t)
        } else { unseen += 1 }
    }

    func frame(_ img: CIImage, buffer: CVPixelBuffer, detect: Bool, amount: Double = 0.85) -> CIImage {
        if detect {
            let q = VNDetectFaceRectanglesRequest()
            try? VNImageRequestHandler(cvPixelBuffer: buffer).perform([q])
            let e = img.extent
            track((q.results ?? []).max { $0.boundingBox.width < $1.boundingBox.width }.map { VNImageRectForNormalizedRect($0.boundingBox, Int(e.width), Int(e.height)) })
        }
        // Fade in and out so the effect never pops.
        strength += ((unseen < 5 && face != .zero ? 1 : 0) - strength) * 0.25
        guard strength > 0.02, let k = Self.kernel, let fk = Self.features else { return img }
        // The detector's box stops at the brow: reach up over the forehead and a bald head.
        let w = face.width * 0.68, h = face.height * 0.92, c = CGPoint(x: face.midX, y: face.midY + face.height * 0.22)
        let area = CGRect(x: c.x - w, y: c.y - h, width: 2 * w, height: 2 * h).integral.intersection(img.extent)
        guard !area.isEmpty else { return img }
        func blur(_ r: Double) -> CIImage { img.clampedToExtent().applyingGaussianBlur(sigma: r).cropped(to: area) }
        // Drawn as a circle, then stretched to an oval.
        guard let circle = CIFilter(name: "CIRadialGradient", parameters: ["inputCenter": CIVector(x: 0, y: 0), "inputRadius0": 80, "inputRadius1": 100, "inputColor0": CIColor.white, "inputColor1": CIColor.black])?.outputImage else { return img }
        let m = circle.transformed(by: CGAffineTransform(a: w / 100, b: 0, c: 0, d: h / 100, tx: c.x, ty: c.y)).cropped(to: area)
        let f = Double(face.height)
        let s = blur(max(0.6, f * 0.0035)), l = blur(f * 0.04)
        guard let e = fk.apply(extent: area, arguments: [s, l])?.clampedToExtent().applyingGaussianBlur(sigma: f * 0.03).cropped(to: area),
              let out = k.apply(extent: area, arguments: [img.cropped(to: area), s, l, m, e, amount * strength]) else { return img }
        return out.composited(over: img)
    }

    func still(_ b: CVPixelBuffer) -> CGImage? {
        let i = CIImage(cvPixelBuffer: b, options: [.colorSpace: NSNull()])
        for _ in 0..<12 { _ = frame(i, buffer: b, detect: true) }
        return context.createCGImage(frame(i, buffer: b, detect: true), from: i.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.itur_709))
    }

    /// Writes a cleaned copy with every sound track untouched. `pause` holds the work, for example while OBS is recording.
    func clean(_ src: URL, to dst: URL, pause: @escaping () async -> Bool = { false }, progress: @escaping (Double) -> Void) async throws {
        let a = AVURLAsset(url: src)
        guard let v = try await a.loadTracks(withMediaType: .video).first else { throw CameraError("That file has no video in it.") }
        let (size, rate, bits, turn, length) = (try await v.load(.naturalSize), try await v.load(.nominalFrameRate), try await v.load(.estimatedDataRate), try await v.load(.preferredTransform), try await a.load(.duration).seconds)
        // Work under another name, so a half-finished file is never mistaken for a good one.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        var done = false
        defer { if !done { try? FileManager.default.removeItem(at: tmp) } }
        let r = try AVAssetReader(asset: a), w = try AVAssetWriter(outputURL: tmp, fileType: .mov)
        let vo = AVAssetReaderTrackOutput(track: v, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        vo.alwaysCopiesSampleData = false; r.add(vo)
        let vi = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: max(12_000_000, Double(bits)), AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel, AVVideoExpectedSourceFrameRateKey: Int(rate.rounded())]])
        vi.transform = turn; w.add(vi)
        let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vi, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        var sound: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for t in try await a.loadTracks(withMediaType: .audio) {
            let o = AVAssetReaderTrackOutput(track: t, outputSettings: nil); o.alwaysCopiesSampleData = false
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: try await t.load(.formatDescriptions).first)
            r.add(o); w.add(i); sound.append((o, i))
        }
        guard r.startReading(), w.startWriting() else { throw r.error ?? w.error ?? CameraError("That video couldn't be opened.") }
        w.startSession(atSourceTime: .zero)
        defer { if !done { r.cancelReading(); w.cancelWriting() } }

        // One loop feeds picture and sound in step, so neither waits on the other.
        var n = 0, videoOpen = true, open = [Bool](repeating: true, count: sound.count), held = false
        while videoOpen || open.contains(true) {
            try Task.checkCancellation()
            guard w.status == .writing else { throw w.error ?? CameraError("The cleaned video couldn't be written.") }
            var worked = false
            for (i, s) in sound.enumerated() where open[i] && s.1.isReadyForMoreMediaData {
                worked = true
                if let b = s.0.copyNextSampleBuffer() { if !s.1.append(b) { throw w.error ?? CameraError("The sound couldn't be copied.") } } else { s.1.markAsFinished(); open[i] = false }
            }
            if videoOpen, vi.isReadyForMoreMediaData {
                worked = true
                if n % 30 == 0 { held = await pause(); while held { try await Task.sleep(for: .seconds(2)); held = await pause() } }
                try autoreleasepool {
                    guard let b = vo.copyNextSampleBuffer() else { vi.markAsFinished(); videoOpen = false; return }
                    guard let px = b.imageBuffer, let pool = ad.pixelBufferPool else { return }
                    var out: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
                    guard let out else { throw CameraError("The Mac ran out of memory for video.") }
                    let img = CIImage(cvPixelBuffer: px, options: [.colorSpace: NSNull()])
                    context.render(frame(img, buffer: px, detect: n % 3 == 0), to: out, bounds: img.extent, colorSpace: nil)
                    if !ad.append(out, withPresentationTime: b.presentationTimeStamp) { throw w.error ?? CameraError("A frame couldn't be written.") }
                    n += 1
                    if n % 30 == 0, length > 0 { progress(min(1, b.presentationTimeStamp.seconds / length)) }
                }
            }
            if !worked { try await Task.sleep(for: .milliseconds(4)) }
        }
        if r.status == .failed { throw r.error ?? CameraError("The video stopped part-way.") }
        await w.finishWriting()
        guard w.status == .completed else { throw w.error ?? CameraError("The cleaned video couldn't be finished.") }
        if FileManager.default.fileExists(atPath: dst.path) { throw CameraError("\(dst.lastPathComponent) already exists.") }
        try FileManager.default.moveItem(at: tmp, to: dst); done = true
        progress(1)
    }
}

/// Cleans finished videos one at a time in the background, and waits while OBS is recording or live.
@MainActor final class CleanQueue: ObservableObject {
    private let defaults: UserDefaults?
    var canSavePreference: () -> Bool = { true }
    @Published var auto: Bool {
        didSet { if canSavePreference() { defaults?.set(auto, forKey: "autoClean") } }
    }

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        auto = defaults?.object(forKey: "autoClean") as? Bool ?? true
    }

    func restorePreference() {
        auto = defaults?.object(forKey: "autoClean") as? Bool ?? true
    }
    @Published var current: String?
    @Published var progress = 0.0
    @Published var waiting = 0
    var busyRecording: () -> Bool = { false }
    var report: (Bool, String) -> Void = { _, _ in }
    private var queue: [URL] = [] { didSet { waiting = queue.count } }
    private var task: Task<Void, Never>?

    func add(_ u: [URL]) { queue += u; if task == nil { task = Task { await run(); task = nil } } }
    func stop() { queue = []; task?.cancel() }

    static func target(_ u: URL) -> URL {
        let d = u.deletingLastPathComponent(), n = u.deletingPathExtension().lastPathComponent
        for i in 1... { let t = d.appendingPathComponent(n + (i == 1 ? " clean" : " clean \(i)") + ".mov"); if !FileManager.default.fileExists(atPath: t.path) { return t } }
        return u
    }
    private func run() async {
        // Keeps the Mac from sleeping or slowing this down half-way.
        let hold = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Cleaning up a video")
        defer { ProcessInfo.processInfo.endActivity(hold); current = nil; progress = 0 }
        while !queue.isEmpty, !Task.isCancelled {
            let u = queue.removeFirst(), out = Self.target(u)
            current = u.lastPathComponent; progress = 0
            do {
                let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if let free = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free < Int64(size) * 3 / 2 + 5_000_000_000 {
                    throw CameraError("Not enough free space to make a cleaned copy of \(u.lastPathComponent).")
                }
                let work = Task.detached(priority: .utility) {
                    try await SkinCleaner().clean(u, to: out, pause: { await MainActor.run { self.busyRecording() } }) { p in Task { @MainActor in self.progress = p } }
                }
                try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                report(true, "Skin cleaned: \(out.lastPathComponent), next to the original.")
            } catch is CancellationError {} catch { report(false, error.localizedDescription) }
        }
    }
}
