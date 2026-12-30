import Foundation

/// Exercise per-device settings without reading or modifying the user's preferences.
private final class LampTestDefaults: UserDefaults {
    private var limits: [String: Int] = [:]
    override func object(forKey key: String) -> Any? { limits[key] }
    override func integer(forKey key: String) -> Int { limits[key] ?? 0 }
    override func set(_ value: Int, forKey key: String) { limits[key] = value }
    override func removeObject(forKey key: String) { limits.removeValue(forKey: key) }
}

/// Script the lamp's replies independently of writes, including late or missing confirmation.
@MainActor private final class ScriptedLEDLYD: LEDLYDTransport {
    enum Failure: Error { case scan, read, write }
    let lamp = LEDLYDDevice(id: UUID(), name: "LTF_MWRGB")
    var onDisconnect: ((String) -> Void)?
    var duringRead: ((Int) -> Void)?
    var duringWrite: (() -> Void)?
    var reports: [[UInt8]]
    var failScan = false, failWrite = false
    var scans = 0, reads = 0, disconnects = 0
    var connections: [LEDLYDDevice] = [], writes: [[UInt8]] = []
    var readsAtWrite: [Int] = []
    var writeTimes: [ContinuousClock.Instant] = []

    init(_ reports: [[UInt8]]) { self.reports = reports }
    func controller() -> LEDLYDController {
        LEDLYDController(makeTransport: { self }, settleDelay: 0, retryDelays: [0, 0])
    }
    func scan() async throws -> [LEDLYDDevice] {
        scans += 1
        if failScan { throw Failure.scan }
        return [lamp]
    }
    func connect(_ device: LEDLYDDevice) async throws { connections.append(device) }
    func read() async throws -> [UInt8] {
        reads += 1
        duringRead?(reads)
        guard !reports.isEmpty else { throw Failure.read }
        return reports.removeFirst()
    }
    func write(_ bytes: [UInt8]) async throws {
        writeTimes.append(.now)
        readsAtWrite.append(reads)
        writes.append(bytes)
        duringWrite?()
        if failWrite { throw Failure.write }
    }
    func disconnect() { disconnects += 1 }
}

