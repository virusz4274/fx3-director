import Foundation
import ImageIO
import Darwin

/// One helper per user-initiated connection. Passwords cross the process boundary
/// only in the initial request over the private pipe.
struct BlackmagicRuntime {
    let python: URL
    let script: URL

    static func locate(in bundle: Bundle = .main) -> Self? {
        guard let path = bundle.object(forInfoDictionaryKey: "StudioBlackmagicPython") as? String,
              path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path),
              let url = bundle.url(forResource: "bridge", withExtension: "py", subdirectory: "Blackmagic") else {
            return nil
        }
        return .init(python: URL(fileURLWithPath: path), script: url)
    }
}

extension CameraSource {
    static let blackmagic = Self(id: "blackmagic.remote", name: "Blackmagic Camera",
        model: .phone(), advice: """
        This is a phone running Blackmagic Camera. The preview can have a different orientation and resolution
        from the original. Only adjust ISO when offered. Other readings are for reference.
        """)
}

extension TetherModel {
    static func phone(_ camera: BlackmagicCamera? = nil) -> Self {
        Self(name: "Blackmagic Camera", setup: """
            On the same Wi-Fi, open Blackmagic Camera on your phone. In Remote Camera Control, choose Remote Camera.
            Keep the app open and disconnect other controllers.
            """, make: { camera ?? BlackmagicCamera() }, pausesPreviewForTake: false,
             pausesPreviewForEdits: false, refreshInterval: .milliseconds(400))
    }
}

@MainActor final class BlackmagicCamera: TetherCamera, CameraStream {
    private struct Request: Encodable {
        let id: Int
        let action: String
        var host: String?
        var password: String?
        var value: String?
    }

    private struct Reply: Decodable {
        struct Row: Decodable {
            let id: String
            let title: String
            let value: String
            let choices: [String]
        }
        let id: Int
        let ok: Bool
        var error: String?
        var rows: [Row]?
        var recording: Bool?
        var canRecord: Bool?
        var jpeg: Data?
        var deferred: Bool?
        var phoneID: UUID?
    }

    private let client: (any BlackmagicChannel)?
    private var expectedID: UUID?
    var onIdentityMismatch: (() -> Void)?
    private var verified: ((UUID?, String) -> Void)?
    private(set) var localIdentity: String?
    private var pairing: (host: String, password: String)?
    private var sequence = 0
    private var connected = false
    private var finished = false
    private var controls = false
    private var recording = false
    private var fields = [CameraReadout]()
    private var sampleTime: ContinuousClock.Instant?
    private var deferred = false
    private(set) var active = false
    var preview: (any CameraStream)? { self }
    var movie: (any CameraMovie)? { PhoneMovie(camera: self) }
    var liveMoviePermission: Bool? { controls }

    fileprivate init() { client = nil }

    init(host: String, password: String, client: any BlackmagicChannel, expectedID: UUID? = nil,
         verified: ((UUID?, String) -> Void)? = nil) {
        self.client = client
        pairing = (host, password)
        self.expectedID = expectedID
        self.verified = verified
    }

    nonisolated static func localHost(_ host: String) -> Bool {
        var address = in_addr()
        guard !host.utf8.contains(0), inet_pton(AF_INET, host, &address) == 1 else { return false }
        let n = UInt32(bigEndian: address.s_addr)
        return n >> 24 == 10 || n >> 20 == 0xac1 || n >> 16 == 0xc0a8 || n >> 16 == 0xa9fe
    }

    nonisolated static func validPassword(_ password: String) -> Bool {
        (1...256).contains(password.utf8.count) && password.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private func request(_ action: String, value: String? = nil, timeout: Duration = .seconds(10)) async throws -> Reply {
        guard let client, !finished, connected || action == "open" else {
            throw TetherError("Connect to Blackmagic Camera again.")
        }
        sequence += 1
        var message = Request(id: sequence, action: action, value: value)
        if action == "open" {
            message.host = pairing?.host
            message.password = pairing?.password
            pairing = nil
        }
        let data = try await client.exchange(JSONEncoder().encode(message), timeout: timeout)
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data), reply.id == message.id else {
            throw TetherError("Unexpected response from Blackmagic Camera. Reconnect to the phone.")
        }
        guard reply.ok else {
            // The bundled helper emits fixed, user-facing failures only.
            throw TetherError(reply.error.map { String($0.prefix(220)) } ?? "Check Blackmagic Camera on the phone.")
        }
        return reply
    }

