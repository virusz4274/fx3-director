import Darwin
import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// Every fixture lives under a unique temporary root and has no real media,
/// preferences, equipment, registrations, or shared test hooks.
private struct JournalSafetyFixture {
    let root: URL
    let sentinel = Data("unrelated evidence".utf8)

    var takes: URL { root.appendingPathComponent("Takes", isDirectory: true) }
    var moved: URL { root.appendingPathComponent("Takes-moved", isDirectory: true) }
    var target: URL { root.appendingPathComponent("unrelated", isDirectory: true) }
    var marker: URL { target.appendingPathComponent("sentinel.txt") }

    init() throws {
        root = TestScratch.parent
            .appendingPathComponent("TakeJournalSafety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    }

    func file(_ record: TakeRecord, in folder: URL) -> URL {
        folder.appendingPathComponent(record.id.uuidString + ".json")
    }

    func entries(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    func seedTarget(_ record: TakeRecord, matching original: Data? = nil) throws {
        try sentinel.write(to: marker)
        if let original { try original.write(to: file(record, in: target)) }
    }

    func expectTargetUnchanged(_ record: TakeRecord, matching original: Data? = nil) throws {
        var expected = ["sentinel.txt"]
        if let original {
            expected.append(record.id.uuidString + ".json")
            #expect(try Data(contentsOf: file(record, in: target)) == original)
        }
        #expect(try entries(target) == expected.sorted())
        #expect(try Data(contentsOf: marker) == sentinel)
    }

    func replaceTakesWithSymlink() throws {
        try FileManager.default.moveItem(at: takes, to: moved)
        try FileManager.default.createSymbolicLink(at: takes, withDestinationURL: target)
    }

    func restoreMovedTakes() throws {
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: takes.path)
        guard destination == target.path else { throw POSIXError(.EINVAL) }
        try FileManager.default.removeItem(at: takes) // Only the fixture's verified symlink.
        try FileManager.default.moveItem(at: moved, to: takes)
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

private func journalSafetyRecord(title: String = "Opening") -> TakeRecord {
    let session = UUID()
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    return TakeCoordinator(route: route, owner: .manual, shotID: UUID(), title: title).record
}

@Test func takeJournalRejectsSymlinkPresentBeforeOpening() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let record = journalSafetyRecord()
    let existing = Data("unrelated journal".utf8)
    try f.seedTarget(record, matching: existing)
    try FileManager.default.createSymbolicLink(at: f.takes, withDestinationURL: f.target)
    let journal = TakeJournal(directory: f.root)

    #expect(throws: (any Error).self) { try journal.write(record) }
    #expect(throws: (any Error).self) { try journal.readAll() }
    try f.expectTargetUnchanged(record, matching: existing)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.takes.path) == f.target.path)
}

@Test func takeJournalRejectsSymlinkSwapAfterDirectoryOpen() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let original = try Data(contentsOf: f.file(record, in: f.takes))
    try f.seedTarget(record, matching: original)
    var updated = record
    updated.review = "A later review"
    var reachedHook = false

    #expect(throws: StudioStorage.Conflict.self) {
        try journal.write(updated) { stage in
            if stage == .openedDirectory {
                reachedHook = true
                try f.replaceTakesWithSymlink()
            }
        }
    }
    #expect(reachedHook)
    #expect(try Data(contentsOf: f.file(record, in: f.moved)) == original)
    #expect(try f.entries(f.moved) == [record.id.uuidString + ".json"])
    try f.expectTargetUnchanged(record, matching: original)

    // A rejected update must not advance the per-record expected bytes.
    try f.restoreMovedTakes()
    try journal.write(updated)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(record, in: f.takes))) == updated)
}

@Test func takeJournalRejectsSymlinkSwapWhileCoordinated() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let original = try Data(contentsOf: f.file(record, in: f.takes))
    try f.seedTarget(record, matching: original)
    var updated = record
    updated.review = "Updated only in the original folder"
    var sawCandidate = false

    #expect(throws: StudioStorage.Conflict.self) {
        try journal.write(updated) { stage in
            if stage == .verifiedCandidate {
                sawCandidate = try f.entries(f.takes).contains { $0.hasPrefix(".") && $0.hasSuffix(".tmp") }
                try f.replaceTakesWithSymlink()
            }
        }
    }
    #expect(sawCandidate)
    #expect(try Data(contentsOf: f.file(record, in: f.moved)) == original)
    // Cleanup is relative to the opened, now-moved directory as well.
    #expect(try f.entries(f.moved) == [record.id.uuidString + ".json"])
    try f.expectTargetUnchanged(record, matching: original)
}

