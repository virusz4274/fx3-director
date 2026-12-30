import SwiftUI
import AppKit
import AVFoundation

/// Checks that run without a camera: `FX3Director --selftest` and `--directortest`.
@MainActor enum Tests {
    static func offline() -> Bool {
        var ok = true
        func check(_ name: String, _ c: Bool) { print(c ? "ok    \(name)" : "FAIL  \(name)"); ok = ok && c }
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        put(UInt64(4))
        // ISO, enum, plus the second list newer bodies send
        put(UInt16(0xD21E)); put(UInt16(6)); put(UInt8(1)); put(UInt8(1)); put(UInt32(0)); put(UInt32(800)); put(UInt8(2))
        put(UInt16(3)); [UInt32(0xFFFFFF), 800, 1600].forEach { put($0) }
        put(UInt16(2)); [UInt32(800), 1600].forEach { put($0) }
        // a string property to skip
        put(UInt16(0xD0AA)); put(UInt16(0xFFFF)); put(UInt8(0)); put(UInt8(1)); put(UInt8(0)); put(UInt8(2)); put(UInt16(65)); put(UInt16(0)); put(UInt8(0))
        // Kelvin range, greyed out
        put(UInt16(0xD20F)); put(UInt16(4)); put(UInt8(1)); put(UInt8(0)); put(UInt16(0)); put(UInt16(5600)); put(UInt8(1)); put(UInt16(2500)); put(UInt16(9900)); put(UInt16(100))
        // battery, signed
        put(UInt16(0xD218)); put(UInt16(1)); put(UInt8(0)); put(UInt8(2)); put(Int8(0)); put(Int8(-1)); put(UInt8(0))
        let p = PTP.parseProps(d)
        check("all four properties parsed", p.count == 4)
        check("ISO value, options, writable", p[0xD21E]?.current == 800 && p[0xD21E]?.options.count == 3 && p[0xD21E]?.writable == true)
        check("greyed-out setting is locked", p[0xD20F]?.writable == false && p[0xD20F]?.options.count == 75)
        check("signed value", p[0xD218]?.current == -1)
        check("cut-off data doesn't crash", (0..<d.count).allSatisfy { PTP.parseProps(d.prefix($0)).count <= 4 })
        check("labels", Setting.shutter.label(1 << 16 | 50) == "1/50" && Setting.iris.label(280) == "f/2.8" && Setting.iso.label(0xFFFFFF) == "Auto" && Setting.shutter.label(300 << 16 | 10) == "30s")
        check("match exact, near, refuse far", p[0xD21E]!.match("1600", for: .iso) == 1600 && p[0xD21E]!.match("ISO 1500", for: .iso) == 1600 && p[0xD21E]!.match("12800", for: .iso) == nil)
        check("encode by type", p[0xD21E]!.encode(800) == Data([0x20, 3, 0, 0]))
        check("command bytes", PTP.command(0x9205, [0xD21E], tid: 7) == Data([16, 0, 0, 0, 1, 0, 5, 0x92, 7, 0, 0, 0, 0x1E, 0xD2, 0, 0]))
        check("live view JPEG found", PTP.jpeg(in: Data([8, 0, 0, 0, 9, 9, 9, 9, 0xFF, 0xD8, 0xFF, 1]))?.first == 0xFF)
        // Talking to the director
        func said(_ t: String, _ dir: Bool = true) -> Spoken { Spoken(t, directing: dir, name: { [.day2: "Soft home", .day3: "Dark study", .night1: "Warm lounge"][$0] ?? $0.rawValue }) }
        check("hears done and skip", said("Okay, done.") == .done && said("I did it") == .done && said("Skip this one") == .skip && said("Done.", false) == .talk("Done."))
        check("okay isn't done", said("Okay") == .ack && said("Hold on.") == .ack)
        check("hears stop", said("Stop.") == .stop && said("Director, stop", false) == .stop)
        check("hears a set by name or number", said("Can you switch to dark study?", false) == .set(.day3) && said("Try set two") == .set(.day2) && said("Go to set 3", false) == .set(.day3))
        check("a question isn't a command", said("What is dark study for?") == .talk("What is dark study for?") && said("I can't move the chair") == .talk("I can't move the chair"))
        check("answers only to its name", Director.called("Director, make it warmer") == "make it warmer" && Director.called("Hey director") == "" && Director.called("The directors of the company") == nil && Director.called("I spoke to the director") == nil)
        // Colour correction
        let grey = stride(from: 0.0, through: 1, by: 0.05).map { ($0, $0, $0) }, px = (0..<900).map { i in (Double(i % 30) / 30, Double(i / 30) / 30, 0.3) }
        func far(_ a: Adjust, _ b: Adjust.Pixel) -> Adjust.Pixel { a.map(b) }
        check("no correction changes nothing", px.allSatisfy { let o = Adjust.none.map($0); return o == $0 })
        check("each slider moves the right way", far(Adjust(brightness: 40), (0.4, 0.4, 0.4)).1 > 0.45 && far(Adjust(warmth: 50), (0.4, 0.4, 0.4)).0 > 0.4 && far(Adjust(warmth: 50), (0.4, 0.4, 0.4)).2 < 0.4 && far(Adjust(shadows: -60), (0.1, 0.1, 0.1)).1 < 0.1 && far(Adjust(tint: 50), (0.4, 0.4, 0.4)).1 < 0.4 && far(Adjust(fade: 100), (0, 0, 0)).1 > 0.1)
        check("warm keeps blown-out white white", { let o = far(Adjust(warmth: 80, tint: 40), (1, 1, 1)); return min(o.0, o.1, o.2) > 0.98 }())
        // Every slider at both ends, on its own: brighter in must never come out darker, which would show as ugly bands.
        check("no slider makes bands", Adjust.sliders.allSatisfy { s in [-100.0, 100].allSatisfy { v in
            var a = Adjust(); a[keyPath: s.path] = v; let y = grey.map { let o = a.map($0); return 0.2126 * o.0 + 0.7152 * o.1 + 0.0722 * o.2 }
            return zip(y, y.dropFirst()).allSatisfy { $1 >= $0 - 1e-6 } } })
        let old = #"{"name":"x","about":"","room":"","camera":{},"brightness":1,"kelvin":3000,"hue":0,"saturation":0,"grade":"Warm film"}"#
        check("sets saved before correction still open", (try? JSONDecoder().decode(Recipe.self, from: Data(old.utf8)))?.adjust == nil && (try? JSONDecoder().decode(Recipe.self, from: Data(old.utf8))) != nil)
        return ok
    }