    private func accept(_ response: Reply) throws {
        guard let rows = response.rows, !rows.isEmpty, rows.count <= 40,
              let enabled = response.canRecord, let rec = response.recording else {
            throw TetherError("Missing camera readings or recording status. Check the phone.")
        }
        var keys = Set<String>()
        let checked: [CameraReadout] = try rows.map { row in
            guard keys.insert(row.id).inserted, !row.id.isEmpty, row.choices.count <= 128,
                  ([row.id, row.value, row.title] + row.choices).allSatisfy({
                      $0.utf8.count <= 128 && $0.rangeOfCharacter(from: .controlCharacters) == nil
                  }) else { throw TetherError("Invalid camera readings. Reconnect to the phone.") }
            let editable = row.id == "iso" && enabled && !rec
            let allowed = editable ? row.choices.filter { label in
                if label == "Auto" { return true }
                guard let n = Int(label) else { return false }
                return n > 0 && String(n) == label
            } : []
            guard Set(allowed).count == allowed.count else { throw TetherError("Duplicate ISO choices.") }
            return CameraReadout(id: row.id, title: row.title, value: row.value, choices: allowed)
        }
        fields = checked
        controls = enabled
        recording = rec
        sampleTime = .now
    }

    func open() async throws {
        defer { pairing = nil; verified = nil; onIdentityMismatch = nil }
        guard let pair = pairing, !connected, !finished, Self.localHost(pair.host),
              Self.validPassword(pair.password) else {
            throw TetherError("Select a local phone and enter its remote password.")
        }
        let reply = try await request("open", timeout: .seconds(45))
        connected = true
        try Task.checkCancellation()
        if let expectedID, reply.phoneID != expectedID {
            guard let actual = reply.phoneID, actual != .zeroPhoneID else {
                throw TetherError("Couldn’t verify the phone’s identity. Check Blackmagic Camera and reconnect.")
            }
            onIdentityMismatch?()
            throw TetherError("A different phone answered. Check the original phone’s Wi-Fi address before trying again.")
        }
        try accept(reply)
        localIdentity = reply.phoneID.map { "blackmagic.\($0.uuidString)" }
        verified?(reply.phoneID, pair.password)
    }

    private func refresh(force: Bool = false) async throws {
        if !force, let sampleTime, sampleTime.duration(to: .now) < .milliseconds(250) { return }
        try accept(await request("status", timeout: .seconds(5)))
    }

    func readings() async throws -> [CameraReadout] {
        try await refresh()
        return fields
    }

    func set(_ field: CameraReadout, to requested: String) async throws -> String {
        guard connected, !recording, controls, field.id == "iso", fields.contains(field),
              field.choices.contains(requested) else { throw TetherError("This phone setting is read-only or has changed.") }
        try Task.checkCancellation()
        sampleTime = nil
        try accept(await request("setISO", value: requested))
        guard fields.first(where: { $0.id == "iso" })?.value == requested else {
            throw TetherError("The phone did not confirm ISO. Check the setting in Blackmagic Camera.")
        }
        return requested
    }

    func start() async throws {
        let reply = try await request("preview", timeout: .seconds(16))
        deferred = reply.deferred == true
        active = true
    }

    func next() async throws -> CGImage? {
        guard active else { return nil }
        if deferred {
            if recording { try await Task.sleep(for: .milliseconds(50)); return nil }
            try await start()
            if deferred { try await Task.sleep(for: .milliseconds(50)); return nil }
        }
        let response = try await request("frame", timeout: .seconds(4))
        guard let jpeg = response.jpeg else { return nil }
        return try await Self.decode(jpeg)
    }

    nonisolated private static func decode(_ jpeg: Data) async throws -> CGImage {
        guard jpeg.starts(with: [0xff, 0xd8]), jpeg.count <= 3 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1920
              ] as CFDictionary) else { throw TetherError("Invalid phone preview. Check the Wi-Fi connection.") }
        return image
    }

    func stop() async throws {
        guard active else { return }
        active = false
        _ = try await request("pause", timeout: .seconds(5))
    }

    func close() async throws {
        guard !finished else { return }
        pairing = nil
        verified = nil
        localIdentity = nil
        if connected { _ = try? await request("close", timeout: .seconds(10)) }
        connected = false
        finished = true
        active = false
        fields = []
        sampleTime = nil
        try await client?.finish()
    }

    private struct PhoneMovie: CameraMovie {
        let camera: BlackmagicCamera
        func elapsed() async throws -> Int {
            try await camera.refresh()
            // The remote protocol reports a tally. The studio times the observed interval locally.
            return camera.recording ? 1 : 0
        }
        func reconcile() async throws -> Int {
            try await camera.refresh(force: true)
            return camera.recording ? 1 : 0
        }
        func available() async throws -> Bool { camera.controls }
        func start() async throws -> Int {
            guard camera.controls, !camera.recording else { throw TetherError("Check the phone before recording.") }
            try Task.checkCancellation()
            camera.sampleTime = nil
            try camera.accept(await camera.request("start"))
            guard camera.recording else { throw TetherError("Recording start was not confirmed. Check the phone.") }
            return 0
        }
        func stop() async throws {
            guard camera.controls, camera.recording else { throw TetherError("Check recording on the phone.") }
            camera.sampleTime = nil
            try camera.accept(await camera.request("stop"))
            guard !camera.recording else { throw TetherError("Stop not confirmed. Check the phone now.") }
        }
    }
}