@Test func takeJournalRejectsReplacementWithAnotherRealDirectory() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let original = try Data(contentsOf: f.file(record, in: f.takes))
    try f.seedTarget(record, matching: original)
    var updated = record
    updated.review = "Do not write into a different directory"
    var reachedHook = false

    #expect(throws: StudioStorage.Conflict.self) {
        try journal.write(updated) { stage in
            if stage == .verifiedCandidate {
                reachedHook = true
                try FileManager.default.moveItem(at: f.takes, to: f.moved)
                try FileManager.default.moveItem(at: f.target, to: f.takes)
            }
        }
    }
    #expect(reachedHook)
    #expect(try Data(contentsOf: f.file(record, in: f.moved)) == original)
    #expect(try f.entries(f.moved) == [record.id.uuidString + ".json"])
    #expect(try Data(contentsOf: f.file(record, in: f.takes)) == original)
    #expect(try Data(contentsOf: f.takes.appendingPathComponent("sentinel.txt")) == f.sentinel)
    #expect(try f.entries(f.takes) == [record.id.uuidString + ".json", "sentinel.txt"].sorted())
}

@Test func takeJournalLateSwapReportsMovedWriteWithoutTouchingTarget() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let original = try Data(contentsOf: f.file(record, in: f.takes))
    try f.seedTarget(record, matching: original)
    var updated = record
    updated.review = "A completed update"
    var reachedHook = false

    // This runs after the last pre-replacement path check. The replacement can
    // only reach the opened directory; the post-check must report the move.
    #expect(throws: TakeJournal.DirectoryChangedAfterWrite.self) {
        try journal.write(updated) { stage in
            if stage == .willReplace {
                reachedHook = true
                try f.replaceTakesWithSymlink()
            }
        }
    }
    #expect(reachedHook)
    let movedBytes = try Data(contentsOf: f.file(record, in: f.moved))
    #expect(try JSONDecoder().decode(TakeRecord.self, from: movedBytes) == updated)
    #expect(try f.entries(f.moved) == [record.id.uuidString + ".json"])
    try f.expectTargetUnchanged(record, matching: original)

    // The update did happen in the moved folder, even though it was reported
    // as inaccessible. Restoring that folder permits the next lifecycle write.
    try f.restoreMovedTakes()
    updated.review = "Another review"
    try journal.write(updated)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(record, in: f.takes))) == updated)
}

@Test func takeJournalLateSwapDuringFirstCreateCannotRedirectLink() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try f.seedTarget(record)
    var reachedHook = false

    #expect(throws: TakeJournal.DirectoryChangedAfterWrite.self) {
        try journal.write(record) { stage in
            if stage == .willReplace {
                reachedHook = true
                try f.replaceTakesWithSymlink()
            }
        }
    }
    #expect(reachedHook)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(record, in: f.moved))) == record)
    #expect(try f.entries(f.moved) == [record.id.uuidString + ".json"])
    try f.expectTargetUnchanged(record)

    try f.restoreMovedTakes()
    var update = record
    update.review = "The original take remains writable"
    try journal.write(update)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(record, in: f.takes))) == update)
}

@Test func takeJournalRejectsByteIdenticalFolderBetweenWrites() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let original = try Data(contentsOf: f.file(record, in: f.takes))
    try FileManager.default.moveItem(at: f.takes, to: f.moved)
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
    try original.write(to: f.file(record, in: f.takes)) // Different folder, identical journal.
    let marker = f.takes.appendingPathComponent("sentinel.txt")
    try f.sentinel.write(to: marker)
    var update = record
    update.review = "Only the originally owned directory may receive this"

    #expect(throws: StudioStorage.Conflict.self) { try journal.write(update) }
    let newRecord = journalSafetyRecord(title: "A separate take")
    #expect(throws: StudioStorage.Conflict.self) { try journal.write(newRecord) }
    #expect(try Data(contentsOf: f.file(record, in: f.moved)) == original)
    #expect(try Data(contentsOf: f.file(record, in: f.takes)) == original)
    #expect(try Data(contentsOf: marker) == f.sentinel)
    #expect(try f.entries(f.takes) == [record.id.uuidString + ".json", "sentinel.txt"].sorted())

    let replacement = f.root.appendingPathComponent("replacement-retained", isDirectory: true)
    try FileManager.default.moveItem(at: f.takes, to: replacement)
    try FileManager.default.moveItem(at: f.moved, to: f.takes)
    try journal.write(update) // The held descriptor still identifies original A.
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(record, in: f.takes))) == update)
    #expect(try Data(contentsOf: f.file(record, in: replacement)) == original)
}

@Test func takeJournalDoesNotRecreateMissingOwnedFolder() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    try FileManager.default.moveItem(at: f.takes, to: f.moved)
    var update = record
    update.review = "Wait for the original folder"
    #expect(throws: StudioStorage.Conflict.self) { try journal.write(update) }
    #expect(!FileManager.default.fileExists(atPath: f.takes.path))
    try FileManager.default.moveItem(at: f.moved, to: f.takes)
    try journal.write(update)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(record, in: f.takes))) == update)
}

