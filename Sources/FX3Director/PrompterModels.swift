import Combine
import CryptoKit
import Foundation

enum PrompterIntelligence: String, CaseIterable, Sendable {
    case regular, apple, e2b, e4b

    var title: String {
        switch self {
        case .regular: "Regular voice tracking"
        case .apple: "Apple Intelligence"
        case .e2b: "Gemma 4 E2B"
        case .e4b: "Gemma 4 E4B"
        }
    }

    var isGemma: Bool { self == .e2b || self == .e4b }
    var downloadSize: String? {
        file.map { String(format: "%.2f GB", Double($0.bytes) / 1e9) }
    }

    // Pin the specific text-only GGUF used in the rehearsal tests. No companion
    // audio or vision models are needed for matching English transcripts.
    var file: PrompterModelFile? {
        switch self {
        case .regular, .apple: nil
        case .e2b:
            PrompterModelFile(
                source: URL(string: "https://huggingface.co/google/gemma-4-E2B-it-qat-q4_0-gguf/resolve/675cff42a74c774d6cb76f76d8eacb49b48c9b93/gemma-4-E2B_q4_0-it.gguf")!,
                bytes: 3_349_516_256,
                sha256: "fa401b55b07ee70a54c6dae3903c783a6e65064312529ea57175cb5f8dec6634")
        case .e4b:
            PrompterModelFile(
                source: URL(string: "https://huggingface.co/google/gemma-4-E4B-it-qat-q4_0-gguf/resolve/4b4a2c1d584be7264f87aac328a1bc739ce81b6c/gemma-4-E4B_q4_0-it.gguf")!,
                bytes: 5_154_941_280,
                sha256: "676c35070db6dbe52f93e9c864ee0fba4eddea94b9c875d9cb10daff453fbaee")
        }
    }
}

private struct ModelError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct ModelStamp: Equatable, Sendable {
    let inode: UInt64
    let modified: Date
    let bytes: Int64

    init?(_ url: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let number = attrs[.systemFileNumber] as? NSNumber, let date = attrs[.modificationDate] as? Date,
              let length = attrs[.size] as? NSNumber else { return nil }
        inode = number.uint64Value
        modified = date
        bytes = length.int64Value
    }
}

struct PrompterModelFile: Sendable {
    let source: URL
    let bytes: Int64
    let sha256: String

    // Run file I/O away from the main actor. Hash in chunks so a 5 GB model
    // never needs a second copy in memory just to check its integrity.
    fileprivate func verify(_ url: URL) async throws -> ModelStamp {
        guard let stamp = ModelStamp(url), stamp.bytes == bytes else {
            throw ModelError("The model file has the wrong size. Check the selected version and try again.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256,
              ModelStamp(url) == stamp else {
            throw ModelError("The model didn’t pass verification. Use the official file for this model or download it again.")
        }
        return stamp
    }

    fileprivate func stage(at temporary: URL, session: URLSession,
                           progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        let directory = temporary.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = capacity?.volumeAvailableCapacityForImportantUsage, free < bytes {
            throw ModelError("There isn’t enough free space for this model.")
        }
        let delegate = ModelProgress(bytes: bytes, report: progress)
        let (file, response) = try await session.download(from: source, delegate: delegate)
        defer { try? fm.removeItem(at: file) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ModelError("The model download failed. Check your connection and retry.")
        }
        try fm.moveItem(at: file, to: temporary)
    }
}

// Each transfer owns a delegate. Only the session delegate queue writes
// observation. Async URLSession downloads bypass didWriteData callbacks.
private final class ModelProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let bytes: Int64
    let report: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(bytes: Int64, report: @escaping @Sendable (Double) -> Void) {
        self.bytes = bytes
        self.report = report
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let step = max(1, bytes / 500)
        observation = task.observe(\.countOfBytesReceived, options: [.new, .old]) { [bytes, report] _, change in
            guard let total = change.newValue, total / step != (change.oldValue ?? 0) / step else { return }
            report(min(1, Double(total) / Double(bytes)))
        }
    }
}

@MainActor final class PrompterModels: ObservableObject {
    @Published private(set) var downloading: PrompterIntelligence?
    @Published private(set) var progress = 0.0
    @Published private(set) var verifying = false
    @Published private(set) var problem: String?

    private let directory: URL?
    private let session: URLSession
    private let catalog: (PrompterIntelligence) -> PrompterModelFile?
    private let sharedFolders: [URL]?
    private var verified: [URL: ModelStamp] = [:]
    private var rejected: [URL: ModelStamp] = [:]
    private var operation: Task<Void, Never>?
    private var ticket = UUID()

    init(directory: URL?, session: URLSession = URLSession(configuration: .ephemeral),
         sharedFolders: [URL]? = nil, catalog: @escaping (PrompterIntelligence) -> PrompterModelFile? = { $0.file }) {
        self.directory = directory?.appendingPathComponent("Models", isDirectory: true)
        self.session = session
        self.sharedFolders = sharedFolders
        self.catalog = catalog
    }

