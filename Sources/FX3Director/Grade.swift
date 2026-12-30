import CoreImage
import CoreGraphics
import Foundation

/// Only the FX3 needs the measured S-Cinetone HDMI-to-USB match. Keep the
/// exported LUTs separate so OBS cannot reuse a table from the other body.
enum CameraColour: Sendable {
    case sony, fuji, neutral

    var needsHDMIMatch: Bool { self == .sony }
    var looksFolder: URL {
        switch self {
        case .sony: return Grade.folder
        case .fuji: return Grade.folder.appendingPathComponent("Fujifilm")
        case .neutral: return Grade.folder.appendingPathComponent("Neutral")
        }
    }
}

/// Optional looks shared by the preview and the .cube file OBS records with.
/// Every look first calms red patches in skin: it pulls redness towards the skin's own warm tone. Colour only, so texture stays.
enum Grade: String, CaseIterable, Identifiable, Codable {
    case off = "No look", natural = "Natural skin", film = "Warm film", teal = "Teal and warm", night = "Moody night", amber = "Old film", earth = "Soft earth", cabin = "Cabin brown"
    var id: String { rawValue }
    var about: String {
        switch self {
        case .off: return "camera picture untouched"
        case .natural: return "even skin, true colours; the safe choice, and right for sales calls"
        case .film: return "soft blacks and warm highlights; friendly, for rants and podcasts"
        case .teal: return "cool shadows behind warm skin; punchy, for reels"
        case .amber: return "dim amber, brown-green faded shadows, soft highlights; like a 1970s film, for storytelling"
        case .earth: return "calm, slightly muted colour with clean blacks and cream highlights; like a modern documentary"
        case .cabin: return "dark reddish-brown shadows, muted colour, dim highlights; like an old wooden cabin, for life stories"
        case .night: return "deep blacks, muted colour; serious or dramatic"
        }
    }
    static let size = 33

    func map(_ r0: Double, _ g0: Double, _ b0: Double) -> (Double, Double, Double) {
        if self == .off { return (r0, g0, b0) }
        var (r, g, b) = Grade.calm(r0, g0, b0)
        func each(_ f: (Double) -> Double) { r = f(r); g = f(g); b = f(b) }
        func contrast(_ k: Double) { each { x in let s = x * x * (3 - 2 * x); return x + (s - x) * k } }
        func saturate(_ k: Double) { let y = 0.2126 * r + 0.7152 * g + 0.0722 * b; each { y + ($0 - y) * k } }
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let shadow = pow(1 - y, 2), light = y * y
        switch self {
        case .off: break
        case .natural: contrast(0.15)
        case .film:
            contrast(0.3); saturate(0.94)
            r += 0.022 * light; b -= 0.03 * light
            each { 0.028 + $0 * 0.965 }
        case .teal:
            // Skin keeps its warmth: cool only what isn't already warm.
            let cool = shadow * (1 - min(1, max(0, (r - b) * 3)))
            contrast(0.35); r -= 0.035 * cool; g += 0.008 * cool; b += 0.04 * cool; r += 0.015 * light; b -= 0.02 * light
        case .amber:
            // Dim and gentle: brown-green lifted shadows, amber middle, highlights that roll off to cream instead of white.
            each { pow($0, 1.1) }; contrast(0.2); saturate(0.74)
            let mid = 4 * y * (1 - y)
            r += 0.025 * mid; g += 0.006 * mid; b -= 0.022 * mid
            // Measured from the reference still: its darkest areas sit at about 28/29/24, never black.
            r = 0.075 + r * 0.925; g = 0.082 + g * 0.918; b = 0.072 + b * 0.928
            each { $0 > 0.7 ? 0.7 + 0.24 * (1 - exp(-($0 - 0.7) / 0.24)) : $0 }
            b *= 1 - 0.06 * light
        // Both measured from reference stills (shadows, middle and highlights).
        case .earth:
            contrast(0.25); saturate(0.8)
            r += 0.012 * light; b -= 0.012 * light
            each { 0.016 + $0 * 0.984 }
            each { $0 > 0.75 ? 0.75 + 0.2 * (1 - exp(-($0 - 0.75) / 0.2)) : $0 }
        case .cabin:
            each { pow($0, 1.3) }; contrast(0.15); saturate(0.72)
            let mid = 4 * y * (1 - y)
            r += 0.02 * mid; b -= 0.012 * mid
            r = 0.05 + r * 0.95; g = 0.022 + g * 0.978; b = 0.02 + b * 0.98
            each { $0 > 0.55 ? 0.55 + 0.25 * (1 - exp(-($0 - 0.55) / 0.25)) : $0 }
        case .night:
            saturate(0.82); each { pow($0, 1.12) }; contrast(0.4); b += 0.018 * shadow * min(1, y * 8); r -= 0.008 * shadow * min(1, y * 8)
        }
        each { min(1, max(0, $0)) }
        return (r, g, b)
    }

