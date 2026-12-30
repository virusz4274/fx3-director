import Testing
import StudioCore

struct CameraContractsTests {
    private let auto = CameraOption(token: "Auto", value: .auto)
    private let iso = CameraOption(token: "400", value: .iso(400))

    @Test func testOneLeaseAcrossRoutesAndTwoIdenticalBodies() throws {
        var registry = CameraRegistry()
        let first = try registry.reserve(DeviceID("left"))
        #expect(throws: CameraCommandError.self) { try registry.reserve(DeviceID("right")) }
        registry.release(first)
        let next = try registry.reserve(first.device)
        #expect(next != first)
        registry.release(first)
        #expect(registry.active == next)
        registry.release(next)
        #expect(try registry.reserve(DeviceID("right")).device == DeviceID("right"))
    }

    @Test func testOnlyCurrentVerifiedChoicesAreWritable() throws {
        let id = DeviceID("main")
        let field = CameraField(key: "iso", reading: auto, choices: [auto, iso])
        func snapshot(_ fields: [CameraField], generation: UInt64 = 1, revision: UInt64 = 1, locked: Bool = false) -> CameraSnapshot {
            CameraSnapshot(session: SessionID(device: id, generation: generation), revision: revision,
                           fields: fields, locked: locked)
        }
        let edit = try snapshot([field]).request(key: "iso", value: .iso(400))
        #expect(edit.expected?.value == .auto)
        #expect(edit.target.token == "400")
        try snapshot([field]).validate(edit)
        #expect(throws: CameraCommandError.self) { try snapshot([field]).request(key: "iso", value: .iso(401)) }
        #expect(throws: CameraCommandError.self) { try snapshot([field], generation: 2).validate(edit) }
        #expect(throws: CameraCommandError.self) { try snapshot([field], revision: 2).validate(edit) }
        #expect(throws: CameraCommandError.self) { try snapshot([field], locked: true).validate(edit) }
        #expect(throws: CameraCommandError.self) { try snapshot([field, field]).validate(edit) }
        #expect(throws: CameraCommandError.self) { try snapshot([CameraField(key: "iso", reading: auto)]).validate(edit) }
        #expect(throws: CameraCommandError.self) { try snapshot([CameraField(key: "iso", reading: iso, choices: [iso])]).validate(edit) }
        #expect(throws: CameraCommandError.self) { try snapshot([CameraField(key: "iso", reading: auto, choices: [iso, iso])]).validate(edit) }
        #expect(throws: CameraCommandError.self) { try snapshot([CameraField(key: "iso", reading: auto, choices: [iso], lockReason: "manual")]).validate(edit) }
    }
}
