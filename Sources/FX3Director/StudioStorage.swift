import Foundation
import StudioCore

enum StudioStorage {
    static let offline = CommandLine.arguments.contains { ["--demo", "--mcptest", "--selftest", "--directortest", "--shottest", "--snapshot"].contains($0) }
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("FX3 Director", isDirectory: true)

    struct Conflict: LocalizedError {
        let file: String
        var errorDescription: String? {
            "\(file) changed outside this window. Your changes were not saved. Reopen FX3 Director to load the current file."
        }
    }

    /// A cached library or script must never replace a newer copy, even if both
    /// versions decode successfully. Coordinate the check and write across app instances.
    final class ArchiveFile {
        let url: URL
        private var original: Data?

        init(_ url: URL) { self.url = url }

        private func read(_ location: URL) throws -> Data? {
            do { return try Data(contentsOf: location) }
            catch CocoaError.fileReadNoSuchFile { return nil }
        }

        func load<T: Decodable>(_ type: T.Type) throws -> T? {
            guard let bytes = try read(url) else { return nil }
            let value = try JSONDecoder().decode(type, from: bytes)
            original = bytes
            return value
        }

        func save<T: Codable & Equatable>(_ value: T) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var error: NSError?
            var result: Result<Data, Error>?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { destination in
                result = Result {
                    guard try read(destination) == original else { throw Conflict(file: url.lastPathComponent) }
                    return try StudioStorage.save(value, at: destination)
                }
            }
            if let error { throw error }
            guard let result else { throw CameraError("Could not access the saved file.") }
            original = try result.get()
        }
    }

    /// Reopen and validate a sibling before replacing the last good file.
    @discardableResult static func save<T: Codable & Equatable>(_ value: T, at destination: URL) throws -> Data {
        let folder = destination.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let candidate = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: candidate) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: candidate, options: .withoutOverwriting)
        let bytes = try Data(contentsOf: candidate)
        guard try JSONDecoder().decode(T.self, from: bytes) == value else {
            throw CameraError("Could not verify the saved file.")
        }
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: candidate)
        } else {
            try fm.moveItem(at: candidate, to: destination)
        }
        return bytes
    }
}

/// The same file tracks one take from arming through review. Missing footage
/// and review failures never erase the destination or recording evidence.
struct TakeJournal {
    let directory: URL
    init(directory: URL = StudioStorage.directory) {
        self.directory = directory.appendingPathComponent("Takes", isDirectory: true)
    }
    func write(_ record: TakeRecord) throws {
        try StudioStorage.save(record, at: directory.appendingPathComponent(record.id.uuidString + ".json"))
    }
}
