import Foundation
import StudioCore
import Darwin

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

    /// Chosen from the archive's immutable expected bytes, not a later path lookup.
    enum AtomicReplacement {
        case create, replace
    }

    /// Coordinate archive writes across app instances and compare expected
    /// bytes before installation. Uncoordinated last-moment changes can race.
    final class ArchiveFile {
        struct WriteMayHaveChanged: LocalizedError {
            let file: String
            var errorDescription: String? {
                "\(file) may have changed while saving. Inspect the saved file and its original folder before continuing. A hidden .tmp recovery copy may remain in the original or moved folder; it may be incomplete or changed."
            }
        }

        struct CandidateCleanupFailed: LocalizedError {
            let file: String
            var errorDescription: String? {
                "The app did not install the update to \(file), but a hidden temporary file may remain in the original or moved folder and may contain unsaved data. Inspect the folder and remove it when safe."
            }
        }

        // Per-call test seam; ordinary saves never provide a hook.
        enum WriteStage: Equatable {
            case openedCandidate, willWriteCandidate, willInstall, didInstall, didCoordinate
        }

        // Keep these descriptors until after coordination returns, so a
        // coordinator error can still retain a known-private create candidate.
        private final class WriteAttempt {
            var directoryFD: Int32 = -1
            var candidateFD: Int32 = -1
            var candidateName: String?
            var finalSecurity: JournalFileSecurity.Facts?
            var installed = false

            deinit {
                if candidateFD >= 0 { Darwin.close(candidateFD) }
                if directoryFD >= 0 { Darwin.close(directoryFD) }
            }
        }

        let url: URL
        private let maximumBytes: Int?
        private var original: Data?
        private var unverifiedWrite = false
        #if DEBUG
        // Fault injection for a single instance in disconnected tests only.
        var compareAndSaveTestHook: ((WriteStage) throws -> Void)?
        #endif

        init(_ url: URL, maximumBytes: Int? = nil) {
            self.url = url
            self.maximumBytes = maximumBytes
        }

        private func read(_ location: URL) throws -> Data? {
            if let maximumBytes { return try StudioStorage.readBounded(location, limit: maximumBytes) }
            do { return try Data(contentsOf: location) }
            catch CocoaError.fileReadNoSuchFile { return nil }
        }

        func load<T: Decodable>(_ type: T.Type) throws -> T? {
            guard !unverifiedWrite else { throw WriteMayHaveChanged(file: url.lastPathComponent) }
            guard let bytes = try read(url) else { return nil }
            let value = try JSONDecoder().decode(type, from: bytes)
            original = bytes
            return value
        }

        func save<T: Codable & Equatable>(_ value: T) throws {
            try commit(value, beforeCommit: {})
        }

        /// Stage and verify first, then recheck both the caller's state and the
        /// original bytes immediately before the atomic replacement. No caller
        /// state should be published until this returns successfully.
        func compareAndSave<T: Codable & Equatable>(_ value: T, beforeCommit: () throws -> Void = {}) throws {
            #if DEBUG
            if let compareAndSaveTestHook {
                try commit(value, testHook: compareAndSaveTestHook, beforeCommit: beforeCommit)
                return
            }
            #endif
            try commit(value, beforeCommit: beforeCommit)
        }

        /// Exercise the ordinary save path at its security and install boundaries.
        func saveForTesting<T: Codable & Equatable>(_ value: T,
                                                    testHook: (WriteStage) throws -> Void) throws {
            try commit(value, testHook: testHook, beforeCommit: {})
        }

        /// Deterministically inject a competing write after the last check;
        /// production callers use compareAndSave's unchanged validation hook.
        func compareAndSaveForTesting<T: Codable & Equatable>(_ value: T,
                                                              afterValidation: () throws -> Void) throws {
            try commit(value, afterValidationForTesting: afterValidation, beforeCommit: {})
        }

        private func commit<T: Codable & Equatable>(_ value: T,
                                                     testHook: (WriteStage) throws -> Void = { _ in },
                                                     afterValidationForTesting: () throws -> Void = {},
                                                     beforeCommit: () throws -> Void) throws {
            guard !unverifiedWrite else { throw WriteMayHaveChanged(file: url.lastPathComponent) }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let expected = original
            let attempt = WriteAttempt()
            var error: NSError?
            var result: Result<Data, Error>?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { destination in
                result = Result {
                    try stageAndInstall(value, at: destination, expected: expected, attempt: attempt, testHook: testHook,
                                        afterValidationForTesting: afterValidationForTesting, beforeCommit: beforeCommit)
                }
            }
            let verified: Bool
            if let result {
                switch result {
                case .success: verified = true
                case .failure: verified = false
                }
            } else { verified = false }
            // This seam models a coordination failure after a verified
            // accessor returned. Production saves use the no-op hook.
            var testCoordinationError: Error?
            if attempt.installed && verified && error == nil {
                do { try testHook(.didCoordinate) } catch { testCoordinationError = error }
            }
            if attempt.installed && (!verified || error != nil || testCoordinationError != nil) {
                unverifiedWrite = true
                _ = finishCandidate(attempt, retainPrivate: true)
                throw WriteMayHaveChanged(file: url.lastPathComponent)
            }
            if !finishCandidate(attempt, retainPrivate: false) {
                if attempt.installed {
                    unverifiedWrite = true
                    throw WriteMayHaveChanged(file: url.lastPathComponent)
                }
                throw CandidateCleanupFailed(file: url.lastPathComponent)
            }
            if let error { throw error }
            guard let result else { throw CameraError("Could not access the saved file.") }
            original = try result.get()
        }

        /// Return false when cleanup could not establish that our staged name
        /// was removed. On an uncertain install, keep only a name that still
        /// identifies the known-private candidate; recovery is not guaranteed.
        private func finishCandidate(_ attempt: WriteAttempt, retainPrivate: Bool) -> Bool {
            let fd = attempt.candidateFD, directoryFD = attempt.directoryFD
            guard fd >= 0, directoryFD >= 0, let name = attempt.candidateName else { return true }
            if retainPrivate, let known = attempt.finalSecurity,
               (known.mode & mode_t(0o177)) == 0,
               let current = try? security(fd), current == known,
               (try? entry(name, in: directoryFD, matches: fd)) == true {
                return true
            }
            do {
                if try entry(name, in: directoryFD, matches: fd) {
                    let status = name.withCString { Darwin.unlinkat(directoryFD, $0, 0) }
                    if status != 0 && errno != ENOENT { return false }
                }
                if attempt.installed { return true }
                // Before installation a still-linked inode may have been
                // moved elsewhere; do not remove an unrelated substitute.
                var info = stat()
                return fstat(fd, &info) == 0 && info.st_nlink == 0
            } catch { return false }
        }

        private func security(_ fd: Int32) throws -> JournalFileSecurity.Facts {
            do { return try JournalFileSecurity.inspect(fd: fd) }
            catch { throw CameraError("The saved file's security settings cannot be verified or preserved safely.") }
        }

        private func entry(_ name: String, in directoryFD: Int32, matches fd: Int32) throws -> Bool {
            var entryInfo = stat(), fileInfo = stat()
            let status = name.withCString { Darwin.fstatat(directoryFD, $0, &entryInfo, AT_SYMLINK_NOFOLLOW) }
            if status != 0 {
                if errno == ENOENT { return false }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard fstat(fd, &fileInfo) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return (entryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
                && entryInfo.st_dev == fileInfo.st_dev && entryInfo.st_ino == fileInfo.st_ino
        }

        private func sameFile(_ first: Int32, _ second: Int32) throws -> Bool {
            var a = stat(), b = stat()
            guard fstat(first, &a) == 0, fstat(second, &b) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return (a.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
                && (b.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
                && a.st_dev == b.st_dev && a.st_ino == b.st_ino
        }

        private func absent(_ name: String, in directoryFD: Int32) throws -> Bool {
            var info = stat()
            let status = name.withCString { Darwin.fstatat(directoryFD, $0, &info, AT_SYMLINK_NOFOLLOW) }
            if status == 0 { return false }
            if errno == ENOENT { return true }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        private func sameDirectory(_ fd: Int32, at folder: URL) throws -> Bool {
            // Follow an existing parent symlink as before, but keep the opened
            // directory for all candidate and destination namespace operations.
            let current = folder.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
            guard current >= 0 else { return false }
            defer { Darwin.close(current) }
            var first = stat(), second = stat()
            guard fstat(fd, &first) == 0, fstat(current, &second) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return first.st_dev == second.st_dev && first.st_ino == second.st_ino
        }

        private func readFile(_ fd: Int32) throws -> Data {
            if let maximumBytes { return try StudioStorage.readBounded(fd, limit: maximumBytes) }
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
                throw CameraError("The saved file is not a regular file.")
            }
            var bytes = Data()
            var buffer = [UInt8](repeating: 0, count: 16_384)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count == 0 { return bytes }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                bytes.append(contentsOf: buffer.prefix(count))
            }
        }

        private func rewind(_ fd: Int32) throws {
            guard Darwin.lseek(fd, 0, SEEK_SET) >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        private func writeBytes(_ bytes: Data, to fd: Int32) throws {
            try bytes.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    guard count > 0 else { throw POSIXError(.EIO) }
                    offset += count
                }
            }
        }

        private func stageAndInstall<T: Codable & Equatable>(_ value: T, at destination: URL, expected: Data?,
                                                             attempt: WriteAttempt,
                                                             testHook: (WriteStage) throws -> Void,
                                                             afterValidationForTesting: () throws -> Void,
                                                             beforeCommit: () throws -> Void) throws -> Data {
            let folder = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let directoryFD = folder.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
            guard directoryFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            attempt.directoryFD = directoryFD
            guard try sameDirectory(directoryFD, at: folder) else { throw Conflict(file: url.lastPathComponent) }

            let name = destination.lastPathComponent
            let opened = name.withCString { Darwin.openat(directoryFD, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
            let existingFD: Int32?
            if opened < 0 {
                let code = errno
                guard code == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                existingFD = nil
            } else { existingFD = opened }
            defer { if let existingFD { Darwin.close(existingFD) } }

            let existingSecurity: JournalFileSecurity.Facts?
            if let existingFD {
                guard let expected, try entry(name, in: directoryFD, matches: existingFD),
                      try readFile(existingFD) == expected else { throw Conflict(file: url.lastPathComponent) }
                existingSecurity = try security(existingFD)
                guard try entry(name, in: directoryFD, matches: existingFD) else {
                    throw Conflict(file: url.lastPathComponent)
                }
            } else {
                guard expected == nil else { throw Conflict(file: url.lastPathComponent) }
                existingSecurity = nil
            }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let encoded = try encoder.encode(value)
            guard maximumBytes.map({ encoded.count <= $0 }) ?? true else {
                throw CameraError("The saved file exceeds its size limit.")
            }
            let candidate = ".\(UUID().uuidString).tmp"
            let candidateFD = candidate.withCString {
                Darwin.openat(directoryFD, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            }
            guard candidateFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            attempt.candidateFD = candidateFD
            attempt.candidateName = candidate
            try testHook(.openedCandidate)
            // 0600 alone is not private when a new inode inherited an ACL.
            // Inspect before writing any archive content and fail closed.
            let candidateSecurity = try security(candidateFD)
            guard (candidateSecurity.mode & mode_t(0o177)) == 0 else {
                throw CameraError("The saved file's temporary candidate is not private.")
            }
            // An open O_RDWR descriptor still works when the umask removed
            // owner-read permission. Do not report success for an archive
            // that the user could not reopen after the descriptor is closed.
            guard (candidateSecurity.mode & mode_t(0o400)) != 0 else {
                throw CameraError("The saved file's temporary candidate would not be readable.")
            }
            if let existingSecurity {
                guard candidateSecurity.owner == existingSecurity.owner,
                      candidateSecurity.group == existingSecurity.group else {
                    throw CameraError("The saved file's ownership cannot be preserved safely.")
                }
            }
            try testHook(.willWriteCandidate)
            guard try security(candidateFD) == candidateSecurity,
                  try entry(candidate, in: directoryFD, matches: candidateFD) else {
                throw CameraError("The saved file's temporary candidate changed before writing.")
            }
            try writeBytes(encoded, to: candidateFD)
            try rewind(candidateFD)
            let verified = try readFile(candidateFD)
            guard verified == encoded, try JSONDecoder().decode(T.self, from: verified) == value,
                  try security(candidateFD) == candidateSecurity,
                  try entry(candidate, in: directoryFD, matches: candidateFD) else {
                throw CameraError("Could not verify the saved file.")
            }

            // Keep the caller's validation before the final expected-byte check.
            try beforeCommit()
            guard try sameDirectory(directoryFD, at: folder) else { throw Conflict(file: url.lastPathComponent) }
            if let existingFD {
                guard let expected, let existingSecurity,
                      try entry(name, in: directoryFD, matches: existingFD) else {
                    throw Conflict(file: url.lastPathComponent)
                }
                try rewind(existingFD)
                guard try readFile(existingFD) == expected,
                      try security(existingFD) == existingSecurity,
                      try entry(name, in: directoryFD, matches: existingFD) else {
                    throw Conflict(file: url.lastPathComponent)
                }
            } else {
                guard try absent(name, in: directoryFD) else { throw Conflict(file: url.lastPathComponent) }
            }
            try rewind(candidateFD)
            guard try readFile(candidateFD) == verified else {
                throw CameraError("The saved file's temporary candidate changed while saving.")
            }
            var finalSecurity = try security(candidateFD)
            guard finalSecurity == candidateSecurity else {
                throw CameraError("The saved file's temporary security changed while saving.")
            }
            if let existingSecurity {
                let restricted = finalSecurity.mode & existingSecurity.mode
                guard (restricted & mode_t(0o400)) != 0 else {
                    throw CameraError("The saved file would not be readable without changing its permissions.")
                }
                if restricted != finalSecurity.mode {
                    guard fchmod(candidateFD, restricted) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                let adjusted = try security(candidateFD)
                guard adjusted.owner == finalSecurity.owner, adjusted.group == finalSecurity.group,
                      adjusted.flags == finalSecurity.flags, adjusted.mode == restricted else {
                    throw CameraError("The saved file's temporary security changed while saving.")
                }
                finalSecurity = adjusted
            }
            guard try entry(candidate, in: directoryFD, matches: candidateFD) else {
                throw CameraError("The saved file's temporary candidate changed while saving.")
            }
            attempt.finalSecurity = finalSecurity
            try testHook(.willInstall)
            try afterValidationForTesting()
            // Creation is selected from the immutable expected bytes, never a
            // later exists check. Coordination cannot make rename a byte- or
            // metadata-CAS against an uncoordinated last-moment substitution.
            // Arbitrary extended attributes are not inspected or preserved.
            let status = candidate.withCString { source in
                name.withCString { target in
                    if expected == nil { return Darwin.linkat(directoryFD, source, directoryFD, target, 0) }
                    return Darwin.renameat(directoryFD, source, directoryFD, target)
                }
            }
            if status != 0 {
                let code = errno
                if expected == nil && code == EEXIST { throw Conflict(file: url.lastPathComponent) }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            attempt.installed = true
            try testHook(.didInstall)
            let installedFD = name.withCString {
                Darwin.openat(directoryFD, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            }
            guard installedFD >= 0 else { throw CameraError("Could not verify the installed saved file.") }
            defer { Darwin.close(installedFD) }
            guard try sameFile(installedFD, candidateFD),
                  try security(installedFD) == finalSecurity,
                  try StudioStorage.readBounded(installedFD, limit: verified.count) == verified,
                  try security(installedFD) == finalSecurity,
                  try entry(name, in: directoryFD, matches: installedFD),
                  destination.lastPathComponent == url.lastPathComponent,
                  try sameDirectory(directoryFD, at: folder),
                  try sameDirectory(directoryFD, at: url.deletingLastPathComponent()) else {
                throw CameraError("Could not verify the installed saved file.")
            }
            // Readback detects lasting substitutions; it is not a CAS and
            // cannot prevent or observe every uncoordinated transient change.
            return verified
        }
    }

    /// Reopen and validate a sibling before replacing the last good file.
    @discardableResult static func save<T: Codable & Equatable>(_ value: T, at destination: URL,
                                                               atomic: AtomicReplacement? = nil,
                                                               maximumBytes: Int? = nil,
                                                               beforeReplace: () throws -> Void = {}) throws -> Data {
        let folder = destination.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let candidate = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: candidate) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(value)
        guard maximumBytes.map({ encoded.count <= $0 }) ?? true else {
            throw CameraError("The saved file exceeds its size limit.")
        }
        try encoded.write(to: candidate, options: .withoutOverwriting)
        let bytes = try Data(contentsOf: candidate)
        guard try JSONDecoder().decode(T.self, from: bytes) == value else {
            throw CameraError("Could not verify the saved file.")
        }
        try beforeReplace()
        if let atomic {
            // A new file always uses a no-clobber link even if another writer
            // creates the path after the final expected-absence check. For an
            // existing file, rename is atomic but cannot byte-CAS against an
            // uncoordinated writer after the last comparison.
            let status = candidate.path.withCString { source in
                destination.path.withCString { target in
                    switch atomic {
                    case .create: return Darwin.link(source, target)
                    case .replace: return Darwin.rename(source, target)
                    }
                }
            }
            if status != 0 {
                let code = errno
                if case .create = atomic, code == EEXIST { throw Conflict(file: destination.lastPathComponent) }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        } else if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: candidate)
        } else {
            try fm.moveItem(at: candidate, to: destination)
        }
        return bytes
    }

    /// Never follow a history symlink or block on a FIFO, and stop even if a
    /// regular file grows after its initial size check.
    static func readBounded(_ url: URL, limit: Int) throws -> Data? {
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fd) }
        return try readBounded(fd, limit: limit)
    }

    static func readBounded(_ fd: Int32, limit: Int) throws -> Data {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size >= 0, info.st_size <= Int64(limit) else {
            throw CameraError("The saved file is not a bounded regular file.")
        }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: min(16_384, limit + 1))
        while bytes.count <= limit {
            let available = min(buffer.count, limit + 1 - bytes.count)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, available) }
            if count == 0 { return bytes }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        throw CameraError("The saved file grew beyond its size limit.")
    }
}

/// The same file tracks one take from arming through review. Missing footage
/// and review failures never erase the destination or recording evidence.
final class TakeJournal {
    let directory: URL
    static let cleanupWarning = "A temporary take-log file may remain in the original or moved Takes folder, or another location, and may contain take data. Check after all saves finish; do not delete anything until you have inspected it."
    /// A later successful write does not prove an earlier candidate was removed.
    private(set) var cleanupProblem: String?
    // Only a journal successfully written by this instance may be updated.
    // readAll deliberately does not adopt existing records as writable.
    private var originals: [UUID: Data] = [:]
    // Retain the first committed directory itself, not just its inode number:
    // holding the descriptor prevents inode reuse from authorizing a later
    // unrelated folder with byte-identical journal contents.
    private var committedDirectoryFD: Int32?
    // A successful namespace operation with an unverifiable outcome is
    // neither a clean failure nor a trustworthy new baseline. Retain whether
    // the folder also moved so retries keep the relevant recovery guidance.
    private var unverifiedWrites: [UUID: Bool] = [:]
    // Bound both startup work and individual allocations, even if this folder
    // contains unrelated files, devices, symlinks or a damaged giant journal.
    static let maximumEntries = 5_000
    static let maximumRecords = 2_000
    static let maximumRecordBytes = 1_048_576
    static let maximumTotalBytes = 32 * 1_048_576

    struct Contents {
        var records: [TakeRecord]
        var hasUnreadableFiles: Bool
    }

    /// The replacement reached the opened folder, but its original path no
    /// longer identifies that folder. The update may be in the moved folder.
    struct DirectoryChangedAfterWrite: LocalizedError {
        var errorDescription: String? {
            "The take history folder changed while saving. Check the original folder for the updated take log."
        }
    }

    /// A temporary candidate is retained only if its identity and private
    /// security can still be verified. Recovery is not guaranteed, especially
    /// if security inspection fails or a rename consumed the temporary name.
    struct WriteMayHaveChanged: LocalizedError {
        var directoryChanged = false
        var errorDescription: String? {
            let folderWarning = directoryChanged
                ? "The take history folder changed while saving. Check the original folder for the updated take log. " : ""
            return folderWarning + "The take log may have changed while saving. Inspect the local take history before continuing. A hidden .tmp recovery copy may remain in the original or moved Takes folder; it may be incomplete or changed."
        }
    }

    // Per-call, deterministic test seam; production writes do not supply one.
    enum WriteStage: Equatable {
        case openedDirectory, openedCandidate, willWriteCandidate, verifiedCandidate, willReplace, didReplace, willCleanCandidate, didCoordinate
    }

    init(directory: URL = StudioStorage.directory) {
        self.directory = directory.appendingPathComponent("Takes", isDirectory: true)
    }

    deinit {
        if let committedDirectoryFD { Darwin.close(committedDirectoryFD) }
    }

    /// Read the existing individual journals, without modifying or inventing
    /// records for the aggregate counts in older scripts.
    func readAll() throws -> Contents {
        let descriptor = directory.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        if descriptor < 0 {
            if errno == ENOENT { return Contents(records: [], hasUnreadableFiles: false) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard let listing = fdopendir(descriptor) else {
            let code = errno
            Darwin.close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { closedir(listing) }
        var records: [TakeRecord] = []
        var seen = Set<UUID>(), unreadable = false
        var visited = 0, totalBytes = 0
        while visited < Self.maximumEntries && records.count < Self.maximumRecords {
            errno = 0
            guard let entry = readdir(listing) else {
                if errno != 0 { unreadable = true }
                break
            }
            visited += 1
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingUTF8: $0) }
            }
            guard let name else { unreadable = true; continue }
            // This name is only a hint; never open, adopt or remove it here.
            // Another window may still be saving, so the warning stays cautious.
            if name.hasPrefix("."), name.hasSuffix(".tmp"),
               UUID(uuidString: String(name.dropFirst().dropLast(4))) != nil {
                cleanupProblem = Self.cleanupWarning
                continue
            }
            let filename = name as NSString
            guard filename.pathExtension.lowercased() == "json",
                  let id = UUID(uuidString: filename.deletingPathExtension) else { continue }
            guard seen.insert(id).inserted else {
                unreadable = true
                continue
            }
            do {
                let remaining = Self.maximumTotalBytes - totalBytes
                guard remaining > 0 else { unreadable = true; break }
                let bytes = try readRegularFile(name, in: descriptor, limit: min(Self.maximumRecordBytes, remaining))
                totalBytes += bytes.count
                let record = try JSONDecoder().decode(TakeRecord.self, from: bytes)
                guard record.id == id else { unreadable = true; continue }
                records.append(record)
            } catch { unreadable = true }
        }
        if visited == Self.maximumEntries || records.count == Self.maximumRecords { unreadable = true }
        return Contents(records: records, hasUnreadableFiles: unreadable)
    }

    private struct RegularFile {
        let bytes: Data
        let security: JournalFileSecurity.Facts?
    }

    private func readRegularFile(_ name: String, in directoryFD: Int32, limit: Int) throws -> Data {
        guard let file = try readRegularFileIfPresent(name, in: directoryFD, limit: limit) else {
            throw POSIXError(.ENOENT)
        }
        return file.bytes
    }

    private func readRegularFileIfPresent(_ name: String, in directoryFD: Int32, limit: Int,
                                          matching originalFD: Int32? = nil,
                                          verifySecurity: Bool = false) throws -> RegularFile? {
        // Opening relative to the already-open directory avoids following a
        // replaced parent; NOFOLLOW and NONBLOCK reject links and special files.
        let fd = name.withCString { Darwin.openat(directoryFD, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fd) }
        if let originalFD {
            guard try sameFile(fd, originalFD) else {
                throw CameraError("The take log candidate changed while saving.")
            }
        }
        let security: JournalFileSecurity.Facts?
        if verifySecurity { security = try JournalFileSecurity.inspect(fd: fd) }
        else { security = nil }
        let bytes = try StudioStorage.readBounded(fd, limit: limit)
        if let security {
            guard try JournalFileSecurity.inspect(fd: fd) == security else {
                throw StudioStorage.Conflict(file: name)
            }
        }
        return RegularFile(bytes: bytes, security: security)
    }

    private func sameFile(_ first: Int32, _ second: Int32) throws -> Bool {
        var a = stat(), b = stat()
        guard fstat(first, &a) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard fstat(second, &b) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    private func requireSameDirectory(_ originalFD: Int32, at location: URL) throws {
        let currentFD = location.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard currentFD >= 0 else { throw StudioStorage.Conflict(file: directory.lastPathComponent) }
        defer { Darwin.close(currentFD) }
        guard try sameFile(originalFD, currentFD) else {
            throw StudioStorage.Conflict(file: directory.lastPathComponent)
        }
    }

    private func entry(_ name: String, in directoryFD: Int32, matches originalFD: Int32) throws -> Bool {
        var entryInfo = stat(), originalInfo = stat()
        let status = name.withCString { Darwin.fstatat(directoryFD, $0, &entryInfo, AT_SYMLINK_NOFOLLOW) }
        if status != 0 {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard fstat(originalFD, &originalInfo) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return (entryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
            && entryInfo.st_dev == originalInfo.st_dev && entryInfo.st_ino == originalInfo.st_ino
    }

    private func writeBytes(_ bytes: Data, to fd: Int32) throws {
        try bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard count > 0 else { throw POSIXError(.EIO) }
                offset += count
            }
        }
    }

    func write(_ record: TakeRecord, testHook: ((WriteStage) throws -> Void)? = nil) throws {
        if let directoryChanged = unverifiedWrites[record.id] {
            throw WriteMayHaveChanged(directoryChanged: directoryChanged)
        }
        // Create Takes relative to an opened parent so an existing Takes
        // symlink is never traversed, even during directory creation.
        let parent = directory.deletingLastPathComponent()
        let folderName = directory.lastPathComponent
        let ownedDirectory = committedDirectoryFD
        if ownedDirectory == nil {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let parentFD = parent.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        if parentFD < 0 {
            if ownedDirectory != nil { throw StudioStorage.Conflict(file: folderName) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(parentFD) }
        if ownedDirectory == nil {
            let made = folderName.withCString { Darwin.mkdirat(parentFD, $0, mode_t(0o777)) }
            if made != 0 && errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        let directoryFD = folderName.withCString {
            Darwin.openat(parentFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        if directoryFD < 0 {
            if ownedDirectory != nil { throw StudioStorage.Conflict(file: folderName) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(directoryFD) }
        if let ownedDirectory {
            guard try sameFile(ownedDirectory, directoryFD) else {
                throw StudioStorage.Conflict(file: folderName)
            }
        }
        try testHook?(.openedDirectory)
        try requireSameDirectory(directoryFD, at: directory)

        // Obtain the long-lived descriptor before any replacement. A failure to
        // duplicate therefore cannot leave a committed write reported as an
        // ordinary no-write failure. Discard it if the first attempt fails.
        var pendingDirectoryFD: Int32?
        if ownedDirectory == nil {
            let duplicate = fcntl(directoryFD, F_DUPFD_CLOEXEC, 0)
            guard duplicate >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            pendingDirectoryFD = duplicate
        }
        defer { if let pendingDirectoryFD { Darwin.close(pendingDirectoryFD) } }

        let name = record.id.uuidString + ".json"
        let url = directory.appendingPathComponent(name)
        let expected = originals[record.id]
        var committed: Data?
        var installed = false
        var error: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { destination in
            result = Result {
                func checkLocation() throws {
                    guard destination.lastPathComponent == name else { throw StudioStorage.Conflict(file: name) }
                    try requireSameDirectory(directoryFD, at: directory)
                    try requireSameDirectory(directoryFD, at: destination.deletingLastPathComponent())
                }
                try checkLocation()
                let original = try readRegularFileIfPresent(name, in: directoryFD, limit: Self.maximumRecordBytes,
                                                            verifySecurity: true)
                guard original?.bytes == expected else {
                    throw StudioStorage.Conflict(file: name)
                }

                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let encoded = try encoder.encode(record)
                guard encoded.count <= Self.maximumRecordBytes else {
                    throw CameraError("The saved file exceeds its size limit.")
                }
                let candidate = ".\(UUID().uuidString).tmp"
                let candidateFD = candidate.withCString {
                    Darwin.openat(directoryFD, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
                }
                guard candidateFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                var retainCandidate = false
                defer {
                    // Do not knowingly unlink a different object at the
                    // temporary name, or resolve the parent path again. An
                    // uncertain install may leave a private recovery candidate.
                    if !retainCandidate {
                        do {
                            if try entry(candidate, in: directoryFD, matches: candidateFD) {
                                try testHook?(.willCleanCandidate)
                                // A test or another process may have changed the name.
                                if try entry(candidate, in: directoryFD, matches: candidateFD) {
                                    let status = candidate.withCString { Darwin.unlinkat(directoryFD, $0, 0) }
                                    if status != 0 && errno != ENOENT { cleanupProblem = Self.cleanupWarning }
                                }
                            }
                            // Before install no links should remain; afterward
                            // the installed record accounts for at most one.
                            // A moved candidate may otherwise be invisible here.
                            var info = stat()
                            if fstat(candidateFD, &info) != 0 || info.st_nlink > (installed ? 1 : 0) {
                                cleanupProblem = Self.cleanupWarning
                            }
                        } catch {
                            cleanupProblem = Self.cleanupWarning
                        }
                    }
                    Darwin.close(candidateFD)
                }
                try testHook?(.openedCandidate)
                // A mode of 0600 is not enough if the new file inherited an
                // ACL. Verify the open candidate before writing any evidence.
                let candidateSecurity = try JournalFileSecurity.inspect(fd: candidateFD)
                guard (candidateSecurity.mode & mode_t(0o177)) == 0 else {
                    throw CameraError("The take log candidate is not private.")
                }
                guard (candidateSecurity.mode & mode_t(0o400)) != 0 else {
                    throw CameraError("The take log candidate would not be readable.")
                }
                if let existingSecurity = original?.security {
                    guard candidateSecurity.owner == existingSecurity.owner,
                          candidateSecurity.group == existingSecurity.group else {
                        throw CameraError("The take log's ownership cannot be preserved safely.")
                    }
                }
                try testHook?(.willWriteCandidate)
                // Narrow, but cannot eliminate, the interval in which an
                // uncoordinated writer could alter the inode's ACL or mode.
                guard try JournalFileSecurity.inspect(fd: candidateFD) == candidateSecurity,
                      try entry(candidate, in: directoryFD, matches: candidateFD) else {
                    throw CameraError("The take log candidate changed before saving.")
                }
                try writeBytes(encoded, to: candidateFD)
                guard let verified = try readRegularFileIfPresent(candidate, in: directoryFD,
                                                                  limit: Self.maximumRecordBytes, matching: candidateFD,
                                                                  verifySecurity: true),
                      verified.security == candidateSecurity,
                      verified.bytes == encoded,
                      try JSONDecoder().decode(TakeRecord.self, from: verified.bytes) == record else {
                    throw CameraError("Could not verify the saved file.")
                }
                try testHook?(.verifiedCandidate)
                try checkLocation()
                let current = try readRegularFileIfPresent(name, in: directoryFD, limit: Self.maximumRecordBytes,
                                                           verifySecurity: true)
                guard current?.bytes == expected, current?.security == original?.security else {
                    throw StudioStorage.Conflict(file: name)
                }
                var finalSecurity = try JournalFileSecurity.inspect(fd: candidateFD)
                guard finalSecurity == candidateSecurity else {
                    throw CameraError("The take log candidate's security changed while saving.")
                }
                if let currentSecurity = current?.security {
                    // Do not add POSIX mode bits that either the existing file
                    // or the umask-restricted candidate lacked. ACLs, owner,
                    // group and flags were checked on both open descriptors.
                    guard finalSecurity.owner == currentSecurity.owner,
                          finalSecurity.group == currentSecurity.group else {
                        throw CameraError("The take log's ownership cannot be preserved safely.")
                    }
                    let restricted = finalSecurity.mode & currentSecurity.mode
                    guard (restricted & mode_t(0o400)) != 0 else {
                        throw CameraError("The take log would not be readable without changing its permissions.")
                    }
                    guard fchmod(candidateFD, restricted) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    let adjusted = try JournalFileSecurity.inspect(fd: candidateFD)
                    guard adjusted.owner == finalSecurity.owner, adjusted.group == finalSecurity.group,
                          adjusted.flags == finalSecurity.flags, adjusted.mode == restricted else {
                        throw CameraError("The take log candidate's security changed while saving.")
                    }
                    finalSecurity = adjusted
                }
                guard try entry(candidate, in: directoryFD, matches: candidateFD) else {
                    throw CameraError("The take log candidate changed while saving.")
                }
                // Coordination serializes cooperating writers. renameat is not
                // a byte-CAS against an uncoordinated final-entry substitution
                // after these checks; the descriptor still prevents parent
                // path swaps from redirecting the replacement or cleanup.
                try testHook?(.willReplace)
                let status = candidate.withCString { source in
                    name.withCString { target in
                        if expected == nil {
                            // Creation must not replace a file that appeared
                            // after the expected-absence check.
                            return Darwin.linkat(directoryFD, source, directoryFD, target, 0)
                        }
                        return Darwin.renameat(directoryFD, source, directoryFD, target)
                    }
                }
                if status != 0 {
                    if expected == nil && errno == EEXIST { throw StudioStorage.Conflict(file: name) }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                installed = true
                if let retained = pendingDirectoryFD {
                    committedDirectoryFD = retained
                    pendingDirectoryFD = nil
                }
                // The namespace operation may have installed a substituted or
                // edited candidate. Reopen the installed entry without following
                // links, compare it to the still-open candidate inode, and read
                // back its bounded bytes before claiming a new baseline.
                do {
                    try testHook?(.didReplace)
                    guard let installed = try readRegularFileIfPresent(name, in: directoryFD,
                                                                       limit: Self.maximumRecordBytes, matching: candidateFD,
                                                                       verifySecurity: true),
                          installed.bytes == verified.bytes, installed.security == finalSecurity else {
                        throw WriteMayHaveChanged()
                    }
                } catch {
                    // For creation, the temporary name can be the only link
                    // left to our evidence. Keep it only while it still names
                    // this inode and a fresh check confirms the known-private
                    // security facts. If inspection fails, cleanup may remove
                    // it; replacement by rename may have consumed it already.
                    if (try? entry(candidate, in: directoryFD, matches: candidateFD)) == true,
                       let security = try? JournalFileSecurity.inspect(fd: candidateFD),
                       security == finalSecurity {
                        retainCandidate = true
                    }
                    unverifiedWrites[record.id] = false
                    throw WriteMayHaveChanged()
                }
                committed = verified.bytes
                // Catch a lasting move after the last pre-replacement check.
                // A transient swap restored before this check is not observable.
                do { try checkLocation() }
                catch { throw DirectoryChangedAfterWrite() }
                return verified.bytes
            }
        }
        // Model a coordinator failure after the accessor returns without a
        // global hook. The namespace operation may already have installed data,
        // even when the accessor separately reported a moved folder.
        var testCoordinationError: Error?
        if installed && error == nil {
            do { try testHook?(.didCoordinate) } catch { testCoordinationError = error }
        }
        if installed && (error != nil || testCoordinationError != nil || result == nil) {
            let directoryChanged: Bool
            if let result, case .failure(let issue) = result {
                directoryChanged = issue is DirectoryChangedAfterWrite
            } else {
                directoryChanged = false
            }
            unverifiedWrites[record.id] = directoryChanged
            throw WriteMayHaveChanged(directoryChanged: directoryChanged)
        }
        // A verified write to a moved folder keeps its baseline and pinned
        // descriptor, so restoring that same folder permits a later update.
        if let committed { originals[record.id] = committed }
        if let result, case .failure(let issue) = result { throw issue }
        if let error { throw error }
        guard let result else { throw CameraError("Could not access the saved file.") }
        _ = try result.get()
    }
}