    private static func ramp(_ x: Double, _ a: Double, _ b: Double) -> Double { let t = min(1, max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
    static func calm(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let v = max(r, g, b), lo = min(r, g, b), c = v - lo
        guard c > 0.001, v == r else { return (r, g, b) }
        let h = 60 * (g - b) / c, s = c / v          // -60...60, 0 is pure red
        let target = 22.0
        guard h > -25, h < target else { return (r, g, b) }
        // Strong only for skin-like strength of colour. Vivid reds such as a jacket keep their colour.
        let w = ramp(s, 0.12, 0.3) * (1 - ramp(s, 0.68, 0.85))
        let to = h >= 0 ? target - (target - h) * 0.4 : -25 + (h + 25) * (target * 0.6 + 25) / 25
        let red = (target - max(0, h)) / target * w * ramp(h, -25, 0)
        let H = h + (to - h) * w, S = s * (1 - 0.14 * red), V = min(1, v * (1 + 0.05 * red))
        let C = V * S, m = V - C, x = C * abs(H) / 60
        return H >= 0 ? (V, m + x, m) : (V, m, m + x)
    }

    /// The FX3 sends a brighter, slightly different picture over HDMI (OBS) than over USB (this app). This turns the HDMI picture into the USB one,
    /// so a look comes out the same in both. Fitted on 8 pairs of the same scene under different light (`--matchpairs`): typically 1/255 off, 13-19 before.
    static func usb(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let l = (pow(r, 1.00693), pow(g, 1.00693), pow(b, 1.00693))
        func out(_ x: Double, _ y: Double, _ z: Double, _ k: Double) -> Double { min(1, pow(max(0, x * l.0 + y * l.1 + z * l.2 + k), 0.98792)) }
        var o = (out(0.73516, 0.17314, 0.01596, -0.01813), out(-0.05162, 1.00735, -0.03900, -0.02609), out(0.03626, 0.14146, 0.74715, -0.01637))
        // Blown-out white carries no colour, so keep it from turning pink.
        let w = ramp(min(r, g, b), 0.93, 1), m = max(o.0, o.1, o.2)
        o = (o.0 + (m - o.0) * w, o.1 + (m - o.1) * w, o.2 + (m - o.2) * w)
        return o
    }

    /// Red runs fastest, which is the order both .cube and Core Image use.
    private func table(matchHDMI: Bool, _ a: Adjust = .none) -> [(Double, Double, Double)] {
        let n = Double(Self.size - 1)
        return (0..<Self.size).flatMap { b in (0..<Self.size).flatMap { g in (0..<Self.size).map { r in
            let c = (Double(r) / n, Double(g) / n, Double(b) / n), i = matchHDMI ? Self.usb(c.0, c.1, c.2) : c
            return a.map(map(i.0, i.1, i.2))
        } } }
    }
    /// OBS receives the original HDMI signal. Include the camera match only when needed.
    func cube(_ a: Adjust = .none, colour: CameraColour = .sony) -> String {
        "TITLE \"FX3 Director \(rawValue)\"\nLUT_3D_SIZE \(Self.size)\n" + table(matchHDMI: colour.needsHDMIMatch, a).map { String(format: "%.6f %.6f %.6f", $0.0, $0.1, $0.2) }.joined(separator: "\n") + "\n"
    }
    static var folder: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/FX3 Director/Looks") }
    func file(for colour: CameraColour) -> URL { colour.looksFolder.appendingPathComponent(rawValue + ".cube") }
    /// Written every time, so an updated app never leaves an old table behind.
    static func writeAll(colour: CameraColour = .sony) throws {
        try FileManager.default.createDirectory(at: colour.looksFolder, withIntermediateDirectories: true)
        for g in allCases { try g.cube(colour: colour).write(to: g.file(for: colour), atomically: true, encoding: .utf8) }
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])
    @MainActor private static var filters: [String: CIFilter] = [:]
    @MainActor private static var corrected: (Grade, Adjust, Bool)?
    /// USB and already-normalized frames only need the user's look and adjustments.
    @MainActor func apply(_ img: CGImage, hdmi: Bool = false, _ a: Adjust = .none, colour: CameraColour = .sony) -> CGImage {
        let matchHDMI = hdmi && colour.needsHDMIMatch
        guard self != .off || matchHDMI || a != .none else { return img }
        // Only the newest correction is kept: dragging a slider makes many.
        let key = a == .none ? rawValue + (matchHDMI ? "+hdmi" : "") : "corrected"
        if a != .none, Self.corrected?.0 != self || Self.corrected?.1 != a || Self.corrected?.2 != matchHDMI { Self.filters[key] = nil; Self.corrected = (self, a, matchHDMI) }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        if Self.filters[key] == nil {
            let floats: [Float] = table(matchHDMI: matchHDMI, a).flatMap { [Float($0.0), Float($0.1), Float($0.2), Float(1)] }
            let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
            Self.filters[key] = CIFilter(name: "CIColorCubeWithColorSpace", parameters: ["inputCubeDimension": Self.size, "inputCubeData": data, "inputColorSpace": space])
        }
        guard let f = Self.filters[key] else { return img }
        f.setValue(CIImage(cgImage: img), forKey: kCIInputImageKey)
        defer { f.setValue(nil, forKey: kCIInputImageKey) }
        return f.outputImage.flatMap { Self.context.createCGImage($0, from: $0.extent, format: .RGBA8, colorSpace: space) } ?? img
    }
}