    /// The real director against the demo camera, which starts dark with a too-fast shutter.
    static func director() async -> Bool {
        let f = FrameStore(), cam = Camera(frames: f), d = Director(camera: cam, frames: f)
        d.speak = false; d.brief = "Talking head, one person at a desk, warm and cinematic, 24p"
        cam.startDemo()
        try? await Task.sleep(for: .seconds(1))
        func state(_ t: String) { print("\(t): " + Setting.allCases.map { "\($0.rawValue)=\(cam.value($0))" }.joined(separator: " ") + "\n   " + (f.image.flatMap(FrameStats.init).map { "\($0)" } ?? "no frame")) }
        state("before")
        let t = Date(), m0 = f.image.flatMap(FrameStats.init)?.mean ?? 0
        do { try await d.lookOnce() } catch { print("error: \(error.localizedDescription)"); return false }
        print(String(format: "look took %.1fs", Date().timeIntervalSince(t)))
        try? await Task.sleep(for: .seconds(1))
        state("after")
        d.notes.forEach { print(" - \($0.text)") }
        try? await cam.startRecording()
        let locked: Bool
        do { _ = try await cam.set(.iso, to: "800"); locked = false } catch { locked = true }
        print("settings locked while recording: \(locked)")
        try? await cam.stopRecording()
        return locked && !cam.recording && (f.image.flatMap(FrameStats.init)?.mean ?? 0) > m0
    }