@MainActor extension Tests {
    static func ledlyd() async -> Bool {
        var ok = true
        func check(_ name: String, _ c: Bool) { print(c ? "ok    LEDLYD \(name)" : "FAIL  LEDLYD \(name)"); ok = ok && c }
        let initial: [UInt8] = [1, 7, 100, 65, 5, 6, 7, 8, 9, 255]
        let target: [UInt8] = [1, 7, 99, 64, 5, 6, 7, 8, 9, 255]
        let latest: [UInt8] = [1, 7, 42, 55, 5, 6, 7, 8, 9, 255]
        let baseline = LEDLYDSetting(brightness: 100, kelvin: 6500)
        let first = LEDLYDSetting(brightness: 99, kelvin: 6400)
        let last = LEDLYDSetting(brightness: 42, kelvin: 5500)
        @MainActor func connected(_ reports: [[UInt8]]) async -> (LEDLYDController, ScriptedLEDLYD) {
            let fake = ScriptedLEDLYD([initial] + reports), c = fake.controller()
            await c.scan()
            await c.connect(fake.lamp)
            return (c, fake)
        }

        var invalid: [[UInt8]] = [[], Array(initial.dropLast()), initial + [0]]
        for (index, byte) in [(0, 3), (2, 0), (2, 101), (3, 24), (3, 100)] {
            var bad = initial
            bad[index] = UInt8(byte)
            invalid.append(bad)
        }
        check("rejects invalid length, mode and ranges", invalid.allSatisfy { (try? LEDLYDReport($0)) == nil })
        let id = UUID()
        check("filters lamp and advertisement names",
              LEDLYDBluetooth.device(id: id, advertisedName: "ltf_mwrgb", name: nil)?.id == id &&
              LEDLYDBluetooth.device(id: id, advertisedName: "LYD_MWRGB", name: nil)?.id == id &&
              LEDLYDBluetooth.device(id: id, advertisedName: nil, name: "Bough_Systems")?.id == id &&
              LEDLYDBluetooth.device(id: id, advertisedName: "Keyboard", name: nil) == nil)

        let colour: [UInt8] = [2, 7, 42, 55, 44, 1, 75, 8, 9, 255]
        let violet = LEDLYDSetting(brightness: 42, hue: 300, saturation: 75)
        let red = LEDLYDSetting(brightness: 100, hue: 360, saturation: 100)
        do {
            let legacy = Data(#"{"Studio":{"brightness":99,"kelvin":6400}}"#.utf8)
            let saved = try? JSONDecoder().decode([String: LEDLYDSetting].self, from: legacy)
            check("existing white presets still decode", saved?["Studio"] == first)
            let inactive: [UInt8] = [2, 7, 1, 0, 0, 0, 0, 8, 9, 255]
            let low = try? LEDLYDReport(inactive)
            check("accepts minimum HSI values without a stored white temperature",
                  low?.setting == LEDLYDSetting(brightness: 1, hue: 0, saturation: 0))
            check("encodes 360 degrees little-endian and preserves inactive bytes",
                  (try? low?.command(for: red)) == [2, 7, 100, 0, 104, 1, 100, 8, 9, 255])
            let fake = ScriptedLEDLYD([inactive]), c = fake.controller()
            await c.scan()
            await c.connect(fake.lamp)
            check("no assumed white support without a valid Kelvin reading",
                  c.supportsColour && c.adjust(first) == nil && fake.writes.isEmpty)
            for (index, byte) in [(2, 0), (2, 101), (4, 105), (5, 2), (6, 101)] {
                var bad = colour
                bad[index] = UInt8(byte)
                check("rejects malformed HSI byte \(index) = \(byte)", (try? LEDLYDReport(bad)) == nil)
            }
            check("rejects out-of-range colour edits", [(-1, 50), (361, 50), (20, -1), (20, 101)].allSatisfy { h, s in
                !LEDLYDSetting(brightness: 42, hue: h, saturation: s).valid
            })
        }
        do {
            var white = colour
            white[0] = 1
            let fake = ScriptedLEDLYD([white, colour]), c = fake.controller()
            await c.scan()
            await c.connect(fake.lamp)
            check("an RGB name and inactive colour bytes never enable colour",
                  c.phase == .ready && !c.supportsColour && c.adjust(violet) == nil && fake.writes.isEmpty)
            await c.refresh()
            check("a colour reading enables HSI and decodes 300 degrees", c.supportsColour && c.target == violet && fake.writes.isEmpty)
            c.disconnect()
            check("disconnect forgets colour support", !c.supportsColour)
        }
        do {
            let white: [UInt8] = [1, 7, 99, 64, 44, 1, 75, 8, 9, 255]
            let back: [UInt8] = [2, 7, 100, 64, 104, 1, 100, 8, 9, 255]
            let fake = ScriptedLEDLYD([colour, colour, white, white, back]), c = fake.controller()
            await c.scan()
            await c.connect(fake.lamp)
            await c.adjust(first)?.value
            check("colour lamp can return to white and retain HSI support", c.reading?.setting == first && c.supportsColour)
            await c.adjust(red)?.value
            check("white to HSI preserves the last white temperature and verifies colour",
                  fake.writes == [white, back] && c.reading?.setting == red && c.error == nil)
        }
        do {
            var wrongHue = colour
            wrongHue[2] = 100
            wrongHue[6] = 100
            let fake = ScriptedLEDLYD([colour, colour, wrongHue, wrongHue, wrongHue]), c = fake.controller()
            await c.scan()
            await c.connect(fake.lamp)
            await c.adjust(red)?.value
            check("a mismatched hue adopts the lamp reading without losing colour controls",
                  fake.writes.count == 1 && fake.reads == 5 && c.error == nil && c.phase == .ready && c.usingLampReading &&
                  c.supportsColour && c.reading?.setting.hue == 300 && fake.disconnects == 0)
        }

        do {
            let fake = ScriptedLEDLYD([initial, initial, target]), c = fake.controller()
            check("idle on launch", c.phase == .idle && c.adjust(first) == nil && fake.scans == 0 && fake.connections.isEmpty)
            await c.scan()
            check("scan waits for selection", c.devices == [fake.lamp] && c.phase == .choosing && fake.connections.isEmpty && fake.reads == 0)
            await c.connect(LEDLYDDevice(id: UUID(), name: fake.lamp.name))
            check("rejects a selection from a different search", fake.connections.isEmpty && c.phase == .choosing)
            await c.connect(fake.lamp)
            check("reads before enabling edits", fake.connections == [fake.lamp] && c.phase == .ready && c.reading?.brightness == 100 && c.reading?.kelvin == 6500 && fake.writes.isEmpty)
            await c.adjust(first)?.value
            check("rechecks before one write, preserving all other bytes", fake.readsAtWrite == [2] && fake.writes == [target])
            check("verifies from a new report", fake.reads == 3 && c.reading?.brightness == 99 && c.reading?.kelvin == 6400 && c.error == nil)
            c.disconnect()
            check("disconnect clears the reading", fake.disconnects > 0 && c.phase == .idle && c.reading == nil)
        }
        // Feed multiple edits on the same actor turn, then inject more inside specific BLE reads.
        do {
            let (c, fake) = await connected([initial, latest])
            let worker = c.adjust(first)
            for level in 50...80 { c.adjust(.init(brightness: level, kelvin: 6400)) }
            let finalWorker = c.adjust(last)
            check("one worker holds the latest target and the last confirmed reading",
                  worker != nil && worker == finalWorker && c.phase == .updating && c.target == last && c.reading?.setting == baseline)
            await worker?.value
            check("rapid edits coalesce", fake.writes == [latest] && c.phase == .ready && c.reading?.setting == last)
        }
        do {
            let fake = ScriptedLEDLYD([initial, initial, target, target, latest])
            let c = LEDLYDController(makeTransport: { fake })
            await c.scan()
            await c.connect(fake.lamp)
            await c.adjust(first)?.value
            await c.adjust(last)?.value
            check("even separate gestures allow the light to settle",
                  fake.writes == [target, latest] && fake.writeTimes[0].duration(to: fake.writeTimes[1]) >= .milliseconds(250))
        }
        do {
            // The temperature slider moves while the previous brightness write is still settling.
            var dimmed = initial
            dimmed[2] = 99
            // Exercise the production timing. The first edit appears only on the final read.
            let fake = ScriptedLEDLYD(Array(repeating: initial, count: 7) + [dimmed, dimmed, dimmed, target])
            let c = LEDLYDController(makeTransport: { fake })
            await c.scan()
            await c.connect(fake.lamp)
            fake.duringRead = { [weak c] n in
                guard n == 3, let c else { return }
                var edit = c.target
                for kelvin in [6200, 6300, 6400] {
                    edit.kelvin = kelvin
                    c.adjust(edit)
                }
            }
            await c.adjust(.init(brightness: 99, kelvin: 6500))?.value
            check("late brightness confirmation holds the temperature change beyond the old timeout",
                  fake.readsAtWrite == [2, 9] && fake.writeTimes[0].duration(to: fake.writeTimes[1]) >= .milliseconds(6200))
            check("temperature during brightness verification keeps the new brightness and skips intermediate steps",
                  fake.writes == [dimmed, target] && fake.reads == 11 &&
                  c.phase == .ready && c.reading?.setting == first && c.target == first && c.error == nil && fake.disconnects == 0)
        }
        do {
            var dimmed = initial
            dimmed[2] = 99
            let requested = LEDLYDSetting(brightness: 99, kelvin: 6600)
            let actual = LEDLYDSetting(brightness: 99, kelvin: 6500)
            var tooCool = dimmed
            tooCool[3] = 66
            var refreshed = dimmed, next = target
            refreshed[9] = 42
            next[9] = 42
            let (c, fake) = await connected([initial, dimmed, dimmed, dimmed, dimmed, dimmed, refreshed, refreshed, next])
            await c.adjust(actual)?.value
            fake.duringRead = { [weak c] n in if n == 5 { c?.adjust(last) } }
            await c.adjust(requested)?.value
            check("a temperature mismatch keeps the light connected with its actual brightness",
                  c.phase == .ready && c.reading?.setting == actual && c.target == actual &&
                  fake.connections == [fake.lamp] && fake.disconnects == 0)
            check("a mismatch uses the reported values without a warning or stale write",
                  c.usingLampReading && c.error == nil && fake.writes == [dimmed, tooCool] && fake.reads == 7)
            await c.refresh()
            check("optional refresh reads the same connection without replaying a change",
                  c.phase == .ready && c.error == nil && c.target == actual && fake.reads == 8 &&
                  fake.connections.count == 1 && fake.writes == [dimmed, tooCool])
            await c.adjust(first)?.value
            check("a new temperature edit uses the refreshed lamp bytes",
                  fake.writes == [dimmed, tooCool, next] && c.phase == .ready && c.reading?.setting == first)
        }
        await ledlydTemperatureLimits(check)
        do {
            let (c, fake) = await connected([initial, latest])
            fake.duringRead = { [weak c] n in if n == 2 { c?.adjust(last) } }
            await c.adjust(first)?.value
            check("edit during preflight replaces the unsent request", fake.writes == [latest] && c.reading?.setting == last)
        }
        do {
            let (c, fake) = await connected([initial])
            fake.duringRead = { [weak c] n in if n == 2 { c?.adjust(baseline) } }
            await c.adjust(first)?.value
            check("returning to baseline before a write sends nothing",
                  fake.writes.isEmpty && c.target == baseline && c.phase == .ready && c.error == nil)
        }
        do {
            let (c, fake) = await connected([initial, target, target, latest])
            fake.duringRead = { [weak c] n in
                if n == 3 {
                    c?.adjust(.init(brightness: 42, kelvin: 6400))
                    c?.adjust(last)
                }
            }
            await c.adjust(first)?.value
            check("verification preserves the newest queued edit and rechecks the confirmed baseline",
                  fake.readsAtWrite == [2, 4] && fake.writes == [target, latest] && c.target == last && c.reading?.setting == last && c.error == nil)
        }
        do {
            let (c, fake) = await connected([initial, target, target, initial])
            fake.duringRead = { [weak c] n in if n == 3 { c?.adjust(baseline) } }
            await c.adjust(first)?.value
            check("returning to baseline after a write restores the original setting",
                  fake.writes == [target, initial] && c.reading?.setting == baseline && c.phase == .ready)
        }
        do {
            let (c, fake) = await connected([initial])
            fake.duringRead = { [weak c] _ in c?.disconnect() }
            await c.adjust(first)?.value
            check("disconnect during preflight prevents a write", c.phase == .idle && c.reading == nil && fake.writes.isEmpty)
        }
        do {
            let (c, fake) = await connected([initial, target, target, latest])
            fake.duringRead = { [weak c] n in
                if n == 3 { c?.adjust(last); c?.disconnect() }
            }
            await c.adjust(first)?.value
            check("disconnect cancels queued edits and ignores a late confirmation",
                  fake.writes == [target] && c.phase == .idle && c.reading == nil && c.error == nil)
        }
        do {
            let (c, fake) = await connected([initial])
            await c.adjust(first)?.value
            check("missing confirmation clears the reading", fake.writes == [target] && c.reading == nil && c.error != nil)
        }
        do {
            let (c, fake) = await connected([initial, target])
            let presets = LEDLYDPresets(defaults: nil)
            let worker = c.adjust(first)
            presets.name = "  Studio  "
            if let reading = c.reading { presets.save(reading) }
            check("presets store the last confirmed report during an edit", presets.values["Studio"] == baseline && fake.writes.isEmpty)
            await worker?.value
        }
        do {
            let (c, fake) = await connected([target])
            await c.refresh()
            check("refresh only reads", c.target == first && c.reading?.setting == first && fake.writes.isEmpty)
        }
        for (level, kelvin) in [(0, 6400), (101, 6400), (99, 2400), (99, 10000), (99, 6450), (100, 6500)] {
            let (c, fake) = await connected([initial])
            let worker = c.adjust(.init(brightness: level, kelvin: kelvin))
            await worker?.value
            check("refuses invalid or unchanged \(level)% at \(kelvin) K", worker == nil && c.target == baseline && fake.writes.isEmpty)
        }
        do {
            let (c, fake) = await connected([latest, initial, target])
            await c.adjust(first)?.value
            check("a delayed preflight report gets a second read before writing",
                  c.phase == .ready && c.reading?.setting == first && fake.readsAtWrite == [3] && fake.writes == [target])
        }
        for index in [2, 9] {
            var changed = initial
            changed[index] -= 1
            var expected = latest
            expected[9] = changed[9]
            let (c, fake) = await connected([changed, changed, changed, expected])
            fake.duringRead = { [weak c] n in if n == 2 { c?.adjust(last) } }
            await c.adjust(first)?.value
            check("stale byte \(index) cancels queued edits and automatically refreshes",
                  fake.writes.isEmpty && fake.reads == 3 && c.error == nil && c.phase == .ready && c.usingLampReading &&
                  c.reading == (try? LEDLYDReport(changed)) && c.target == c.reading?.setting)
            await c.adjust(last)?.value
            check("next edit preserves the refreshed report", fake.writes == [expected] && c.reading?.setting == last && !c.usingLampReading)
        }
        do {
            let (c, fake) = await connected([initial, initial, initial, target])
            await c.adjust(first)?.value
            check("late confirmation retries only reads", fake.reads == 5 && fake.writes == [target] && c.error == nil && c.reading?.kelvin == 6400)
        }
        do {
            let (c, fake) = await connected([initial, initial, initial, initial, initial, latest])
            fake.duringRead = { [weak c] n in if n == 3 { c?.adjust(last) } }
            await c.adjust(first)?.value
            check("unchanged lamp stays live and drops pending edits", fake.reads == 5 && fake.writes == [target] &&
                  c.error == nil && c.usingLampReading && c.reading?.setting == baseline && c.phase == .ready && fake.disconnects == 0)
            await c.adjust(last)?.value
            check("next live gesture works without a manual refresh", fake.writes == [target, latest] &&
                  c.phase == .ready && !c.usingLampReading && c.reading?.setting == last)
        }
        do {
            var partial = initial
            partial[2] = 99
            let (c, fake) = await connected([initial, initial, initial, partial])
            await c.adjust(first)?.value
            check("partial confirmation uses the most recent valid reply",
                  c.phase == .ready && c.usingLampReading && c.reading?.setting == LEDLYDSetting(brightness: 99, kelvin: 6500) &&
                  c.target == c.reading?.setting && fake.writes == [target] && fake.disconnects == 0)
            fake.onDisconnect?("Lost lamp")
            check("a terminal disconnect clears the reading", c.phase == .idle && c.reading == nil && c.error == "Lost lamp")
        }
        do {
            let (c, fake) = await connected([initial, initial, [1, 2]])
            await c.adjust(first)?.value
            check("a malformed confirmation still closes the link",
                  c.phase == .idle && c.reading == nil && fake.writes == [target] && fake.disconnects == 1)
        }
        do {
            let (c, fake) = await connected([])
            await c.adjust(first)?.value
            check("failed preflight read prevents a write", fake.writes.isEmpty && c.error != nil)
        }
        do {
            let (c, fake) = await connected([initial])
            fake.failWrite = true
            fake.duringWrite = { [weak c] in c?.adjust(last) }
            await c.adjust(first)?.value
            check("failed write discards queued edits without retry", fake.writes == [target] && fake.reads == 2 && c.error != nil && c.reading == nil)
        }
        do {
            let (c, fake) = await connected([initial])
            fake.onDisconnect?("Lost lamp")
            await c.adjust(first)?.value
            check("lost connection blocks edits", c.reading == nil && c.error != nil && fake.writes.isEmpty)
        }
        do {
            let fake = ScriptedLEDLYD([]), c = fake.controller()
            fake.failScan = true
            await c.scan()
            check("failed scan has no selection", c.error != nil && c.devices.isEmpty && fake.connections.isEmpty && fake.writes.isEmpty)
        }
        do {
            let fake = ScriptedLEDLYD([[1, 2]]), c = fake.controller()
            await c.scan()
            await c.connect(fake.lamp)
            check("bad initial report blocks edits", c.phase != .ready && c.reading == nil && c.error != nil && fake.writes.isEmpty)
        }
        return ok
    }

    private static func ledlydTemperatureLimits(_ check: (String, Bool) -> Void) async {
        func white(_ kelvin: Int, brightness: UInt8 = 28) -> [UInt8] {
            [1, 7, brightness, UInt8(kelvin / 100), 5, 6, 7, 8, 9, 255]
        }
        let start = white(5500), floor = white(2700), low = white(2500)
        let minimum = LEDLYDSetting(brightness: 28, kelvin: 2500)
        let actual = LEDLYDSetting(brightness: 28, kelvin: 2700)
        @MainActor func lamp(_ replies: [[UInt8]]) async -> (LEDLYDController, ScriptedLEDLYD) {
            let fake = ScriptedLEDLYD([start, start] + replies), c = fake.controller()
            await c.scan()
            await c.connect(fake.lamp)
            return (c, fake)
        }

        for kelvin in [2500, 2600] {
            let brighter = white(2700, brightness: 29)
            let (c, fake) = await lamp([start, floor, floor, floor, brighter])
            fake.duringRead = { [weak c] n in
                if n == 3 { c?.adjust(.init(brightness: 28, kelvin: 3200)) }
            }
            await c.adjust(.init(brightness: 28, kelvin: kelvin))?.value
            check("stable 2700 K after \(kelvin) K updates the controls and drops queued edits",
                  c.phase == .ready && c.error == nil && c.target == actual && c.reading?.setting == actual &&
                  fake.reads == 5 && fake.writes == [white(kelvin)] && fake.disconnects == 0)
            check("learned minimum blocks unsupported edits and presets",
                  c.kelvinRange == (2700...9900) && !c.supports(minimum) && c.adjust(minimum) == nil)
            await c.adjust(.init(brightness: 29, kelvin: 2700))?.value
            check("brightness remains editable at the learned minimum",
                  fake.writes == [white(kelvin), brighter] && c.phase == .ready && c.reading?.brightness == 29)
            if kelvin == 2500 {
                let (other, link) = await lamp([low])
                await other.adjust(minimum)?.value
                check("another lamp accepts 2500 K independently", other.kelvinRange == (2500...9900) &&
                      other.reading?.setting == minimum && link.writes == [low] && c.kelvinRange == (2700...9900))
            }
            c.resetTemperatureRange()
            check("reset restores the full range without a write",
                  c.kelvinRange == (2500...9900) && c.supports(minimum) && fake.writes.count == 2)
        }
        do {
            let (c, fake) = await lamp([floor, floor, low])
            await c.adjust(minimum)?.value
            check("a late 2500 K confirmation supersedes transient 2700 K readings",
                  c.phase == .ready && c.error == nil && c.reading?.setting == minimum && c.target == minimum &&
                  c.kelvinRange == (2500...9900) && fake.reads == 5 && fake.writes == [low])
        }
        do {
            let defaults = LampTestDefaults()
            @MainActor func connect(_ link: ScriptedLEDLYD) async -> LEDLYDController {
                let c = LEDLYDController(makeTransport: { link }, settleDelay: 0, retryDelays: [0, 0], defaults: defaults)
                await c.scan()
                await c.connect(link.lamp)
                return c
            }
            let link = ScriptedLEDLYD([floor, floor, floor, floor, floor, start, low, floor, start, start])
            let c = await connect(link)
            check("a 2700 K reading alone leaves the full range available",
                  c.suggestedMinimum == 2700 && c.supports(minimum) && link.writes.isEmpty)
            await c.adjust(minimum)?.value
            check("an unchanged 2700 K reply leaves the full slider available",
                  c.phase == .ready && c.usingLampReading && c.error == nil && c.target == actual &&
                  c.kelvinRange.lowerBound == 2500 && link.writes == [low])
            c.useReportedMinimum()
            c.disconnect()
            let other = await connect(ScriptedLEDLYD([start]))
            let restored = await connect(link)
            check("only the same lamp recalls the minimum after reconnecting",
                  restored.kelvinRange.lowerBound == 2700 && other.supports(minimum) && link.writes == [low])
            await restored.refresh()
            check("a lower live reading clears a remembered minimum",
                  restored.kelvinRange.lowerBound == 2500 && restored.target == minimum && link.writes == [low])
            restored.disconnect()
            let manual = await connect(link)
            check("the corrected range persists", manual.supports(minimum))
            manual.useReportedMinimum()
            manual.disconnect()
            let limited = await connect(link)
            check("choosing the current 2700 K minimum persists without changing the lamp",
                  !limited.supports(minimum) && link.writes == [low])
            limited.resetTemperatureRange()
            limited.disconnect()
            let reset = await connect(link)
            check("reset clears the stored limit across connections", reset.supports(minimum) && link.writes == [low])
        }
        do {
            let fake = ScriptedLEDLYD([low, start, start, floor, floor, floor]), c = fake.controller()
            await c.scan()
            await c.connect(fake.lamp)
            await c.refresh()
            await c.adjust(minimum)?.value
            check("a prior lower reading prevents learning a contradictory minimum",
                  c.phase == .ready && c.usingLampReading && c.supports(minimum) && c.suggestedMinimum == nil && fake.writes == [low])
        }
        var changed = floor
        changed[9] = 42
        let wrongLevel = white(2700, brightness: 29)
        for (reason, prior, final) in [
            ("unexpected brightness", wrongLevel, wrongLevel),
            ("unsettled temperature", white(2800), floor),
            ("changed inactive field", changed, changed),
            ("unsettled inactive field", changed, floor)
        ] {
            let (c, fake) = await lamp([start, prior, final])
            await c.adjust(minimum)?.value
            check("\(reason) stays live without learning a limit",
                  c.phase == .ready && c.usingLampReading && c.error == nil && c.reading == (try? LEDLYDReport(final)) &&
                  c.kelvinRange == (2500...9900) && fake.writes == [low] && fake.disconnects == 0)
        }
    }
}
