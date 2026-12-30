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
        await checkFujiISO(check)
        await checkFujiExposure(check)
        await checkFujiStatus(check)
        await checkFujiMovie(check)
        await checkFujiPreview(check)

        let demo = TetherController()
        var created = false
        let model = TetherModel(name: "Offline", setup: "", make: { created = true; return DemoTetherCamera() })
        demo.connect(model, demo: true)
        demo.connect(model, demo: false)
        for _ in 0..<100 where demo.phase == .connecting { try? await Task.sleep(for: .milliseconds(5)) }
        check("Demo never creates the hardware driver", demo.demo && !created && demo.values.count == 7)
        if let iso = demo.values.first(where: { $0.id == "iso" }) {
            demo.propose(iso, to: "401")
            check("Unlisted ISO cannot be queued", demo.proposal == nil)
            demo.propose(iso, to: "400")
            check("Selection waits for standby confirmation", demo.proposal != nil && !demo.applying)
            demo.cancelEdit()
            demo.confirmStandby()
            check("Cancelled edit stays cancelled", !demo.applying)
            demo.propose(iso, to: "400")
            demo.confirmStandby()
            for _ in 0..<100 where demo.applying { try? await Task.sleep(for: .milliseconds(5)) }
            demo.propose(iso, to: "200")
            check("Verified refresh invalidates stale menu", demo.values.first?.value == "400" && demo.proposal == nil)
        } else { check("Demo offers ISO", false) }
        for _ in 0..<100 where demo.frames.image == nil { try? await Task.sleep(for: .milliseconds(10)) }
        check("Preview resumes after a verified change", demo.wantsPreview && demo.frames.image != nil)
        demo.togglePreview()
        check("Stopping clears the displayed frame", !demo.wantsPreview && demo.frames.image == nil)
        await demo.shutdown()
        check("Late frames cannot outlive the session", demo.frames.image == nil && !demo.supportsPreview)
        check("Closing clears the panel", demo.phase == .idle && demo.values.isEmpty && !demo.demo)

        print("USB camera checks \(count - failures)/\(count) passed")
        return failures == 0
    }
}
