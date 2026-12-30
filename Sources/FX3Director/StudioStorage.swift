import Foundation
import StudioCore

enum StudioStorage {
    static let offline = CommandLine.arguments.contains { ["--demo", "--selftest", "--directortest", "--shottest", "--snapshot"].contains($0) }
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("FX3 Director", isDirectory: true)

    /// Reopen and validate a sibling before replacing the last good file.
    static func save<T: Codable & Equatable>(_ value: T, at destination: URL) throws {
        let folder = destination.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let candidate = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: candidate) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: candidate, options: .withoutOverwriting)
        guard try JSONDecoder().decode(T.self, from: Data(contentsOf: candidate)) == value else {
            throw CameraError("Could not verify the saved file.")
        }
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: candidate)
        } else {
            try fm.moveItem(at: candidate, to: destination)
        }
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