@Test func takeJournalFailedFirstWriteDoesNotPinAProvisionalFolder() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    var reachedReplacement = false, reachedCoordinatorReturn = false
    #expect(throws: CancellationError.self) {
        try journal.write(record) { stage in
            if stage == .didCoordinate { reachedCoordinatorReturn = true }
            if stage == .willReplace {
                reachedReplacement = true
                throw CancellationError()
            }
        }
    }
    #expect(reachedReplacement && !reachedCoordinatorReturn)
    #expect(try f.entries(f.takes).isEmpty)
    try FileManager.default.moveItem(at: f.takes, to: f.moved)
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
    try journal.write(record) // The failed attempt never committed to A.
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(record, in: f.takes))) == record)
    #expect(try f.entries(f.moved).isEmpty)
}

@Test func takeJournalQuarantinesCoordinatorAmbiguityAfterCreateAndReplace() throws {
    for replacing in [false, true] {
        let f = try JournalSafetyFixture()
        defer { f.clean() }
        let journal = TakeJournal(directory: f.root), original = journalSafetyRecord()
        if replacing { try journal.write(original) }
        var proposed = original
        proposed.review = replacing ? "Updated review" : "First review"
        var reachedCoordinatorReturn = false

        #expect(throws: TakeJournal.WriteMayHaveChanged.self) {
            try journal.write(proposed) { stage in
                if stage == .didCoordinate {
                    reachedCoordinatorReturn = true
                    throw POSIXError(.EIO)
                }
            }
        }
        #expect(reachedCoordinatorReturn)
        let file = f.file(proposed, in: f.takes)
        let installed = try Data(contentsOf: file)
        let decoded = try JSONDecoder().decode(TakeRecord.self, from: installed)
        #expect(decoded == proposed)
        let visible = try journal.readAll()
        #expect(visible.records == [proposed])

        var retry = proposed
        retry.review = "Do not overwrite an uncertain result"
        #expect(throws: TakeJournal.WriteMayHaveChanged.self) { try journal.write(retry) }
        let afterRetry = try Data(contentsOf: file)
        #expect(afterRetry == installed)

        // Even an uncertain first create pins the original folder. A different
        // record remains writable only after that very folder is restored.
        try FileManager.default.moveItem(at: f.takes, to: f.moved)
        try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
        let other = journalSafetyRecord(title: "Independent take")
        #expect(throws: StudioStorage.Conflict.self) { try journal.write(other) }
        #expect(!FileManager.default.fileExists(atPath: f.file(other, in: f.takes).path))
        let replacement = f.root.appendingPathComponent("replacement", isDirectory: true)
        try FileManager.default.moveItem(at: f.takes, to: replacement)
        try FileManager.default.moveItem(at: f.moved, to: f.takes)
        try journal.write(other)
        let otherBytes = try Data(contentsOf: f.file(other, in: f.takes))
        let otherDecoded = try JSONDecoder().decode(TakeRecord.self, from: otherBytes)
        #expect(otherDecoded == other)
        #expect(throws: TakeJournal.WriteMayHaveChanged.self) { try journal.write(retry) }
        let final = try Data(contentsOf: file)
        #expect(final == installed)
    }
}

@Test func takeJournalCoordinatorAmbiguityRetainsMovedFolderGuidance() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try f.seedTarget(record)
    var reachedCoordinatorReturn = false
    var reported: TakeJournal.WriteMayHaveChanged?

    do {
        try journal.write(record) { stage in
            if stage == .willReplace { try f.replaceTakesWithSymlink() }
            if stage == .didCoordinate {
                reachedCoordinatorReturn = true
                throw POSIXError(.EIO)
            }
        }
        Issue.record("A coordinator failure after installation must be uncertain.")
    } catch let error as TakeJournal.WriteMayHaveChanged {
        reported = error
    }
    #expect(reachedCoordinatorReturn && reported?.directoryChanged == true)
    #expect(reported?.localizedDescription.contains("folder changed") == true)
    let movedBytes = try Data(contentsOf: f.file(record, in: f.moved))
    let movedRecord = try JSONDecoder().decode(TakeRecord.self, from: movedBytes)
    #expect(movedRecord == record)
    try f.expectTargetUnchanged(record)
    try f.restoreMovedTakes()

    var retry = record
    retry.review = "Do not overwrite after the coordinator error"
    var retryError: TakeJournal.WriteMayHaveChanged?
    do {
        try journal.write(retry)
        Issue.record("An uncertain record must remain quarantined.")
    } catch let error as TakeJournal.WriteMayHaveChanged {
        retryError = error
    }
    #expect(retryError?.directoryChanged == true)
    #expect(retryError?.localizedDescription.contains("folder changed") == true)
    let afterRetry = try Data(contentsOf: f.file(record, in: f.takes))
    #expect(afterRetry == movedBytes)
}

