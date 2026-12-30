import SwiftUI
import Vision
import UniformTypeIdentifiers

/// Colour correction on top of a look. Every value runs from -100 to 100, and 0 changes nothing.
struct Adjust: Codable, Equatable {
    var brightness = 0.0, contrast = 0.0, shadows = 0.0, highlights = 0.0, warmth = 0.0, tint = 0.0, colour = 0.0, shadowWarmth = 0.0, fade = 0.0
    /// These three each touch one kind of colour and leave the rest alone.
    var morning = 0.0, lamps = 0.0, blues = 0.0
    init(brightness: Double = 0, contrast: Double = 0, shadows: Double = 0, highlights: Double = 0, warmth: Double = 0, tint: Double = 0, colour: Double = 0, shadowWarmth: Double = 0, fade: Double = 0, morning: Double = 0, lamps: Double = 0, blues: Double = 0) {
        self.brightness = brightness; self.contrast = contrast; self.shadows = shadows; self.highlights = highlights; self.warmth = warmth; self.tint = tint
        self.colour = colour; self.shadowWarmth = shadowWarmth; self.fade = fade; self.morning = morning; self.lamps = lamps; self.blues = blues
    }
    private enum CodingKeys: String, CodingKey { case brightness, contrast, shadows, highlights, warmth, tint, colour, shadowWarmth, fade, morning, lamps, blues }
    /// Anything missing counts as 0, so corrections saved by an older version still open.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func v(_ k: CodingKeys) throws -> Double { try c.decodeIfPresent(Double.self, forKey: k) ?? 0 }
        try self.init(brightness: v(.brightness), contrast: v(.contrast), shadows: v(.shadows), highlights: v(.highlights), warmth: v(.warmth), tint: v(.tint), colour: v(.colour), shadowWarmth: v(.shadowWarmth), fade: v(.fade), morning: v(.morning), lamps: v(.lamps), blues: v(.blues))
        guard valid else {
            throw DecodingError.dataCorrupted(.init(codingPath: d.codingPath, debugDescription: "Colour correction outside slider limits."))
        }
    }
    var valid: Bool {
        Self.sliders.allSatisfy { slider in
            let minimum = slider.path == \.fade ? 0.0 : -100.0
            return (minimum...100).contains(self[keyPath: slider.path])
        }
    }
    static let none = Adjust()
    static let sliders: [(name: String, low: String, high: String, path: WritableKeyPath<Adjust, Double>)] = [
        ("Brightness", "Darker", "Brighter", \.brightness), ("Contrast", "Softer", "Punchier", \.contrast),
        ("Shadows", "Deeper", "Lighter", \.shadows), ("Highlights", "Calmer", "Brighter", \.highlights),
        ("Warmth", "Cooler", "Warmer", \.warmth), ("Tint", "Greener", "Pinker", \.tint), ("Colour", "Muted", "Vivid", \.colour),
        ("Shadow colour", "Blue", "Brown", \.shadowWarmth),
        ("Morning light", "Fresh", "Golden", \.morning), ("Lamps", "Amber", "Peach", \.lamps), ("Blues", "Grey", "Blue", \.blues), ("Faded blacks", "Off", "Faded", \.fade)]

    func map(_ c: (Double, Double, Double)) -> (Double, Double, Double) {
        if self == .none { return c }
        var (r, g, b) = c
        func each(_ f: (Double) -> Double) { r = f(r); g = f(g); b = f(b) }
        func luma() -> Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }
        let w = warmth / 100, t = tint / 100
        // Blown-out white stays white, so a bright window never turns orange or pink.
        let keep = 1 - pow(min(r, g, b), 6)
        r *= 1 + 0.16 * w * keep; b *= 1 - 0.22 * w * keep; g *= 1 - 0.1 * t * keep
        if brightness != 0 { let p = pow(2, -brightness / 100); each { pow(max(0, $0), p) } }
        let k = contrast / 100
        each { x in let v = min(1, max(0, x)); return k >= 0 ? v + (v * v * (3 - 2 * v) - v) * k : v + (0.42 - v) * -k * 0.45 }
        var y = luma()
        let gain = (1 + shadows / 100 * 0.75 * pow(1 - y, 3)) * (1 + highlights / 100 * 0.3 * y * y)
        each { $0 * gain }
        y = luma()
        let s = colour >= 0 ? 1 + colour / 100 * 0.8 : 1 + colour / 100
        each { y + ($0 - y) * s }
        let sh = shadowWarmth / 100 * pow(max(0, 1 - y), 2) * min(1, y * 8)
        r += 0.045 * sh; g += 0.006 * sh; b -= 0.045 * sh
        if morning != 0 || lamps != 0 || blues != 0 {
            func ramp(_ x: Double, _ a: Double, _ b: Double) -> Double { let t = min(1, max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
            y = luma()
            let top = max(r, g, b), low = min(r, g, b), sat = top > 0.001 ? (top - low) / top : 0
            // Lamps: yellow-orange and bright. Skin is redder or darker, so it is left out.
            let yellow = r >= g && g > b ? ramp((g - b) / max(0.001, r - b), 0.45, 0.62) : 0
            let lamp = yellow * ramp(y, 0.42, 0.62) * ramp(sat, 0.22, 0.4) * lamps / 100
            b += (r - b) * 0.5 * lamp; g += (r - g) * 0.12 * lamp
            // Morning light: the bright, pale parts.
            let pale = ramp(y, 0.5, 0.9) * (1 - ramp(sat, 0.25, 0.45)) * morning / 100
            r += 0.035 * pale; g -= 0.02 * pale; b -= 0.075 * pale
            // Blues: greys and blues in the darker middle turn blue-green, strongest where lighter, so they fade back to grey in the folds.
            let cool = (1 - ramp((r - b) / max(0.001, top), 0.1, 0.3)) * ramp(y, 0.1, 0.34) * (1 - ramp(y, 0.36, 0.54)) * blues / 100
            if cool >= 0 { r -= 0.26 * r * cool; g += 0.02 * g * cool; b += 0.14 * b * cool } else { r += (y - r) * -cool; g += (y - g) * -cool; b += (y - b) * -cool }
        }
        let f = max(0, fade) / 100 * 0.12
        each { min(1, max(0, f + $0 * (1 - f))) }
        return (r, g, b)
    }

    // MARK: Matching a picture

    typealias Pixel = (Double, Double, Double)
    static func pixels(_ i: CGImage, crop: CGRect? = nil) -> [Pixel] {
        let w = 64, h = 36; var d = [UInt8](repeating: 0, count: w * h * 4)
        let part = crop.flatMap { i.cropping(to: $0) } ?? i
        guard let c = CGContext(data: &d, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
        c.interpolationQuality = .medium; c.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let p = c.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        return (0..<w * h).map { (Double(p[$0 * 4]) / 255, Double(p[$0 * 4 + 1]) / 255, Double(p[$0 * 4 + 2]) / 255) }
    }
    /// How a picture feels, in 13 numbers: how bright its dark, middle and light parts are, what colour each is, how colourful it is, and how much blue it holds.
    static func feel(_ px: [Pixel]) -> [Double] {
        guard !px.isEmpty else { return [] }
        var s: [(y: Double, c: Pixel)] = []; s.reserveCapacity(px.count)
        var chroma = 0.0
        for p in px {
            let y: Double = 0.2126 * p.0 + 0.7152 * p.1 + 0.0722 * p.2
            s.append((y, p)); chroma += max(p.0, p.1, p.2) - min(p.0, p.1, p.2)
        }
        s.sort { $0.y < $1.y }
        let n = Double(s.count)
        var o: [Double] = [0.05, 0.25, 0.5, 0.75, 0.93].map { s[Int($0 * n)].y }
        let zones: [(Double, Double)] = [(0, 0.25), (0.35, 0.65), (0.75, 0.95)]
        for z in zones {
            let m = mean(s[Int(z.0 * n)..<Int(z.1 * n)].map(\.c))
            o.append((m.0 - m.1) * 2); o.append((m.1 - m.2) * 2)
        }
        o.append(chroma / n * 1.5)
        // Blues on their own: an average hides them when the rest of the picture is warm.
        o.append(px.reduce(0) { $0 + max(0, $1.2 - $1.0) } / n * 5)
        return o
    }
    static func mean(_ p: [Pixel]) -> Pixel {
        var o: Pixel = (0, 0, 0); let n = Double(max(1, p.count))
        for x in p { o.0 += x.0; o.1 += x.1; o.2 += x.2 }
        return (o.0 / n, o.1 / n, o.2 / n)
    }
    static func distance(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).reduce(0) { $0 + pow($1.0 - $1.1, 2) } }

    /// The biggest face, in pixels from the top left.
    static func face(_ i: CGImage) -> CGRect? {
        let q = VNDetectFaceRectanglesRequest(); try? VNImageRequestHandler(cgImage: i).perform([q])
        guard let b = q.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width })?.boundingBox else { return nil }
        let w = Double(i.width), h = Double(i.height)
        return CGRect(x: b.minX * w, y: (1 - b.maxY) * h, width: b.width * w, height: b.height * h).insetBy(dx: b.width * w * 0.2, dy: b.height * h * 0.2)
    }

    /// Finds the correction that gives the camera picture the feel of the reference, without spoiling the face.
    static func match(_ live: CGImage, to reference: CGImage, look: Grade) -> Adjust {
        let base = pixels(live).map { look.map($0.0, $0.1, $0.2) }, goal = feel(pixels(reference))
        let skin = face(live).map { pixels(live, crop: $0).map { look.map($0.0, $0.1, $0.2) } } ?? []
        let was = mean(skin)
        func cost(_ a: Adjust) -> Double {
            var c = distance(feel(base.map(a.map)), goal)
            if !skin.isEmpty {
                let f = mean(skin.map(a.map)), y = 0.2126 * f.0 + 0.7152 * f.1 + 0.0722 * f.2
                let y0 = 0.2126 * was.0 + 0.7152 * was.1 + 0.0722 * was.2
                let murky: Double = max(0, min(0.3, y0) - y), glaring: Double = max(0, y - 0.62)
                let red: Double = f.0 / max(0.02, f.1) - was.0 / max(0.02, was.1), blue: Double = f.2 / max(0.02, f.1) - was.2 / max(0.02, was.1)
                c += 12 * (murky * murky + glaring * glaring) + 4 * (red * red + blue * blue)
            }
            for s in sliders { let v = a[keyPath: s.path] / 100; c += v * v * 0.004 }  // no bigger than it needs to be
            return c
        }
        // Pushing these further turns a bright window flat grey.
        func floor(_ p: WritableKeyPath<Adjust, Double>) -> Double { p == \.fade ? 0 : p == \.highlights || p == \.contrast ? -35 : -80 }
        var a = Adjust(), best = cost(a), step = 32.0
        while step >= 1 {
            var better = false
            for s in sliders { for d in [step, -step] {
                var n = a; n[keyPath: s.path] = min(80, max(floor(s.path), a[keyPath: s.path] + d))
                let c = cost(n); if c < best - 1e-7 { a = n; best = c; better = true; break }
            } }
            if !better { step /= 2 }
        }
        return a
    }
}