    deinit { operation?.cancel() }

    private func location(_ model: PrompterIntelligence) -> URL? {
        guard model.isGemma, let file = catalog(model) else { return nil }
        return directory?.appendingPathComponent(file.source.lastPathComponent)
    }

    func hasFile(for model: PrompterIntelligence) -> Bool {
        location(model).flatMap(ModelStamp.init) != nil
    }

    /// Look up exact known paths only. Shared files always stay in their
    /// original folders. Never enumerate a home directory or modify a cache.
    private func candidates(for model: PrompterIntelligence) -> [URL] {
        guard let file = catalog(model), let managed = location(model) else { return [] }
        let name = file.source.lastPathComponent
        if let sharedFolders {
            return [managed] + sharedFolders.map { $0.appendingPathComponent(name) }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        var paths = [managed]
        if let configured = Bundle.main.object(forInfoDictionaryKey: "StudioGemmaModels") as? String,
           configured.hasPrefix("/") {
            paths.append(URL(fileURLWithPath: configured, isDirectory: true).appendingPathComponent(name))
        }
        let repo = file.source.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().lastPathComponent
        let common = [
            "Models/" + name,
            ".cache/llama.cpp/" + name,
            ".lmstudio/models/google/" + repo + "/" + name,
            ".cache/huggingface/hub/models--google--" + repo + "/blobs/" + file.sha256,
            ".ollama/models/blobs/sha256-" + file.sha256
        ]
        return paths + common.map { home.appendingPathComponent($0) }
    }

    func installedURL(for model: PrompterIntelligence) -> URL? {
        candidates(for: model).first { url in
            guard let stamp = ModelStamp(url) else { return false }
            return stamp.bytes == catalog(model)?.bytes && rejected[url] != stamp
        }
    }

    func sharedURL(for model: PrompterIntelligence) -> URL? {
        guard let found = installedURL(for: model), found != location(model) else { return nil }
        return found
    }

    /// Hash off the main actor before the first load and after replacement.
    /// A damaged cache entry must not hide another usable copy.
    func verifiedURL(for model: PrompterIntelligence) async throws -> URL {
        guard let file = catalog(model) else { throw ModelError("Unknown model.") }
        var rejectedFile = false
        for url in candidates(for: model) {
            try Task.checkCancellation()
            guard let stamp = ModelStamp(url), stamp.bytes == file.bytes, rejected[url] != stamp else { continue }
            if verified[url] == stamp { return url }
            do {
                let checked = try await file.verify(url)
                try Task.checkCancellation()
                guard checked == ModelStamp(url) else { continue }
                verified[url] = checked
                return url
            } catch {
                try Task.checkCancellation()
                rejectedFile = true
                rejected[url] = stamp
            }
        }
        if rejectedFile {
            problem = hasFile(for: model) ? "Delete the damaged copy of \(model.title) and install it again."
                : "The local file didn’t pass verification. Download a verified copy of \(model.title)."
        }
        throw ModelError("Install a verified copy of \(model.title) first.")
    }

    func download(_ model: PrompterIntelligence) {
        guard downloading == nil, let file = catalog(model), let url = location(model) else { return }
        guard !hasFile(for: model) else {
            problem = "Delete the existing copy of \(model.title) before replacing it."
            return
        }
        guard sharedURL(for: model) == nil else { return }
        let id = UUID()
        ticket = id
        downloading = model
        problem = nil
        operation = Task { [weak self, session] in
            // Stage beside the destination so publication is a single rename.
            let staged = url.deletingLastPathComponent().appendingPathComponent(".\(id).partial")
            defer {
                try? FileManager.default.removeItem(at: staged)
                if self?.ticket == id { self?.reset() }
            }
            do {
                try Task.checkCancellation()
                try await file.stage(at: staged, session: session) { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.ticket == id, !self.verifying else { return }
                        self.progress = max(value, self.progress)
                    }
                }
                try Task.checkCancellation()
                self?.progress = 1
                self?.verifying = true
                let checked = try await file.verify(staged)
                try Task.checkCancellation()
                guard let self, self.ticket == id else { return }
                guard ModelStamp(staged) == checked else { throw ModelError("The model changed during verification.") }
                try FileManager.default.moveItem(at: staged, to: url)
                self.verified[url] = checked
                self.rejected[url] = nil
            } catch {
                if !Task.isCancelled, self?.ticket == id { self?.problem = error.localizedDescription }
            }
        }
    }

    func cancel() {
        operation?.cancel()
        reset()
    }

    private func reset() {
        ticket = UUID()
        operation = nil
        downloading = nil
        progress = 0
        verifying = false
    }

    func delete(_ model: PrompterIntelligence) {
        guard downloading == nil, let url = location(model), hasFile(for: model) else { return }
        do {
            try FileManager.default.removeItem(at: url)
            verified[url] = nil
            rejected[url] = nil
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}