@Test func takeJournalPinsFirstWriteEvenWhenItsFolderMovesAfterCheck() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    var reachedReplacement = false
    #expect(throws: TakeJournal.DirectoryChangedAfterWrite.self) {
        try journal.write(record) { stage in
            if stage == .willReplace {
                reachedReplacement = true
                try FileManager.default.moveItem(at: f.takes, to: f.moved)
                try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
            }
        }
    }
    #expect(reachedReplacement)
    let committed = try Data(contentsOf: f.file(record, in: f.moved))
    #expect(try JSONDecoder().decode(TakeRecord.self, from: committed) == record)
    try committed.write(to: f.file(record, in: f.takes)) // B has the same bytes as A.
    var update = record
    update.review = "Do not authorize the copied directory"
    #expect(throws: StudioStorage.Conflict.self) { try journal.write(update) }
    #expect(try Data(contentsOf: f.file(record, in: f.moved)) == committed)
    #expect(try Data(contentsOf: f.file(record, in: f.takes)) == committed)

    let replacement = f.root.appendingPathComponent("copied-folder", isDirectory: true)
    try FileManager.default.moveItem(at: f.takes, to: replacement)
    try FileManager.default.moveItem(at: f.moved, to: f.takes)
    try journal.write(update)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(record, in: f.takes))) == update)
    #expect(try Data(contentsOf: f.file(record, in: replacement)) == committed)
}

@Test func takeJournalReportsCandidateNameSubstitutionAfterInstall() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    let foreign = Data("substituted candidate".utf8)
    let retained = f.root.appendingPathComponent("retained-candidate")
    var substituted: URL?

    #expect(throws: TakeJournal.WriteMayHaveChanged.self) {
        try journal.write(record) { stage in
            if stage == .willReplace {
                let name = try #require(f.entries(f.takes).first { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })
                let candidate = f.takes.appendingPathComponent(name)
                try FileManager.default.moveItem(at: candidate, to: retained)
                try foreign.write(to: candidate, options: .withoutOverwriting)
                substituted = candidate
            }
        }
    }
    let candidate = try #require(substituted)
    #expect(try Data(contentsOf: f.file(record, in: f.takes)) == foreign)
    // Cleanup must not unlink the unexpected object at the candidate name.
    #expect(try Data(contentsOf: candidate) == foreign)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: retained)) == record)
    #expect(throws: TakeJournal.WriteMayHaveChanged.self) { try journal.write(record) }

    // Even a first write that could not be verified binds A, not a later B.
    try FileManager.default.moveItem(at: f.takes, to: f.moved)
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
    try foreign.write(to: f.file(record, in: f.takes))
    let other = journalSafetyRecord(title: "Another record")
    #expect(throws: StudioStorage.Conflict.self) { try journal.write(other) }
    #expect(!FileManager.default.fileExists(atPath: f.file(other, in: f.takes).path))
    #expect(try Data(contentsOf: f.file(record, in: f.moved)) == foreign)
    #expect(try Data(contentsOf: f.file(record, in: f.takes)) == foreign)
}

@Test func takeJournalReportsCandidateBytesChangedBeforeRename() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    var update = record
    update.review = "Candidate before tampering"
    let foreign = Data("edited candidate bytes".utf8)
    var reachedReplacement = false

    #expect(throws: TakeJournal.WriteMayHaveChanged.self) {
        try journal.write(update) { stage in
            if stage == .willReplace {
                reachedReplacement = true
                let name = try #require(f.entries(f.takes).first { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })
                let candidate = f.takes.appendingPathComponent(name)
                let fd = candidate.path.withCString { Darwin.open($0, O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC) }
                guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                defer { Darwin.close(fd) }
                let count = foreign.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                guard count == foreign.count else { throw POSIXError(.EIO) }
            }
        }
    }
    #expect(reachedReplacement)
    #expect(try Data(contentsOf: f.file(record, in: f.takes)) == foreign)
    #expect(throws: TakeJournal.WriteMayHaveChanged.self) { try journal.write(update) }
    #expect(try f.entries(f.takes) == [record.id.uuidString + ".json"])
}

@Test func takeJournalReportsWhenInstalledFileCannotBeVerified() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try f.seedTarget(record)
    let retained = f.root.appendingPathComponent("installed-record")
    var reachedInstall = false

    #expect(throws: TakeJournal.WriteMayHaveChanged.self) {
        try journal.write(record) { stage in
            if stage == .didReplace {
                reachedInstall = true
                try FileManager.default.moveItem(at: f.file(record, in: f.takes), to: retained)
                try FileManager.default.createSymbolicLink(at: f.file(record, in: f.takes), withDestinationURL: f.marker)
            }
        }
    }
    #expect(reachedInstall)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: retained)) == record)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.file(record, in: f.takes).path) == f.marker.path)
    #expect(throws: TakeJournal.WriteMayHaveChanged.self) { try journal.write(record) }
    try f.expectTargetUnchanged(record)
}