/// Sliders and picture matching, opened from the Look row.
struct CorrectView: View {
    let d: Director
    @ObservedObject var frames: FrameStore
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Colour correction").font(.headline)
            HStack(spacing: 8) {
                Button {
                    let p = NSOpenPanel(); p.allowedContentTypes = [.image]; p.prompt = "Match"
                    if p.runModal() == .OK, let u = p.url { d.match(NSImage(contentsOf: u)) }
                } label: {
                    Text("Match a picture…").frame(maxWidth: .infinity)
                }
                Button {
                    d.match(NSImage(pasteboard: .general))
                } label: {
                    Text("Match copied picture").frame(maxWidth: .infinity)
                }.help("Copy a picture anywhere, then click this.")
            }
            ForEach(Adjust.sliders, id: \.name) { s in
                VStack(alignment: .leading, spacing: 1) {
                    HStack {
                        Text(s.name).font(.callout)
                        Spacer()
                        Text("\(Int(frames.adjust[keyPath: s.path]))").font(.callout.monospacedDigit())
                    }
                    Slider(value: Binding(get: { frames.adjust[keyPath: s.path] }, set: { v in var a = frames.adjust; a[keyPath: s.path] = v.rounded(); d.correct(a) }),
                           in: (s.path == \.fade ? 0 : -100)...100) {
                        Text(s.name)
                    } minimumValueLabel: {
                        endpoint(s.low, alignment: .leading)
                    } maximumValueLabel: {
                        endpoint(s.high, alignment: .trailing)
                    }
                    .labelsHidden().controlSize(.small)
                }
            }
            HStack { Button("Reset") { d.correct(.none) }.disabled(frames.adjust == .none); Spacer(); Button("Done") { d.correcting = false }.keyboardShortcut(.defaultAction) }
            Text("To keep it, use the \u{2026} menu beside a set and save what you have now.")
                .font(.caption).foregroundStyle(Color.primary.opacity(0.76)).fixedSize(horizontal: false, vertical: true)
        }.padding(16).frame(width: 360)
    }

    private func endpoint(_ text: String, alignment: Alignment) -> some View {
        Text(text).font(.caption).foregroundStyle(Color.primary.opacity(0.76))
            .frame(width: 48, alignment: alignment)
    }
}
