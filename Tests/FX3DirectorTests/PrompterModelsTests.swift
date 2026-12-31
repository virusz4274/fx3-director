import Foundation
import Testing
@testable import FX3Director

/// Exercise URLSession's real download and cancellation paths without a network connection.
private final class ModelFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let partial = url.path == "/partial"
        let response = HTTPURLResponse(url: url, statusCode: url.path == "/error" ? 503 : 200,
                                       httpVersion: nil, headerFields: ["Content-Length": partial ? "3000000" : "3"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if partial {
            // Send enough data to flush URLSession's progress updates and
            // leave the transfer pending until the test explicitly cancels.
            let chunk = Data(repeating: 74, count: 128 << 10)
            for _ in 0..<20 { client?.urlProtocol(self, didLoad: chunk) }
            return
        }
        let body = url.path == "/bad" ? "xyz" : "abc"
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor struct PrompterModelsTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var folder: URL { directory.appendingPathComponent("Models") }
    private var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModelFixture.self]
        return URLSession(configuration: configuration)
    }

    private func store(_ first: String = "small", shared: [URL] = []) -> PrompterModels {
        PrompterModels(directory: directory, session: session, sharedFolders: shared) { model in
            PrompterModelFile(source: URL(string: "https://model.invalid/" + (model == .e2b ? first : "large"))!,
                              bytes: model == .e2b && first == "partial" ? 3_000_000 : 3,
                              sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    @Test func catalogOnlyOffersTheTwoPinnedTextModels() {
        #expect(PrompterIntelligence.e2b.downloadSize == "3.35 GB")
        #expect(PrompterIntelligence.e4b.downloadSize == "5.15 GB")
        #expect(PrompterIntelligence.e4b.file?.source.lastPathComponent == "gemma-4-E4B_q4_0-it.gguf")
        #expect(PrompterIntelligence.regular.file == nil)
        #expect(PrompterIntelligence.apple.file == nil)
        let demo = PrompterModels(directory: nil, session: session)
        demo.download(.e4b)
        #expect(demo.downloading == nil)
        let models = store()
        models.download(.apple)
        models.download(.regular)
        #expect(models.downloading == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func discoversSharedFilesWithoutCopyingOrDeletingThem() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = directory.appendingPathComponent("Other")
        let cache = directory.appendingPathComponent("Cache")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("xyz".utf8).write(to: other.appendingPathComponent("small"))
        let external = cache.appendingPathComponent("small")
        try Data("abc".utf8).write(to: external)
        let models = store(shared: [other, cache])
        let found = try await models.verifiedURL(for: .e2b)
        #expect(found == external && models.sharedURL(for: .e2b) == external)
        #expect(models.problem == nil)
        models.download(.e2b)
        #expect(models.downloading == nil)
        models.delete(.e2b)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try Data(contentsOf: external) == Data("abc".utf8))

        try FileManager.default.removeItem(at: external)
        #expect(models.installedURL(for: .e2b) == nil)
        models.download(.e2b)
        try await waitFor { models.downloading == nil }
        let managed = try await models.verifiedURL(for: .e2b)
        #expect(managed == folder.appendingPathComponent("small") && models.sharedURL(for: .e2b) == nil)
    }

    @Test func downloadReportsProgressThenCancelsAndIgnoresLateCompletion() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let models = store("partial")
        models.download(.e2b)
        try await waitFor { models.progress > 0 }
        #expect(models.progress < 1 && !models.hasFile(for: .e2b))
        models.download(.e4b)
        #expect(models.downloading == .e2b)
        models.cancel()
        #expect(models.downloading == nil && models.progress == 0 && models.problem == nil)
        models.download(.e4b)
        try await waitFor { models.downloading == nil }
        #expect(models.problem == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["large"])
        let url = try await models.verifiedURL(for: .e4b)
        #expect(try Data(contentsOf: url) == Data("abc".utf8))
    }

    @Test func rejectsHTTPFailureEvenIfBodyIsCorrect() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let models = store("error")
        models.download(.e2b)
        try await waitFor { models.downloading == nil }
        #expect(models.problem != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func downloadChecksDigestAndRechecksAfterReplacement() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let invalid = store("bad")
        invalid.download(.e2b)
        try await waitFor { invalid.downloading == nil }
        #expect(invalid.problem != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

        let models = store()
        models.download(.e2b)
        try await waitFor { models.downloading == nil }
        #expect(models.problem == nil)
        let next = store()
        let installed = try await next.verifiedURL(for: .e2b)
        try Data("xyz".utf8).write(to: installed, options: .atomic)
        await #expect(throws: (any Error).self) { try await next.verifiedURL(for: .e2b) }
        #expect(next.installedURL(for: .e2b) == nil && next.hasFile(for: .e2b))
        next.download(.e2b)
        #expect(next.downloading == nil && next.problem != nil)
        next.delete(.e2b)
        #expect(!next.hasFile(for: .e2b))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}