@Test func takeJournalRetainsPrivateCandidateWhenNewEntryDisappears() throws {
    let guidance = try #require(TakeJournal.WriteMayHaveChanged().errorDescription)
    #expect(guidance.contains("A hidden .tmp recovery copy may remain"))
    #expect(guidance.contains("it may be incomplete or changed"))
    for replaceWithForeign in [false, true] {
        let f = try JournalSafetyFixture()
        defer { f.clean() }
        let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
        let destination = f.file(record, in: f.takes)
        let foreign = Data("another writer's evidence".utf8)
        try f.seedTarget(record)
        var candidateName: String?

        #expect(throws: TakeJournal.WriteMayHaveChanged.self) {
            try journal.write(record) { stage in
                if stage == .didReplace {
                    candidateName = try #require(f.entries(f.takes).first {
                        $0.hasPrefix(".") && $0.hasSuffix(".tmp")
                    })
                    try FileManager.default.removeItem(at: destination)
                    if replaceWithForeign { try foreign.write(to: destination, options: .withoutOverwriting) }
                }
            }
        }

        let name = try #require(candidateName)
        let candidate = f.takes.appendingPathComponent(name)
        let bytes = try Data(contentsOf: candidate)
        #expect(try JSONDecoder().decode(TakeRecord.self, from: bytes) == record)
        let attrs = try FileManager.default.attributesOfItem(atPath: candidate.path)
        let mode = try #require(attrs[.posixPermissions] as? NSNumber).intValue
        #expect(mode & 0o177 == 0)
        if replaceWithForeign {
            #expect(try Data(contentsOf: destination) == foreign)
            #expect(try f.entries(f.takes) == [name, record.id.uuidString + ".json"].sorted())
        } else {
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            #expect(try f.entries(f.takes) == [name])
        }
        #expect(throws: TakeJournal.WriteMayHaveChanged.self) { try journal.write(record) }
        #expect(try Data(contentsOf: candidate) == bytes)
        if replaceWithForeign { #expect(try Data(contentsOf: destination) == foreign) }
        try f.expectTargetUnchanged(record)
    }
}

@Test func takeJournalProtectsExpectedBytesAndConcurrentCreation() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let first = TakeJournal(directory: f.root), peer = TakeJournal(directory: f.root)
    let record = journalSafetyRecord()
    try first.write(record)
    let file = f.file(record, in: f.takes)
    let original = try Data(contentsOf: file)
    #expect(try peer.readAll().records == [record])
    // Reading another window's history never grants permission to replace it.
    #expect(throws: StudioStorage.Conflict.self) { try peer.write(record) }
    #expect(try Data(contentsOf: file) == original)

    var update = record
    update.review = "Review"
    let external = Data("external change".utf8)
    #expect(throws: StudioStorage.Conflict.self) {
        try first.write(update) { stage in
            if stage == .verifiedCandidate { try external.write(to: file) }
        }
    }
    #expect(try Data(contentsOf: file) == external)
    #expect(try f.entries(f.takes) == [record.id.uuidString + ".json"])
    try original.write(to: file)
    try first.write(update) // The failed write did not adopt the external bytes.

    let unrelated = journalSafetyRecord(title: "Another take")
    try peer.write(unrelated)
    let fresh = journalSafetyRecord(title: "Racing create")
    let foreign = Data("another writer's file".utf8)
    #expect(throws: StudioStorage.Conflict.self) {
        try peer.write(fresh) { stage in
            if stage == .willReplace {
                try foreign.write(to: f.file(fresh, in: f.takes), options: .withoutOverwriting)
            }
        }
    }
    #expect(try Data(contentsOf: f.file(fresh, in: f.takes)) == foreign)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: file)) == update)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(unrelated, in: f.takes))) == unrelated)
    #expect(try f.entries(f.takes).allSatisfy { !$0.hasSuffix(".tmp") })
}

@Test func takeJournalRejectsUnsafeAndOversizedEntries() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let file = f.file(record, in: f.takes), saved = f.root.appendingPathComponent("original.json")
    let original = try Data(contentsOf: file)
    try f.seedTarget(record)
    try FileManager.default.moveItem(at: file, to: saved)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: f.marker)
    var update = record
    update.review = "Must not follow the final symlink"
    #expect(throws: (any Error).self) { try journal.write(update) }
    #expect(try Data(contentsOf: saved) == original)
    #expect(try Data(contentsOf: f.marker) == f.sentinel)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == f.marker.path)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.moveItem(at: saved, to: file)

    let fifoRecord = journalSafetyRecord(title: "FIFO")
    let fifo = f.file(fifoRecord, in: f.takes)
    let fifoStatus = fifo.path.withCString { Darwin.mkfifo($0, mode_t(0o600)) }
    try #require(fifoStatus == 0)
    #expect(throws: (any Error).self) { try journal.write(fifoRecord) }
    var info = stat()
    let statStatus = fifo.path.withCString { Darwin.lstat($0, &info) }
    #expect(statStatus == 0 && (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFIFO))

    let hugeRecord = journalSafetyRecord(title: "Oversized existing entry")
    let hugeFile = f.file(hugeRecord, in: f.takes)
    let hugeBytes = Data(repeating: 65, count: TakeJournal.maximumRecordBytes + 1)
    try hugeBytes.write(to: hugeFile)
    #expect(throws: (any Error).self) { try journal.write(hugeRecord) }
    #expect(try Data(contentsOf: hugeFile) == hugeBytes)
    update.review = String(repeating: "x", count: TakeJournal.maximumRecordBytes + 1)
    #expect(throws: CameraError.self) { try journal.write(update) }
    #expect(try Data(contentsOf: file) == original)
    #expect(try f.entries(f.takes).allSatisfy { !$0.hasSuffix(".tmp") })
    try f.expectTargetUnchanged(record)
}