    /// `--probe out.jpg`: connects to the real camera, lists its settings, saves one live picture. Never records.
    /// Add `--settest` to nudge ISO one step and put it back.
    static func probe() async -> Bool {
        let f = FrameStore(), cam = Camera(frames: f)
        cam.start()
        for _ in 0..<150 { // up to 30 s
            if cam.isReady { break }
            if case .problem(let t) = cam.link { print("problem: \(t)"); return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        print("link: \(cam.link)")
        guard cam.isReady else { return false }
        try? await Task.sleep(for: .seconds(3))
        for s in Setting.allCases {
            let p = cam.props[s.code]
            print("\(s.rawValue): \(cam.value(s)) type=\(p?.type ?? 0) raw=\(p?.current ?? -1) writable=\(p?.writable ?? false) options(\(p?.options.count ?? 0)): \(cam.options(s).prefix(60).joined(separator: " "))")
        }
        for (n, c) in [("battery", Code.battery), ("recState", Code.recState), ("mediaTime", Code.mediaTime), ("overheat", Code.overheat), ("priority", Code.priority), ("liveViewStatus", 0xD221), ("fileFormat", 0xD241), ("recSetting", 0xD242), ("slot1", 0xD248), ("slot2", 0xD256)] {
            print("\(n): \(cam.props[c].map { "\($0.current) writable=\($0.writable) options=\($0.options.prefix(12))" } ?? "absent")")
        }
        print("all codes: " + cam.props.keys.sorted().map { String($0, radix: 16) }.joined(separator: " "))
        var ok = false
        if let i = f.live, let j = StudioJPEG.encode(i), let k = CommandLine.arguments.firstIndex(of: "--probe"), CommandLine.arguments.count > k + 1 {
            try? j.write(to: URL(fileURLWithPath: CommandLine.arguments[k + 1])); ok = true
            print("live picture \(i.width)x\(i.height); \(FrameStats(i).map { "\($0)" } ?? "")")
        } else { print("no live picture") }
        if CommandLine.arguments.contains("--settest") {
            let was = cam.value(.iso), o = cam.options(.iso).filter { $0 != "Auto" }
            if let i = o.firstIndex(of: was), o.count > 1 {
                do {
                    let got = try await cam.set(.iso, to: o[i + 1 < o.count ? i + 1 : i - 1])
                    let back = try await cam.set(.iso, to: was)
                    print("ISO test: \(was) -> \(got) -> \(back)")
                } catch { print("ISO test failed: \(error.localizedDescription); now \(cam.value(.iso))"); ok = false }
            } else { print("ISO test skipped: ISO is \(was), options \(o.count)") }
        }
        cam.shutdown()
        try? await Task.sleep(for: .seconds(1))
        return ok
    }

    /// `--shottest`: writes a script, then sets up, records and reviews its first shot on the demo camera.
    static func wholeShot() async -> Bool {
        let f = FrameStore(), cam = Camera(frames: f), d = Director(camera: cam, frames: f)
        d.persists = false; d.speak = false; d.brief = "A 10 second hello for Instagram from my desk, two shots at most, warm mood"
        let t = Date()
        func log(_ s: String) { print(String(format: "%5.1fs  ", Date().timeIntervalSince(t)) + s) }
        cam.startDemo(); try? await Task.sleep(for: .seconds(1))
        d.writeScript(); while d.busy != nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let s = d.script, !s.shots.isEmpty else { d.notes.forEach { print($0.text) }; return false }
        log("script: \(s.title)"); s.shots.forEach { log("  \($0.title) [\($0.seconds)s] \($0.line)") }
        var rolled: Date?, length = 0.0
        d.runShot()
        repeat {
            if cam.recording, rolled == nil { rolled = Date(); log("recording") }
            if !cam.recording, let r = rolled, length == 0 { length = Date().timeIntervalSince(r); log(String(format: "stopped after %.1fs, planned %.1fs", length, s.shots[0].duration + 2)) }
            if d.busy == nil { break }
            try? await Task.sleep(for: .milliseconds(50))
        } while Date().timeIntervalSince(t) < 30
        d.notes.forEach { log("- \($0.text)") }
        guard rolled != nil, d.busy == nil, d.shot?.takes == 1, !d.notes.contains(where: { $0.kind == .problem }) else { return false }
        // Stop must always win, even pressed right as a take begins.
        d.toggleRecord(); d.stopEverything(); try? await Task.sleep(for: .seconds(1))
        log("still recording after Stop: \(cam.recording)")
        return !cam.recording && abs(length - s.shots[0].duration - 2) < 1.5
    }

    /// `--setall folder`: changes kelvin, iris, shutter and ISO on the real camera, one at a time, with a picture of each, then restores them.
    static func setAll() async -> Bool {
        let f = FrameStore(), cam = Camera(frames: f)
        let dir = URL(fileURLWithPath: CommandLine.arguments.last!)
        cam.start()
        for _ in 0..<100 where !cam.isReady { try? await Task.sleep(for: .milliseconds(200)) }
        guard cam.isReady, !cam.recording else { print("not ready: \(cam.link), recording \(cam.recording)"); return false }
        try? await Task.sleep(for: .seconds(2))
        func shot(_ n: String) -> String {
            guard let i = f.live else { return "no live frame" }
            if let j = StudioJPEG.encode(i, width: 640) { try? j.write(to: dir.appendingPathComponent("set-\(n).jpg")) }
            return FrameStats(i).map { String(format: "brightness %.0f, RGB %.0f/%.0f/%.0f", $0.mean, $0.r, $0.g, $0.b) } ?? ""
        }
        print("start: " + Setting.allCases.map { "\($0.rawValue)=\(cam.value($0))" }.joined(separator: " "))
        print("start picture: \(shot("start"))")
        var ok = true
        for (s, options) in [(Setting.kelvin, ["6500K", "4500K"]), (.iris, ["f/5.6", "f/8"]), (.shutter, ["1/200", "1/100"]), (.iso, ["3200", "1600"])] {
            let was = cam.value(s), target = options.first { $0 != was }!
            do {
                let got = try await cam.set(s, to: target)
                try? await Task.sleep(for: .milliseconds(1200))
                print("\(s.title): \(was) -> \(got) (camera reports \(cam.value(s))); \(shot(s.rawValue))")
            } catch { print("\(s.title): FAILED \(error.localizedDescription)"); ok = false }
            do { print("   restored to \(try await cam.set(s, to: was))") } catch { print("   RESTORE FAILED: \(error.localizedDescription)"); ok = false }
        }
        try? await Task.sleep(for: .seconds(1))
        print("end:   " + Setting.allCases.map { "\($0.rawValue)=\(cam.value($0))" }.joined(separator: " "))
        cam.shutdown(); try? await Task.sleep(for: .seconds(1))
        return ok
    }

    /// `--rectest`: records about three seconds on the real camera and checks that it starts, locks settings and stops.
    static func realRecord() async -> Bool {
        let f = FrameStore(), cam = Camera(frames: f)
        cam.start()
        for _ in 0..<75 where !cam.isReady { try? await Task.sleep(for: .milliseconds(200)) }
        guard cam.isReady, !cam.recording else { print("not ready: \(cam.link), already recording: \(cam.recording)"); return false }
        try? await Task.sleep(for: .seconds(1))
        print("mode \(cam.value(.mode)), \(cam.minutesLeft ?? -1) min on card")
        var ok = true, t = Date()
        do { try await cam.startRecording(); print(String(format: "started, confirmed by camera in %.1fs", Date().timeIntervalSince(t))) }
        catch { print("start: \(error.localizedDescription)"); ok = false }
        if ok {
            try? await Task.sleep(for: .seconds(3))
            print("still recording after 3s: \(cam.recording), live picture: \(f.live != nil)")
            ok = cam.recording
            do { _ = try await cam.set(.iso, to: "800"); print("settings NOT locked"); ok = false } catch { print("settings locked: yes") }
        }
        t = Date()
        // Always try to stop, whatever happened above.
        for _ in 0..<3 {
            do { try await cam.stopRecording(); break } catch { print("stop: \(error.localizedDescription)"); ok = false }
        }
        print(String(format: "stop took %.1fs", Date().timeIntervalSince(t)))
        try? await Task.sleep(for: .seconds(2))
        print("recording now: \(cam.recording), state \(cam.props[Code.recState]?.current ?? -1)")
        ok = ok && !cam.recording
        cam.shutdown(); try? await Task.sleep(for: .seconds(1))
        return ok
    }

    /// `--cleantest in.mov out.mov`: cleans a copy, times it, and compares the two files.
    static func skin() async -> Bool {
        let u = CommandLine.arguments.suffix(2).map { URL(fileURLWithPath: $0) }
        do {
            // Through the app's own queue, as after a recording.
            let t = Date(), q = CleanQueue(); var said: [String] = [], bad = false
            q.report = { ok, s in said.append(s); bad = bad || !ok }
            let made = CleanQueue.target(u[0]); q.add([u[0]])
            while said.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            print(said[0]); if bad { return false }
            try FileManager.default.moveItem(at: made, to: u[1])
            let took = Date().timeIntervalSince(t); var info: [(Double, Int, Int)] = []
            for f in u {
                let a = AVURLAsset(url: f), v = try await a.loadTracks(withMediaType: .video)[0]
                let r = try AVAssetReader(asset: a), o = AVAssetReaderTrackOutput(track: v, outputSettings: nil); r.add(o); r.startReading()
                var n = 0; while let b = o.copyNextSampleBuffer() { n += b.numSamples }
                info.append((try await a.load(.duration).seconds, n, try await a.loadTracks(withMediaType: .audio).count))
            }
            print("before \(info[0]), after \(info[1]) (seconds, frames, sound tracks); took \(String(format: "%.1f", took))s = \(String(format: "%.1f", info[0].0 / took))x real time")
            return info[0].1 == info[1].1 && info[0].2 == info[1].2 && abs(info[0].0 - info[1].0) < 0.1
        } catch { print("FAILED: \(error.localizedDescription)"); return false }
    }

    /// `--matchpairs folder`: the same scene through USB and HDMI under many light colours, for working out how they differ. Restores everything.
    static func pairs() async -> Bool {
        let f = FrameStore(), cam = Camera(frames: f), o = OBS(), a = Amaran(), dir = URL(fileURLWithPath: CommandLine.arguments.last!)
        cam.start(); await a.connect()
        for _ in 0..<75 where !cam.isReady { try? await Task.sleep(for: .milliseconds(200)) }
        guard cam.isReady, let was = a.lights.first else { print("not ready"); return false }
        let iso = cam.value(.iso); var n = 0
        do {
            try await o.ensure(); f.grade = .off
            try await o.call("SetSourceFilterEnabled", ["sourceName": OBS.camera, "filterName": "Look", "filterEnabled": false])
            for (name, b, k, h, s, i) in [("warm", 20.0, 3000, 0, 0, iso), ("white", 50, 5600, 0, 0, iso), ("cool", 50, 10000, 0, 0, iso), ("red", 50, 0, 0, 100, iso), ("green", 50, 0, 120, 100, iso), ("blue", 50, 0, 235, 100, iso), ("teal", 50, 0, 185, 90, iso), ("bright", 50, 5600, 0, 0, "640")] {
                try await cam.set(.iso, to: i); try await a.set(was.id, on: true, brightness: b, kelvin: k == 0 ? 5600 : k, hue: h, saturation: s)
                try await Task.sleep(for: .milliseconds(1100))
                guard let q = try await o.picture(of: OBS.camera, width: 1024), let p = f.live else { continue }
                for (t, x) in [("usb", p), ("obs", q)] { try NSBitmapImageRep(cgImage: x).representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name)-\(t).png")) }
                n += 1
            }
        } catch { print("FAILED: \(error.localizedDescription)") }
        _ = try? await cam.set(.iso, to: iso); let r = try? await a.set(was.id, on: was.on, brightness: was.brightness, kelvin: was.kelvin)
        try? await o.use(Grade(rawValue: UserDefaults.standard.string(forKey: "grade") ?? "") ?? .off)
        print("\(n) pairs; restored light \(Int(r?.brightness ?? -1))% \(r?.kelvin ?? 0)K, ISO \(cam.value(.iso))")
        cam.shutdown(); try? await Task.sleep(for: .seconds(1)); return n == 8
    }

    /// `--matchtest folder`: the same moment through USB (this app) and HDMI (OBS), with each look, side by side in numbers.
    static func match() async -> Bool {
        func tones(_ i: CGImage) -> [[Double]] {
            let w = 192, h = 108; var p = [UInt8](repeating: 0, count: w * h * 4)
            let c = CGContext(data: &p, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            c.draw(i, in: CGRect(x: 0, y: 0, width: w, height: h))
            let v = (0..<w * h).map { [Double(p[$0 * 4]), Double(p[$0 * 4 + 1]), Double(p[$0 * 4 + 2])] }.sorted { $0[0] * 0.21 + $0[1] * 0.72 + $0[2] * 0.07 < $1[0] * 0.21 + $1[1] * 0.72 + $1[2] * 0.07 }
            return [0.05, 0.25, 0.5, 0.75, 0.95].map { q in let k = Int(q * Double(v.count)), s = v[(k - 300)..<(k + 300)]; return (0..<3).map { j in s.reduce(0) { $0 + $1[j] } / 600 } }
        }
        func line(_ t: [[Double]]) -> String { t.map { $0.map { String(format: "%3.0f", $0) }.joined(separator: "/") }.joined(separator: "  ") }
        let f = FrameStore(), cam = Camera(frames: f), o = OBS(), dir = URL(fileURLWithPath: CommandLine.arguments.last!)
        cam.start()
        do {
            try await o.ensure()
            let live = try await o.call("GetSourceFilterList", ["sourceName": OBS.camera]); print("OBS look when I arrived: \(live["filters"] ?? "")")
            for _ in 0..<75 where !cam.isReady { try await Task.sleep(for: .milliseconds(200)) }
            try await Task.sleep(for: .seconds(1.5))
            let was = Grade(rawValue: UserDefaults.standard.string(forKey: "grade") ?? "") ?? .off; var worst = 0.0
            let strong = Adjust(brightness: -25, contrast: 20, shadows: -15, highlights: -30, warmth: 30, tint: 5, colour: -30, shadowWarmth: 50, fade: 20)
            for (g, fix) in [(Grade.off, Adjust.none), (.amber, .none), (.natural, strong), (.night, .none), (.natural, .none)] {
                f.grade = g; f.adjust = fix; try await o.use(g, fix); try await Task.sleep(for: .seconds(1))
                guard let b = try await o.picture(of: OBS.camera, width: 1024), let a = f.graded else { print("no picture"); return false }
                let x = tones(a), y = tones(b); print("\(g.rawValue)\(fix == .none ? "" : " + correction")\n   app  \(line(x))\n   OBS  \(line(y))")
                worst = max(worst, zip(x, y).flatMap { zip($0, $1).map { abs($0 - $1) } }.max() ?? 0)
                for (n, i) in [("app", a), ("obs", b)] { try StudioJPEG.encode(i)?.write(to: dir.appendingPathComponent("match-\(g.rawValue)-\(n).jpg")) }
            }
            // And the recorded file itself, against the USB picture taken while it recorded.
            f.grade = .amber; try await o.use(.amber); try await Task.sleep(for: .seconds(1))
            try await o.call("StartRecord"); try await Task.sleep(for: .seconds(3))
            let during = f.graded; try await Task.sleep(for: .seconds(1))
            let path = (try await o.call("StopRecord"))["outputPath"] as? String ?? ""; try await Task.sleep(for: .seconds(2))
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path))); gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
            let shot = try await gen.image(at: CMTime(seconds: 3, preferredTimescale: 600)).image
            if let during { let x = tones(during), y = tones(shot); print("Recorded file \(path)\n   app  \(line(x))\n   file \(line(y))"); worst = max(worst, zip(x, y).flatMap { zip($0, $1).map { abs($0 - $1) } }.max() ?? 0) }
            try await o.use(was); print("biggest difference: \(Int(worst)) of 255")
            cam.shutdown(); try await Task.sleep(for: .seconds(1)); return worst < 10
        } catch { print("FAILED: \(error.localizedDescription)"); return false }
    }

