import Foundation

extension Tests {
    @MainActor static func tethered() async -> Bool {
        var count = 0, failures = 0
        func check(_ label: String, _ passed: Bool) {
            count += 1
            if !passed { failures += 1; print("FAIL \(label)") }
        }
        checkTetherUSB(check)
        await checkFujiCamera(check)

        let demo = TetherController()
        var created = false
        let model = TetherModel(name: "Offline", setup: "", make: { created = true; return DemoTetherCamera() })
        demo.connect(model, demo: true)
        demo.connect(model, demo: false)
        for _ in 0..<100 where demo.phase == .connecting { try? await Task.sleep(for: .milliseconds(5)) }
        check("Demo never creates the hardware driver", demo.demo && !created && demo.values.count == 7)
        await demo.shutdown()
        check("Closing clears the panel", demo.phase == .idle && demo.values.isEmpty && !demo.demo)

        print("USB camera checks \(count - failures)/\(count) passed")
        return failures == 0
    }
}
