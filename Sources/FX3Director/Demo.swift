import AppKit
import CoreImage

/// A pretend FX3 whose picture reacts to its settings, for practice and for testing the director.
@MainActor enum Demo {
    static func props() -> [UInt16: SonyProp] {
        var out: [UInt16: SonyProp] = [:]
        func add(_ code: UInt16, _ type: UInt16, _ cur: Int64, _ o: [Int64], _ w: Bool = true) {
            out[code] = SonyProp(code: code, type: type, writable: w, current: cur, options: o)
        }
        func sh(_ d: Int64) -> Int64 { 1 << 16 | d }
        add(Setting.mode.code, 6, 0x78053, [0x78050, 0x78051, 0x78052, 0x78053])
        add(Setting.profile.code, 2, 11, Array(0...11))
        add(Setting.wb.code, 4, 2, [2, 4, 6, 0x8010, 0x8011, 0x8012])
        add(Setting.kelvin.code, 4, 9000, Array(stride(from: 2500, through: 9900, by: 100)), false)
        add(Setting.iris.code, 4, 800, [180, 200, 220, 250, 280, 320, 350, 400, 450, 500, 560, 630, 710, 800, 1100, 1600])
        add(Setting.shutter.code, 6, sh(200), [25, 30, 40, 50, 60, 80, 100, 125, 160, 200, 250, 500, 1000].map(sh))
        add(Setting.iso.code, 6, 400, [100, 200, 400, 640, 800, 1000, 1600, 2000, 3200, 6400, 12800, 25600])
        add(Setting.focus.code, 4, 0x8004, [1, 0x8004])
        add(Code.recState, 2, 0, [], false)
        add(Code.battery, 1, 82, [], false)
        add(Code.mediaTime, 6, 5400, [], false)
        return out
    }

    private static let ctx = CIContext()
    private static let base: CIImage = CIImage(cgImage: scene())

    static func frame(_ cam: SonyCamera, tick: Int) -> CGImage? {
        func n(_ s: Setting, _ d: Double) -> Double { Setting.number(cam.value(s)) ?? d }
        let ev = log2(n(.iso, 800) / 800 * n(.shutter, 0.02) / 0.02 * pow(2.8 / n(.iris, 2.8), 2))
        let k: Double = ["Auto": 6800, "Daylight": 5500, "Tungsten": 3200, "Cloudy": 6500, "Shade": 7500][cam.value(.wb)] ?? n(.kelvin, 5600)
        return frame(ev: ev, kelvin: k, tick: tick)
    }

    static func frame(ev: Double, kelvin k: Double, tick: Int) -> CGImage? {
        let sway = CGFloat(sin(Double(tick) / 12) * 3)
        let img = base.transformed(by: .init(translationX: sway, y: 0)).clampedToExtent()
            .applyingFilter("CIExposureAdjust", parameters: ["inputEV": max(-7, min(7, ev))])
            // The scene is lit at 5600K; a higher camera setting warms the picture.
            .applyingFilter("CITemperatureAndTint", parameters: ["inputNeutral": CIVector(x: k, y: 0), "inputTargetNeutral": CIVector(x: 5600, y: 0)])
        return ctx.createCGImage(img, from: CGRect(x: 0, y: 0, width: 1280, height: 720))
    }

    private static func scene() -> CGImage {
        let c = CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
        func grad(_ a: CGColor, _ b: CGColor, _ p: CGPoint, _ q: CGPoint) {
            c.drawLinearGradient(CGGradient(colorsSpace: nil, colors: [a, b] as CFArray, locations: nil)!, start: p, end: q, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        grad(rgb(0.34, 0.36, 0.38), rgb(0.12, 0.13, 0.15), .init(x: 0, y: 500), .init(x: 1280, y: 200))
        c.setFillColor(rgb(0.85, 0.88, 0.92)); c.fill(CGRect(x: 60, y: 330, width: 190, height: 290))       // window
        c.setFillColor(rgb(0.95, 0.72, 0.4)); c.fillEllipse(in: CGRect(x: 1060, y: 400, width: 70, height: 70)) // lamp
        c.setFillColor(rgb(0.26, 0.19, 0.14)); c.fill(CGRect(x: 0, y: 0, width: 1280, height: 90))           // desk
        c.saveGState()
        c.addPath(CGPath(roundedRect: CGRect(x: 450, y: -60, width: 380, height: 330), cornerWidth: 120, cornerHeight: 120, transform: nil))
        c.clip(); grad(rgb(0.22, 0.3, 0.42), rgb(0.1, 0.14, 0.2), .init(x: 450, y: 0), .init(x: 830, y: 0)); c.restoreGState()
        c.saveGState()
        c.addRect(CGRect(x: 600, y: 230, width: 80, height: 90)); c.addEllipse(in: CGRect(x: 545, y: 290, width: 190, height: 250))
        c.clip(); grad(rgb(0.82, 0.62, 0.5), rgb(0.42, 0.28, 0.21), .init(x: 560, y: 0), .init(x: 740, y: 0)); c.restoreGState()
        c.setFillColor(rgb(0.1, 0.07, 0.06))
        c.fillEllipse(in: CGRect(x: 540, y: 455, width: 200, height: 110))
        c.fillEllipse(in: CGRect(x: 595, y: 415, width: 20, height: 12)); c.fillEllipse(in: CGRect(x: 665, y: 415, width: 20, height: 12))
        c.setFillColor(rgb(0.5, 0.25, 0.22)); c.fill(CGRect(x: 612, y: 338, width: 56, height: 9))
        return c.makeImage()!
    }
}