    /// `--soundtest`: records a pretend call while a voice plays into the AirPods, then checks that voice is on track 3.
    static func callSound() async -> Bool {
        let o = OBS()
        func play(_ to: String?) async {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = (to.map { ["-a", $0] } ?? []) + ["Hello, this is the other person on the call."]
            try? p.run(); var top = (you: 0.0, them: 0.0)
            while p.isRunning { try? await Task.sleep(for: .milliseconds(100)); top.you = max(top.you, o.sound.levels.you); top.them = max(top.them, o.sound.levels.them) }
            print("played to \(to ?? Voice.output) (exit \(p.terminationStatus)): meters you \(String(format: "%.4f", top.you)), them \(String(format: "%.4f", top.them))")
        }
        do {
            try await o.ensure()
            guard !o.active else { print("already recording, leaving it alone"); return false }
            try await o.use(.call); try await Task.sleep(for: .seconds(1)); try await o.startRecording()
            await play("headphones"); await play(nil)
            guard let p = try await o.stopRecording() else { return false }
            print("saved \(p)"); try await Task.sleep(for: .seconds(1))
            var peaks: [Double] = []
            let a = AVURLAsset(url: URL(fileURLWithPath: p))
            for t in try await a.loadTracks(withMediaType: .audio) {
                let r = try AVAssetReader(asset: a), out = AVAssetReaderTrackOutput(track: t, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
                r.add(out); r.startReading(); var line = "", top = 0.0, sec = 0.0
                while let b = out.copyNextSampleBuffer(), let d = b.dataBuffer {
                    let v = try d.dataBytes().withUnsafeBytes { $0.bindMemory(to: Int16.self).map { abs(Double($0)) }.max() ?? 0 } / 32768
                    top = max(top, v); sec += b.duration.seconds
                    if sec >= 1 { line += v > 0.003 ? "#" : "."; sec = 0 }
                }
                peaks.append(top); print("track \(peaks.count): loudest \(String(format: "%.4f", top))  by second: \(line)")
            }
            return peaks.count == 3 && peaks[2] > 0.01
        } catch { print("FAILED: \(error.localizedDescription)"); return false }
    }

    /// `--showreel marks.json`: one OBS recording that steps through every night look, and where each one starts and ends. Speaks to the person. Restores everything.
    static func showreel() async -> Bool {
        let f = FrameStore(), cam = Camera(frames: f), d = Director(camera: cam, frames: f), v = Voice()
        d.persists = false; d.speak = false
        cam.start(); await d.amaran.connect()
        for _ in 0..<75 where !cam.isReady { try? await Task.sleep(for: .milliseconds(200)) }
        guard cam.isReady, let l = d.amaran.lights.first else { print("camera \(cam.link), lights \(d.amaran.state)"); return false }
        var before = Recipe.night[0]
        before.camera = Dictionary(uniqueKeysWithValues: before.camera.keys.compactMap { k in Setting(rawValue: k).map { (k, cam.value($0)) } })
        before.brightness = l.on != false ? l.brightness ?? 18 : 0; before.kelvin = l.kelvin ?? 3000; before.hue = l.hue ?? 0; before.saturation = l.saturation ?? 0
        before.grade = Grade(rawValue: UserDefaults.standard.string(forKey: "grade") ?? "") ?? .off
        before.name = "Natural warm"; before.about = "Natural skin in a warm, bright room. Everyday videos."
        let current = CommandLine.arguments.contains("--current"), file = CommandLine.arguments.firstIndex(of: "--recipes").flatMap { try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[$0 + 1])) }
        let list = current ? [before] : file.flatMap { try? JSONDecoder().decode([Recipe].self, from: $0) } ?? Recipe.night
        print("now: \(before.camera) light \(before.brightness ?? 0)% \(before.kelvin ?? 0)K colour \(before.saturation ?? 0)% look \(before.grade.rawValue)")
        var marks: [[String: Any]] = [], path = "", ok = true
        func clock() async throws -> Double { (try await d.obs.call("GetRecordStatus")["outputDuration"] as? Double ?? 0) / 1000 }
        do {
            try await d.obs.ensure()
            guard try await d.obs.call("GetRecordStatus")["outputActive"] as? Bool != true else { print("OBS is already recording"); return false }
            v.speak(current ? "One more test shot. Please look into the camera for ten seconds." : "Test shots. Please look into the camera and stay relaxed. The light will change \(list.count) times. It takes about \(list.count > 10 ? "two minutes" : "one minute"), and I'll tell you when it's done.")
            try await d.apply(list[0]); try await v.finish()
            try await d.obs.call("StartRecord"); try await Task.sleep(for: .seconds(1))
            for r in list {
                try await d.apply(r); try await Task.sleep(for: .seconds(1.3))
                let off = r.camera.filter { k, v in Setting(rawValue: k).map { cam.value($0) != v } ?? true }; ok = ok && off.isEmpty
                let a = try await clock(); try await Task.sleep(for: .seconds(3.2)); let b = try await clock()
                marks.append(["name": r.name, "about": r.about, "start": a, "end": b]); print(String(format: "%6.1f-%6.1f ", a, b) + r.name + (off.isEmpty ? "" : " MISSED \(off)"))
            }
        } catch { print("FAILED: \(error.localizedDescription)"); ok = false }
        path = (try? await d.obs.call("StopRecord")["outputPath"] as? String) ?? ""
        try? await d.apply(before); try? await d.obs.use(before.grade)
        if let data = try? JSONSerialization.data(withJSONObject: ["path": path, "marks": marks], options: .prettyPrinted) { try? data.write(to: URL(fileURLWithPath: CommandLine.arguments.last!)) }
        d.notes.filter { $0.kind == .problem }.forEach { print("problem: \($0.text)") }
        v.speak("All done, thank you. That's a wrap."); try? await v.finish()
        print(path); cam.shutdown(); try? await Task.sleep(for: .seconds(1)); return ok && !path.isEmpty
    }

    /// `--moods recipes.json folder`: tries each recipe in the file for a picture, then puts the camera and light back.
    static func moods() async -> Bool {
        let a = CommandLine.arguments, k = a.firstIndex(of: "--moods")!, dir = URL(fileURLWithPath: a[k + 2])
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: a[k + 1])), let list = try? JSONDecoder().decode([Recipe].self, from: data) else { print("can't read the recipes"); return false }
        let f = FrameStore(), cam = Camera(frames: f), d = Director(camera: cam, frames: f)
        d.persists = false; d.speak = false
        cam.start(); await d.amaran.connect()
        for _ in 0..<75 where !cam.isReady { try? await Task.sleep(for: .milliseconds(200)) }
        guard cam.isReady, let l = d.amaran.lights.first else { print("camera \(cam.link), lights \(d.amaran.state)"); return false }
        var before = list[0], ok = true
        before.camera = Dictionary(uniqueKeysWithValues: list[0].camera.keys.compactMap { k in Setting(rawValue: k).map { (k, cam.value($0)) } })
        before.brightness = l.on != false ? l.brightness ?? 18 : 0; before.kelvin = l.kelvin ?? 3000; before.hue = l.hue ?? 0; before.saturation = l.saturation ?? 0
        for r in list {
            do { try await d.apply(r) } catch { print(error.localizedDescription); ok = false }
            try? await Task.sleep(for: .seconds(1.6))
            let off = r.camera.filter { k, v in Setting(rawValue: k).map { cam.value($0) != v } ?? true }
            if let l = f.live { try? StudioJPEG.encode(l, width: 1280)?.write(to: dir.appendingPathComponent(r.name + ".raw.jpg")) }
            // A picture called "<name>.ref.jpg" in the folder is matched too.
            if let p = NSImage(contentsOf: dir.appendingPathComponent(r.name + ".ref.jpg"))?.cgImage(forProposedRect: nil, context: nil, hints: nil), let l = f.live {
                let t = Date(), a = Adjust.match(l, to: p, look: r.grade), goal = Adjust.feel(Adjust.pixels(p))
                func gap(_ i: CGImage?) -> Double { i.map { Adjust.distance(Adjust.feel(Adjust.pixels($0)), goal) } ?? 9 }
                let before = gap(f.graded); f.adjust = a
                print(String(format: "   match: gap %.3f -> %.3f in %.1fs, face found: %@", before, gap(f.graded), Date().timeIntervalSince(t), Adjust.face(l) == nil ? "no" : "yes"), a)
            }
            guard let i = f.graded else { print("\(r.name): no picture"); ok = false; continue }
            try? StudioJPEG.encode(i, width: 1280)?.write(to: dir.appendingPathComponent(r.name + ".jpg"))
            print("\(r.name): \(off.isEmpty ? "ok" : "MISSED \(off)") \(FrameStats(i).map { "\($0)" } ?? "")"); ok = ok && off.isEmpty
        }
        try? await d.apply(before)
        d.notes.filter { $0.kind == .problem }.forEach { print("problem: \($0.text)") }
        print("put back: light \(before.brightness ?? 0)% \(before.kelvin ?? 0)K, \(before.camera)")
        cam.shutdown(); try? await Task.sleep(for: .seconds(1)); return ok
    }

    /// `--fit raw.jpg out.jpg look spots.json`: finds the correction that gives each spot of a plain camera picture the colour asked for.
    /// A spot is {"n": name, "at": [x, y, w, h] in fractions, "to": [r, g, b], "w": weight}.
    @MainActor static func fit() -> Bool {
        struct Spot: Decodable { var n: String, at: [Double], to: [Double], w: Double }
        let a = CommandLine.arguments, k = a.firstIndex(of: "--fit")!
        guard let raw = NSImage(contentsOfFile: a[k + 1])?.cgImage(forProposedRect: nil, context: nil, hints: nil), let look = Grade(rawValue: a[k + 3]),
              let d = try? Data(contentsOf: URL(fileURLWithPath: a[k + 4])), let spots = try? JSONDecoder().decode([Spot].self, from: d) else { print("can't read the input"); return false }
        let W = Double(raw.width), H = Double(raw.height)
        let px = spots.map { s in Adjust.pixels(raw, crop: CGRect(x: s.at[0] * W, y: s.at[1] * H, width: s.at[2] * W, height: s.at[3] * H)).enumerated().filter { $0.offset % 7 == 0 }.map { look.map($0.element.0, $0.element.1, $0.element.2) } }
        func got(_ x: Adjust, _ i: Int) -> Adjust.Pixel { Adjust.mean(px[i].map(x.map)) }
        func cost(_ x: Adjust) -> Double {
            var c = 0.0
            for (i, s) in spots.enumerated() { let o = got(x, i); let e = [o.0 - s.to[0] / 255, o.1 - s.to[1] / 255, o.2 - s.to[2] / 255]; c += s.w * e.reduce(0) { $0 + $1 * $1 } }
            for s in Adjust.sliders { let v = x[keyPath: s.path] / 100; c += v * v * 0.0006 }
            return c
        }
        var x = Adjust(), best = cost(x), step = 32.0
        while step >= 1 {
            var better = false
            for s in Adjust.sliders { for d in [step, -step] {
                var n = x; n[keyPath: s.path] = min(s.path == \.tint || s.path == \.highlights ? 25 : s.path == \.shadows ? 40 : 80, max(s.path == \.fade ? 0 : s.path == \.contrast || s.path == \.highlights ? -25 : s.path == \.tint ? -25 : s.path == \.blues ? -60 : -80, x[keyPath: s.path] + d))
                let c = cost(n); if c < best - 1e-7 { x = n; best = c; better = true; break }
            } }
            if !better { step /= 2 }
        }
        func t(_ p: Adjust.Pixel) -> String { String(format: "%3.0f/%3.0f/%3.0f", p.0 * 255, p.1 * 255, p.2 * 255) }
        for (i, s) in spots.enumerated() { print(s.n.padding(toLength: 10, withPad: " ", startingAt: 0), "before", t(got(.none, i)), " after", t(got(x, i)), " wanted", t((s.to[0] / 255, s.to[1] / 255, s.to[2] / 255))) }
        print(x)
        try? StudioJPEG.encode(look.apply(raw, x), width: 1280)?.write(to: URL(fileURLWithPath: a[k + 2])); return true
    }

    /// `--shootrefs`: puts each night recipe on the real camera and light, and keeps the picture as its reference. Ends on the first.
    static func shootReferences() async -> Bool {
        let f = FrameStore(), cam = Camera(frames: f), d = Director(camera: cam, frames: f)
        d.persists = false; d.speak = false
        cam.start(); await d.amaran.connect()
        for _ in 0..<75 where !cam.isReady { try? await Task.sleep(for: .milliseconds(200)) }
        guard cam.isReady, !d.amaran.lights.isEmpty else { print("camera \(cam.link), lights \(d.amaran.state)"); return false }
        var ok = true
        // "--only name" shoots a single look.
        let only = CommandLine.arguments.firstIndex(of: "--only").map { CommandLine.arguments[$0 + 1] }
        for r in Recipe.night where only == nil || r.name == only {
            do { try await d.apply(r) } catch { print(error.localizedDescription); ok = false }
            try? await Task.sleep(for: .seconds(1.8))
            let off = r.camera.filter { k, v in Setting(rawValue: k).map { cam.value($0) != v } ?? true }
            guard let i = f.graded, let raw = f.live else { print("\(r.name): no picture"); ok = false; continue }
            d.sets.savePicture(i, for: r)
            let l = d.amaran.lights[0]
            print("\(r.name): camera \(off.isEmpty ? "all confirmed" : "MISSED \(off)"), light \(Int(l.brightness ?? -1))% \(l.kelvin ?? 0)K, look \(f.grade.rawValue)\n   camera \(FrameStats(raw).map { "\($0)" } ?? "")\n   graded \(FrameStats(i).map { "\($0)" } ?? "")")
            ok = ok && off.isEmpty
        }
        d.notes.filter { $0.kind == .problem }.forEach { print("problem: \($0.text)") }
        cam.shutdown(); try? await Task.sleep(for: .seconds(1))
        return ok
    }

    /// `--directtest`: the talking director on the real camera, silently, for up to 45 seconds.
    static func realDirect() async -> Bool {
        let f = FrameStore(), cam = Camera(frames: f), d = Director(camera: cam, frames: f)
        d.persists = false; d.speak = false
        cam.start(); await d.amaran.connect()
        for _ in 0..<75 where !cam.isReady { try? await Task.sleep(for: .milliseconds(200)) }
        guard cam.isReady else { print("camera \(cam.link)"); return false }
        try? await d.obs.ensure(); try? await Task.sleep(for: .seconds(2))
        let t = Date(); var shown = 0
        // "--set" tests one click on Night set 1 instead.
        if CommandLine.arguments.contains("--set") { d.use(.night1) } else { d.directMe() }
        while d.busy != nil, Date().timeIntervalSince(t) < 45 {
            try? await Task.sleep(for: .milliseconds(200))
            while shown < d.notes.count { let n = d.notes[shown]; print(String(format: "%5.1fs [\(n.kind)] ", Date().timeIntervalSince(t)) + n.text); shown += 1 }
        }
        let asked = d.ask; d.stopEverything(); try? await Task.sleep(for: .seconds(1))
        print("waiting on: \(asked ?? "-"); stopped cleanly: \(d.busy == nil && d.ask == nil)")
        cam.shutdown(); try? await Task.sleep(for: .seconds(1))
        return d.busy == nil && d.notes.filter { $0.kind == .director }.count >= 2 && !d.notes.contains { $0.kind == .problem }
    }

    /// `--talktest photo.jpg out.txt [speech.aiff]`: holds a real conversation about a photo. With a sound file it is heard, not typed.
    static func talk() async -> Bool {
        let a = CommandLine.arguments, i = a.firstIndex(of: "--talktest")!
        guard a.count > i + 2, let p = NSImage(contentsOfFile: a[i + 1])?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { print("no photo"); return false }
        let f = FrameStore(), d = Director(camera: Camera(frames: f), frames: f); d.persists = false; d.speak = false
        f.push(p); let pump = Task { while !Task.isCancelled { f.push(p); try? await Task.sleep(for: .milliseconds(500)) } }
        defer { pump.cancel() }
        var out = "", shown = 0; let t = Date()
        func line(_ s: String) { let l = String(format: "%5.1fs ", Date().timeIntervalSince(t)) + s; print(l); out += l + "\n"; try? out.write(toFile: a[i + 2], atomically: true, encoding: .utf8) }
        func drain() { while shown < d.notes.count { line("[\(d.notes[shown].kind)] \(d.notes[shown].text)"); shown += 1 } }
        if a.count > i + 3 {
            let l = d.listener, hear = l.onHeard; var n = 0
            l.onHeard = { line("HEARD: \($0)"); n += 1; hear($0) }
            do { try await l.open(file: URL(fileURLWithPath: a[i + 3])) } catch { line("error \(error.localizedDescription)"); return false }
            while Date().timeIntervalSince(t) < 50 { drain(); try? await Task.sleep(for: .milliseconds(200)) }
            d.stopEverything(); l.close(); line("sentences \(n)"); return n > 0
        }
        d.directMe()
        var script = ["Why do you want that? I don't understand.", "I can't do that, sorry.", "Can you make it feel a bit warmer?"]
        while d.busy != nil, Date().timeIntervalSince(t) < 58 {
            drain()
            if d.busy == "Waiting for you" || (d.busy == "Looking" && script.count == 1 && d.notes.last?.kind == .you), !script.isEmpty { try? await Task.sleep(for: .seconds(1)); d.heard(script.removeFirst()) }
            try? await Task.sleep(for: .milliseconds(200))
        }
        drain(); d.heard("Stop"); try? await Task.sleep(for: .seconds(1)); drain()
        line("left unsaid \(script.count), stopped \(d.busy == nil)"); return script.isEmpty && d.busy == nil
    }

    /// `--gradetest folder`: takes one OBS picture per look, checks the preview matches, and that the voice makes sound.
    static func realGrade() async -> Bool {
        let o = OBS(), dir = URL(fileURLWithPath: CommandLine.arguments.last!)
        do {
            try await o.ensure()
            let was = Grade(rawValue: UserDefaults.standard.string(forKey: "grade") ?? "") ?? .off
            for g in Grade.allCases {
                try await o.use(g); try await Task.sleep(for: .seconds(1))
                guard let i = try await o.picture(of: OBS.camera, width: 1920), let j = StudioJPEG.encode(i, width: 1920) else { print("\(g.rawValue): no picture"); return false }
                try j.write(to: dir.appendingPathComponent("look-\(g.rawValue).jpg"))
                print("OBS     \(g.rawValue): \(FrameStats(i).map { "\($0)" } ?? "")")
                if g == .off { for h in Grade.allCases where h != .off { print("preview \(h.rawValue): \(FrameStats(h.apply(i)).map { "\($0)" } ?? "")") } }
            }
            try await o.use(was)
        } catch { print("FAILED: \(error.localizedDescription)"); return false }
        var frames = 0
        let s = AVSpeechSynthesizer(); s.write(Voice.utterance("Turn on the yellow lamp behind you.")) { b in frames += Int((b as? AVAudioPCMBuffer)?.frameLength ?? 0) }
        for _ in 0..<20 where frames < 20000 { try? await Task.sleep(for: .milliseconds(200)) }
        print("voice: \(Voice.best?.name ?? "none"), \(frames) samples, plays through \(Voice.output)")
        return frames > 20000
    }

    /// `--obstest folder`: sets OBS up, saves a picture of each format, and records about five seconds. Never streams.
    static func realOBS() async -> Bool {
        let o = OBS(), dir = URL(fileURLWithPath: CommandLine.arguments.last!), t = Date()
        func log(_ s: String) { print(String(format: "%5.1fs  ", Date().timeIntervalSince(t)) + s) }
        do {
            try await o.ensure(); log("OBS ready")
            if o.active { log("already recording or streaming, leaving it alone"); return false }
            try await Task.sleep(for: .seconds(2))
            for f in Format.allCases {
                try await o.use(f); try await Task.sleep(for: .seconds(1.5))
                if let i = try await o.picture(of: f.rawValue), let j = StudioJPEG.encode(i) { try j.write(to: dir.appendingPathComponent("obs-\(f.rawValue).jpg")); log("\(f.rawValue): \(i.width)x\(i.height) \(FrameStats(i).map { "\($0)" } ?? "")") } else { log("\(f.rawValue): no picture") }
            }
            for i in [OBS.camera, OBS.mic, OBS.callAudio] { let s = try await o.call("GetInputSettings", ["inputName": i]); log("\(i): \((s["inputSettings"] as? [String: Any] ?? [:]).filter { $0.key.contains("device") || $0.key == "type" })") }
            // "--call" records the call scene instead, to check the other person's sound.
            try await o.use(CommandLine.arguments.contains("--call") ? .call : .rant); try await o.startRecording(); log("recording \(o.format.rawValue)")
            try await Task.sleep(for: .seconds(5))
            guard let p = try await o.stopRecording() else { return false }
            try await Task.sleep(for: .seconds(1))
            let a = AVURLAsset(url: URL(fileURLWithPath: p))
            let v = try await a.loadTracks(withMediaType: .video), s = try await a.loadTracks(withMediaType: .audio), d = try await a.load(.duration).seconds
            log("saved \((p as NSString).lastPathComponent): \(String(format: "%.1f", d))s, \(try await v.first?.load(.naturalSize) ?? .zero), \(try await v.first?.load(.nominalFrameRate) ?? 0) fps, \(Int((try await v.first?.load(.estimatedDataRate) ?? 0) / 1000)) kbit/s, \(s.count) audio tracks")
            return d > 3 && v.count == 1 && s.count == 3
        } catch { log("FAILED: \(error.localizedDescription)"); return false }
    }

    /// `--looktest folder`: one director look on the real camera, with before and after pictures. Never records.
    static func realLook() async -> Bool {
        let f = FrameStore(), cam = Camera(frames: f), d = Director(camera: cam, frames: f)
        let dir = URL(fileURLWithPath: CommandLine.arguments.last!)
        d.persists = false
        d.speak = false; d.brief = "One person at this desk talking to camera, tonight, warm and cinematic, 24p or 25p"; d.script = nil
        cam.start()
        for _ in 0..<150 where !cam.isReady { try? await Task.sleep(for: .milliseconds(200)) }
        guard cam.isReady else { print("not connected: \(cam.link)"); return false }
        try? await Task.sleep(for: .seconds(2))
        func state(_ t: String) {
            print("\(t): " + Setting.allCases.map { "\($0.rawValue)=\(cam.value($0))" }.joined(separator: " ") + "\n   " + (f.live.flatMap(FrameStats.init).map { "\($0)" } ?? "no live frame"))
            if let i = f.live, let j = StudioJPEG.encode(i) { try? j.write(to: dir.appendingPathComponent("\(t).jpg")) }
        }
        state("before")
        let t = Date(); var ok = true
        do {
            await d.amaran.connect(); print("lights: \(d.amaran.state)")
            let l = try await d.lookOnce("Create the most cinematic mood you can right now, setting the light and the camera together.")
            if !l.changes.isEmpty { try? await Task.sleep(for: .seconds(1)); try await d.lookOnce("Check your last changes landed. Only change what is still wrong.") }
        } catch { print("error: \(error.localizedDescription)"); ok = false }
        print(String(format: "took %.1fs", Date().timeIntervalSince(t)))
        try? await Task.sleep(for: .seconds(2))
        state("after")
        d.notes.forEach { print(" - \($0.text)") }
        cam.shutdown(); try? await Task.sleep(for: .seconds(1))
        return ok
    }

    /// `--snapshot out.png` draws the app's own window to a file, then quits.
    static func snapshotIfAsked() {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--snapshot"), a.count > i + 1 else { return }
        // "--correct" draws the colour correction panel instead.
        if a.contains("--correct") {
            let f = FrameStore(), v = NSHostingView(rootView: CorrectView(d: Director(camera: Camera(frames: f), frames: f), frames: f).background(Color(nsColor: .windowBackgroundColor)))
            NSApp.appearance = NSAppearance(named: .darkAqua)
            v.frame = NSRect(origin: .zero, size: v.fittingSize)
            let w = NSWindow(contentRect: v.frame, styleMask: .titled, backing: .buffered, defer: false); w.isReleasedWhenClosed = false; w.contentView = v; v.layoutSubtreeIfNeeded()
            if let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) { v.cacheDisplay(in: v.bounds, to: r); try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: a[i + 1])) }
            print("panel \(v.frame.size)"); exit(0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard let v = NSApp.windows.first(where: { $0.isVisible })?.contentView, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(2) }
            v.cacheDisplay(in: v.bounds, to: r)
            try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: a[i + 1]))
            exit(0)
        }
    }
}