@Test func takeJournalDoesNotRemoveSubstitutedCandidate() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let original = try Data(contentsOf: f.file(record, in: f.takes))
    try f.seedTarget(record)
    var update = record
    update.review = "Candidate substitution"
    var substituted: URL?

    #expect(throws: CameraError.self) {
        try journal.write(update) { stage in
            if stage == .verifiedCandidate {
                let name = try #require(f.entries(f.takes).first { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })
                let candidate = f.takes.appendingPathComponent(name)
                try FileManager.default.moveItem(at: candidate, to: f.root.appendingPathComponent("retained-candidate"))
                try FileManager.default.createSymbolicLink(at: candidate, withDestinationURL: f.marker)
                substituted = candidate
            }
        }
    }
    let link = try #require(substituted)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == f.marker.path)
    #expect(try Data(contentsOf: f.file(record, in: f.takes)) == original)
    try f.expectTargetUnchanged(record)
}

@Test func takeJournalDoesNotBroadenPOSIXModeBits() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let file = f.file(record, in: f.takes)
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    let initialMode = try #require(attributes[.posixPermissions] as? NSNumber).intValue
    #expect(initialMode & 0o077 == 0)
    try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
    var update = record
    update.review = "Keep read-only permissions"
    try journal.write(update)
    let after = try FileManager.default.attributesOfItem(atPath: file.path)
    let finalMode = try #require(after[.posixPermissions] as? NSNumber).intValue
    #expect(finalMode & 0o777 == 0o400)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: file)) == update)
}

@Test func takeJournalRejectsInheritedCandidateACLBeforeWritingData() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
    let fd = f.takes.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { Darwin.close(fd) }
    // Filesystems without ACL support cannot create the fixture. The security
    // helper has separate fail-closed coverage for unsupported metadata reads.
    guard try JournalACLTestFixture.setInheritableGrant(fd: fd) else { return }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    var openedCandidate = false, wouldWrite = false

    #expect(throws: (any Error).self) {
        try journal.write(record) { stage in
            if stage == .openedCandidate {
                openedCandidate = true
                let name = try #require(f.entries(f.takes).first { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })
                let attributes = try FileManager.default.attributesOfItem(atPath: f.takes.appendingPathComponent(name).path)
                #expect((attributes[.size] as? NSNumber)?.intValue == 0)
            }
            if stage == .willWriteCandidate { wouldWrite = true }
        }
    }
    #expect(openedCandidate && !wouldWrite)
    #expect(try f.entries(f.takes).isEmpty)
}

@Test func takeJournalRejectsUnreadableCandidateBeforeWritingData() throws {
    // Change only this fixture inode, not the process-global umask used by
    // other concurrently running tests.
    for mode in [mode_t(0o200), mode_t(0o000)] {
        let f = try JournalSafetyFixture()
        defer { f.clean() }
        let journal = TakeJournal(directory: f.root)
        let record = journalSafetyRecord()
        var candidateFD: Int32 = -1
        defer { if candidateFD >= 0 { Darwin.close(candidateFD) } }
        var opened = false, wouldWrite = false

        #expect(throws: CameraError.self) {
            try journal.write(record) { stage in
                if stage == .openedCandidate {
                    opened = true
                    let name = try #require(f.entries(f.takes).first { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })
                    candidateFD = f.takes.appendingPathComponent(name).path.withCString {
                        Darwin.open($0, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
                    }
                    guard candidateFD >= 0, fchmod(candidateFD, mode) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                if stage == .willWriteCandidate { wouldWrite = true }
            }
        }
        #expect(opened && !wouldWrite)
        var info = stat()
        #expect(candidateFD >= 0 && fstat(candidateFD, &info) == 0)
        #expect(info.st_size == 0 && (info.st_mode & mode_t(0o777)) == mode)
        #expect(try f.entries(f.takes).isEmpty)
    }
}

@Test func takeJournalRejectsNonprivateCandidateBeforeWritingData() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    var changedMode = false, wouldWrite = false

    #expect(throws: CameraError.self) {
        try journal.write(record) { stage in
            if stage == .openedCandidate {
                let name = try #require(f.entries(f.takes).first { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })
                try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                      ofItemAtPath: f.takes.appendingPathComponent(name).path)
                changedMode = true
            }
            if stage == .willWriteCandidate { wouldWrite = true }
        }
    }
    #expect(changedMode && !wouldWrite)
    #expect(try f.entries(f.takes).isEmpty)
}

