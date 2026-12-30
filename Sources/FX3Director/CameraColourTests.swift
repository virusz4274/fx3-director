import CoreGraphics
import Foundation

/// Synthetic frames and in-memory LUTs. No capture devices, files or OBS connection.
@MainActor func checkCameraColour(_ check: (String, Bool) -> Void) {
    let adjust = Adjust(brightness: 30, warmth: 16)
    check("Sony keeps the HDMI match with no look", OBS.needsLook(.off, .none, colour: .sony))
    check("Fuji bypasses the OBS filter with no look", !OBS.needsLook(.off, .none, colour: .fuji))
    check("Fuji can use a look or manual adjustments independently",
          OBS.needsLook(.film, .none, colour: .fuji) && OBS.needsLook(.off, adjust, colour: .fuji))
    check("The camera LUTs have separate paths and existing Sony files keep their names",
          Grade.film.file(for: .sony) == Grade.folder.appendingPathComponent("Warm film.cube") &&
          Grade.film.file(for: .sony) != Grade.film.file(for: .fuji))

    // Inspect the middle grey entry in the exported LUT, including the default path.
    func middle(_ cube: String) -> String {
        let count = Grade.size * Grade.size * Grade.size
        return String(cube.split(separator: "\n").dropFirst(2 + count / 2).first ?? "")
    }
    func row(_ rgb: Adjust.Pixel) -> String {
        String(format: "%.6f %.6f %.6f", rgb.0, rgb.1, rgb.2)
    }
    let grey = (0.5, 0.5, 0.5)
    let sony = middle(Grade.off.cube())
    check("Default OBS export keeps the FX3 correction",
          sony == row(Grade.usb(0.5, 0.5, 0.5)) && sony != row(grey))
    check("Fuji OBS export with no look is neutral", middle(Grade.off.cube(colour: .fuji)) == row(grey))
    check("Fuji OBS export uses the selected look and adjustments without the FX3 match",
          middle(Grade.film.cube(adjust, colour: .fuji)) == row(adjust.map(Grade.film.map(0.5, 0.5, 0.5))))

    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { check("Create a synthetic camera frame", false); return }
    context.setFillColor(red: 0.6, green: 0.5, blue: 0.4, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
    guard let input = context.makeImage() else { check("Draw a synthetic camera frame", false); return }
    let frames = FrameStore()
    let unknown = HDMI.Source(id: "other", colour: .sony, matched: false)
    unknown.deliver(input, to: frames, current: unknown)
    check("An HDMI-only or mismatched input stays neutral", frames.live === input && frames.stamp?.colour == .neutral)
    let fx3 = HDMI.Source(id: "card", colour: .sony)
    let fuji = HDMI.Source(id: "card", colour: .fuji)
    fx3.deliver(input, to: frames, current: fx3)
    check("FX3 HDMI receives the Sony match by default", frames.live != nil && frames.live !== input)
    frames.colour = .fuji
    fx3.deliver(input, to: frames, current: fx3)
    check("Switching bodies rejects frames from the previous camera", frames.live == nil && frames.image == nil)
    fuji.deliver(input, to: frames, current: nil)
    fuji.deliver(input, to: frames, current: HDMI.Source(id: "card", colour: .fuji))
    check("Stopped and reopened capture cards reject stale callbacks", frames.live == nil && frames.image == nil)
    fuji.deliver(input, to: frames, current: fuji)
    check("Fuji HDMI leaves the source frame intact", frames.live === input && frames.graded === input)
    frames.grade = .film
    frames.adjust = adjust
    check("A Fuji look changes the displayed frame and preserves the original",
          frames.live === input && frames.graded != nil && frames.graded !== input)
    let expected = frames.graded.flatMap { Adjust.pixels($0).first }
    let matched = Grade.film.apply(input, hdmi: true, adjust, colour: .sony)
    let revised = Grade.film.apply(input, hdmi: true, adjust, colour: .fuji)
    if let expected, let a = Adjust.pixels(matched).first, let b = Adjust.pixels(revised).first {
        check("Switching a custom look never reuses the Sony match for Fuji", a != b && b == expected)
    } else { check("Read synthetic graded pixels", false) }
    frames.clear()
    frames.grade = .off
    frames.adjust = .none
    check("Changing a look cannot revive the previous source", frames.live == nil && frames.image == nil)
    var time = ContinuousClock.now
    let timed = FrameStore(now: { time })
    timed.colour = .neutral
    let first = time
    let route = UUID()
    timed.push(input, source: .usb(route))
    time += .milliseconds(1999)
    let recent = timed.live != nil
    time += .milliseconds(1)
    timed.grade = .film
    check("The monotonic two-second expiry survives a grade change",
          recent && timed.live == nil && timed.graded == nil && timed.stamp?.source == .usb(route))
    timed.push(input, source: .usb(route))
    let stamp = timed.stamp
    timed.push(input, source: .usb(UUID()), captured: first)
    check("Expired arrivals cannot replace a fresh picture",
          timed.stamp == stamp && timed.live != nil && !OBS.needsLook(.off, .none, colour: .neutral))
}
