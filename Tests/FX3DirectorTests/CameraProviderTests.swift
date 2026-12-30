import Foundation
import Testing
import StudioCore
@testable import FX3Director

private actor CameraPipeStub: GPhotoChannel {
    let read: String
    var requests: [String] = []
    private(set) var finished = false

    init(_ read: String) { self.read = read }
    func exchange(_ line: String) throws -> String {
        let request = line.components(separatedBy: "\t")
        guard request.count >= 4, request[0] == "1", UUID(uuidString: request[1]) != nil,
              request[2] == String(requests.count + 1) else { throw GPhotoFailure.invalid }
        let header = request.prefix(3).joined(separator: "\t")
        requests.append(request[3])
        switch request[3] {
        case "open": return header + "\tok\tExample\tusb:001,002"
        case "read": return read == "stale" ? "1\tother\t2\tok\tiso=200" : header + "\t" + read
        case "close": return header + "\tok"
        default: throw GPhotoFailure.invalid
        }
    }
    func finish() { finished = true }
}

@MainActor struct CameraProviderTests {
    @Test func syntheticHelperCanOnlyRead() async throws {
        let pipe = CameraPipeStub("ok\tiso=400\taperture=f/1.4")
        let camera = GPhotoCamera(model: "Example", port: "usb:001,002", client: pipe)
        try await camera.open()
        let rows = try await camera.readings()
        #expect(rows.map(\.id) == ["iso", "aperture"])
        #expect(rows.first?.descriptor.reading?.value == .iso(400))
        #expect(rows.allSatisfy { $0.choices.isEmpty })
        #expect(camera.observation == nil && camera.preview == nil && camera.movie == nil)
        let change = try? await camera.set(rows[0], to: "800")
        #expect(change == nil)
        try await camera.close()
        try await camera.close()
        let requests = await pipe.requests
        #expect(requests == ["open", "read", "close"])
        #expect(await pipe.finished)
    }

    @Test(arguments: ["stale", "ok\tiso=200\tiso=400", "ok\tunsafe=true", "ok", "busy", "missing"])
    func malformedOrMismatchedReply(_ reply: String) async throws {
        let pipe = CameraPipeStub(reply)
        let camera = GPhotoCamera(model: "Example", port: "usb:001,002", client: pipe)
        try await camera.open()
        let results = try? await camera.readings()
        #expect(results == nil)
        try await camera.close()
        #expect(await pipe.finished)
    }

    @Test func rejectsUnsafeSelection() {
        #expect(!GPhotoCamera.valid(model: "Canon\nEOS", port: "usb:001,002"))
        #expect(!GPhotoCamera.valid(model: "FUJIFILM X-S20", port: "usb:001,002"))
        #expect(!GPhotoCamera.valid(model: "ILME-FX3A", port: "usb:001,002"))
        #expect(!GPhotoCamera.valid(model: "Canon EOS", port: "usb:"))
        #expect(!GPhotoCamera.valid(model: "Canon EOS", port: "disk:/"))
        #expect(SonyCamera.supports(name: "Sony ILME-FX3A"))
        #expect(!SonyCamera.supports(name: "Other Sony model"))
        #expect(!SonyCamera.supports(name: "FX30"))
    }
}

/// Reuse the same synthetic wire, controller, routing, shutdown and calibration
/// checks as the packaged offline suite. This does not start camera discovery.
@Test @MainActor func cameraOfflineRegression() async {
    let passed = await Tests.tethered()
    #expect(passed)
}