@Test func takeJournalRechecksCandidateSecurityImmediatelyBeforeWriting() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    var changedMode = false
    #expect(throws: CameraError.self) {
        try journal.write(record) { stage in
            if stage == .willWriteCandidate {
                let name = try #require(f.entries(f.takes).first { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })
                try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                      ofItemAtPath: f.takes.appendingPathComponent(name).path)
                changedMode = true
            }
        }
    }
    #expect(changedMode)
    #expect(try f.entries(f.takes).isEmpty)
}

@Test func takeJournalRejectsExistingACLWithoutReplacingEvidence() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let file = f.file(record, in: f.takes)
    let original = try Data(contentsOf: file)
    let fd = file.path.withCString { Darwin.open($0, O_RDWR | O_NOFOLLOW | O_CLOEXEC) }
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { Darwin.close(fd) }
    guard try JournalACLTestFixture.setDeny(fd: fd) else { return }
    var update = record
    update.review = "Do not discard an existing ACL"
    var openedCandidate = false

    #expect(throws: (any Error).self) {
        try journal.write(update) { stage in
            if stage == .openedCandidate { openedCandidate = true }
        }
    }
    #expect(!openedCandidate)
    #expect(throws: (any Error).self) { try JournalFileSecurity.inspect(fd: fd) }
    #expect(try Data(contentsOf: file) == original)
    #expect(try f.entries(f.takes) == [record.id.uuidString + ".json"])
}

@Test func takeJournalRejectsExistingInodeFlagsWithoutReplacement() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let file = f.file(record, in: f.takes)
    let original = try Data(contentsOf: file)
    let fd = file.path.withCString { Darwin.open($0, O_RDWR | O_NOFOLLOW | O_CLOEXEC) }
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { _ = Darwin.fchflags(fd, 0); Darwin.close(fd) }
    // On a filesystem that cannot set flags, the helper's separate tests cover
    // fail-closed metadata handling instead of pretending the flag was set.
    if Darwin.fchflags(fd, UInt32(UF_NODUMP)) != 0 {
        let code = errno
        if code == ENOTSUP || code == EOPNOTSUPP { return }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    var update = record
    update.review = "Do not drop inode flags"
    #expect(throws: (any Error).self) { try journal.write(update) }
    #expect(try Data(contentsOf: file) == original)
    #expect(try f.entries(f.takes) == [record.id.uuidString + ".json"])
}

@Test func takeJournalDetectsChangedExistingSecurityBeforeReplacement() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    let file = f.file(record, in: f.takes)
    let original = try Data(contentsOf: file)
    var update = record
    update.review = "Do not discard a concurrent permission change"
    var changedMode = false

    #expect(throws: StudioStorage.Conflict.self) {
        try journal.write(update) { stage in
            if stage == .verifiedCandidate {
                changedMode = true
                try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
            }
        }
    }
    #expect(changedMode)
    #expect(try Data(contentsOf: file) == original)
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    let mode = try #require(attributes[.posixPermissions] as? NSNumber).intValue
    #expect(mode & 0o777 == 0o400)
    #expect(try f.entries(f.takes) == [record.id.uuidString + ".json"])
}

@Test func takeJournalReportsPostInstallSecurityChange() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    var reachedInstall = false
    #expect(throws: TakeJournal.WriteMayHaveChanged.self) {
        try journal.write(record) { stage in
            if stage == .didReplace {
                reachedInstall = true
                try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                      ofItemAtPath: f.file(record, in: f.takes).path)
            }
        }
    }
    #expect(reachedInstall)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(record, in: f.takes))) == record)
    #expect(throws: TakeJournal.WriteMayHaveChanged.self) { try journal.write(record) }
    // Nonprivate or unverifiable security cannot safely retain a recovery
    // candidate, so recovery is not guaranteed even after an uncertain write.
    #expect(try f.entries(f.takes) == [record.id.uuidString + ".json"])
}

private enum JournalCleanupFixtureError: Error { case beforeInstall }

@Test func takeJournalWarnsAboutFailedCleanupAfterConfirmedCreate() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    var reachedCleanup = false
    try journal.write(record) { stage in
        if stage == .willCleanCandidate {
            reachedCleanup = true
            throw POSIXError(.EACCES)
        }
    }
    #expect(reachedCleanup && journal.cleanupProblem == TakeJournal.cleanupWarning)
    let file = f.file(record, in: f.takes)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: file)) == record)
    let candidateName = try #require(f.entries(f.takes).first { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })
    let candidate = f.takes.appendingPathComponent(candidateName)
    #expect(try Data(contentsOf: candidate) == Data(contentsOf: file))

    // The verified write remains the baseline. A later successful update must
    // not silently clear the warning about the old, still-linked candidate.
    var update = record
    update.review = "A later review"
    try journal.write(update)
    #expect(journal.cleanupProblem == TakeJournal.cleanupWarning)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: file)) == update)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: candidate)) == record)
    let reopened = TakeJournal(directory: f.root)
    let contents = try reopened.readAll()
    #expect(contents.records == [update] && !contents.hasUnreadableFiles)
    #expect(reopened.cleanupProblem == TakeJournal.cleanupWarning)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: candidate)) == record)
}

