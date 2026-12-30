import Combine
import CoreGraphics
import Foundation

/// The viewer and the optional advisor share only the most recent picture.
/// Grading never changes its capture time, identity or source.
@MainActor final class FrameStore: ObservableObject {
    enum Source: Equatable {
        case usb(UUID), phone(UUID), hdmi(UUID), simulated
    }

    struct Stamp: Equatable {
        let source: Source
        let sequence: UInt64
        let captured: ContinuousClock.Instant
        let colour: CameraColour
    }

    private let now: () -> ContinuousClock.Instant
    private var sequence: UInt64 = 0
    private var raw: CGImage?
    private(set) var stamp: Stamp?
    @Published private(set) var image: CGImage?
    var colour: CameraColour = .sony {
        didSet { if colour != oldValue { clear() } }
    }
    @Published var grade: Grade = .off { didSet { redo() } }
    @Published var adjust = Adjust.none { didSet { redo() } }

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) { self.now = now }

    private func redo() {
        if let raw { image = grade.apply(raw, adjust, colour: colour) }
    }

    private func fresh(_ time: ContinuousClock.Instant) -> Bool {
        let age = time.duration(to: now())
        return age >= .zero && age < .seconds(2)
    }

    func push(_ picture: CGImage, source: Source = .simulated, captured: ContinuousClock.Instant? = nil,
              calibration: CameraColour? = nil) {
        let time = captured ?? now()
        guard fresh(time), stamp.map({ time >= $0.captured }) ?? true else { return }
        sequence &+= 1
        stamp = Stamp(source: source, sequence: sequence, captured: time, colour: calibration ?? colour)
        raw = picture
        redo()
    }

    func clear() { raw = nil; stamp = nil; image = nil }
    var live: CGImage? {
        guard let stamp, fresh(stamp.captured) else { return nil }
        return raw
    }
    var graded: CGImage? { live == nil ? nil : image }
}