@Test func takeJournalWarnsWhenCandidateMovesAfterAConfirmedCreate() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    let moved = f.root.appendingPathComponent("moved-candidate")
    try journal.write(record) { stage in
        if stage == .willCleanCandidate {
            let name = try #require(f.entries(f.takes).first { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })
            try FileManager.default.moveItem(at: f.takes.appendingPathComponent(name), to: moved)
        }
    }
    #expect(journal.cleanupProblem == TakeJournal.cleanupWarning)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: moved)) == record)
    #expect(try f.entries(f.takes) == [record.id.uuidString + ".json"])
    // A later bounded scan cannot find a candidate moved outside Takes.
    let reopened = TakeJournal(directory: f.root)
    _ = try reopened.readAll()
    #expect(reopened.cleanupProblem == nil)
    #expect(FileManager.default.fileExists(atPath: moved.path))
}

@Test func takeJournalNormalCreateAndReplaceLeaveNoCleanupWarning() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    try journal.write(record)
    var update = record
    update.review = "A verified update"
    try journal.write(update)
    #expect(journal.cleanupProblem == nil)
    #expect(try f.entries(f.takes) == [record.id.uuidString + ".json"])
    let reopened = TakeJournal(directory: f.root)
    #expect(try reopened.readAll().records == [update])
    #expect(reopened.cleanupProblem == nil)
}

@Test func takeJournalPreservesOriginalFailureWhenCleanupAlsoFails() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    var reachedCleanup = false
    #expect(throws: JournalCleanupFixtureError.self) {
        try journal.write(record) { stage in
            if stage == .openedCandidate { throw JournalCleanupFixtureError.beforeInstall }
            if stage == .willCleanCandidate {
                reachedCleanup = true
                throw POSIXError(.EACCES)
            }
        }
    }
    #expect(reachedCleanup && journal.cleanupProblem == TakeJournal.cleanupWarning)
    #expect(!FileManager.default.fileExists(atPath: f.file(record, in: f.takes).path))
    #expect(try f.entries(f.takes).filter { $0.hasSuffix(".tmp") }.count == 1)
    try journal.write(record)
    #expect(journal.cleanupProblem == TakeJournal.cleanupWarning)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: f.file(record, in: f.takes))) == record)
}

@Test func takeJournalDoesNotRemoveACandidateSubstitutedDuringCleanup() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    let moved = f.root.appendingPathComponent("moved-candidate")
    let foreign = Data("unrelated replacement".utf8)
    var substituted: URL?
    #expect(throws: JournalCleanupFixtureError.self) {
        try journal.write(record) { stage in
            if stage == .openedCandidate { throw JournalCleanupFixtureError.beforeInstall }
            if stage == .willCleanCandidate {
                let name = try #require(f.entries(f.takes).first { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })
                let candidate = f.takes.appendingPathComponent(name)
                try FileManager.default.moveItem(at: candidate, to: moved)
                try foreign.write(to: candidate, options: .withoutOverwriting)
                substituted = candidate
            }
        }
    }
    let replacement = try #require(substituted)
    #expect(try Data(contentsOf: replacement) == foreign)
    #expect(FileManager.default.fileExists(atPath: moved.path))
    #expect(journal.cleanupProblem == TakeJournal.cleanupWarning)
}

@Test func takeJournalKeepsUncertainWriteQuarantinedWhenCleanupFails() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root), record = journalSafetyRecord()
    var reachedCleanup = false
    #expect(throws: TakeJournal.WriteMayHaveChanged.self) {
        try journal.write(record) { stage in
            if stage == .didReplace {
                try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                      ofItemAtPath: f.file(record, in: f.takes).path)
            }
            if stage == .willCleanCandidate {
                reachedCleanup = true
                throw POSIXError(.EACCES)
            }
        }
    }
    #expect(reachedCleanup && journal.cleanupProblem == TakeJournal.cleanupWarning)
    #expect(throws: TakeJournal.WriteMayHaveChanged.self) { try journal.write(record) }
    #expect(try f.entries(f.takes).contains { $0.hasSuffix(".tmp") })
}

@Test func takeJournalScanIgnoresNonCandidateTemporaryNames() throws {
    let f = try JournalSafetyFixture()
    defer { f.clean() }
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: false)
    try Data("other".utf8).write(to: f.takes.appendingPathComponent(".not-a-uuid.tmp"))
    let journal = TakeJournal(directory: f.root)
    let contents = try journal.readAll()
    #expect(contents.records.isEmpty && !contents.hasUnreadableFiles && journal.cleanupProblem == nil)
}
