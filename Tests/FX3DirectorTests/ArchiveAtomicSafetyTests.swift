import Darwin
import Foundation
import Testing
@testable import FX3Director

private struct AtomicSafetyValue: Codable, Equatable {
    let title: String
    let revision: Int
}

/// Private scratch space only; no application settings, equipment, or media.
private struct AtomicSafetyFixture {
    let root: URL
    var file: URL { root.appendingPathComponent("plan.json") }

    init() throws {
        root = TestScratch.parent
            .appendingPathComponent("ArchiveAtomicSafety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func entries() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
    }

    func readValue() throws -> AtomicSafetyValue {
        try JSONDecoder().decode(AtomicSafetyValue.self, from: Data(contentsOf: file))
    }

    func candidate() throws -> URL {
        let names = try entries().filter { $0.hasPrefix(".") && $0.hasSuffix(".tmp") }
        #expect(names.count == 1)
        return root.appendingPathComponent(try #require(names.first))
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

private func openAtomicFixture(_ url: URL, flags: Int32 = O_RDONLY) throws -> Int32 {
    let fd = url.path.withCString { Darwin.open($0, flags | O_NOFOLLOW | O_CLOEXEC) }
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return fd
}

private func atomicFixtureStat(_ fd: Int32) throws -> stat {
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return info
}

private func setAtomicFixtureMode(_ fd: Int32, _ mode: mode_t) throws {
    guard fchmod(fd, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private func atomicFixtureSecurity(_ url: URL) throws -> JournalFileSecurity.Facts {
    let fd = try openAtomicFixture(url)
    defer { Darwin.close(fd) }
    return try JournalFileSecurity.inspect(fd: fd)
}

private func expectAtomicFixtureACL(_ fd: Int32) throws {
    do {
        _ = try JournalFileSecurity.inspect(fd: fd)
        Issue.record("An ACL-bearing archive fixture was accepted")
    } catch JournalFileSecurity.Failure.accessControlList { }
}

@Test func archiveNewSaveStagesAndInstallsPrivateReadableFile() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let value = AtomicSafetyValue(title: "Private new archive", revision: 1)
    var stages: [StudioStorage.ArchiveFile.WriteStage] = []
    var initialSecurity: JournalFileSecurity.Facts?

    try archive.saveForTesting(value) { stage in
        // Later post-install hooks may run after rename has consumed the
        // candidate name; these checks concern the pre-install stages only.
        guard stage == .openedCandidate || stage == .willWriteCandidate || stage == .willInstall else { return }
        stages.append(stage)
        let candidate = try f.candidate()
        let fd = try openAtomicFixture(candidate)
        defer { Darwin.close(fd) }
        let info = try atomicFixtureStat(fd)
        let security = try JournalFileSecurity.inspect(fd: fd)
        #expect((info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG))
        #expect(security.owner == geteuid())
        #expect((security.mode & mode_t(0o177)) == 0)
        #expect((security.mode & mode_t(0o400)) != 0)
        if stage == .openedCandidate {
            initialSecurity = security
            #expect(info.st_size == 0)
            #expect(!FileManager.default.fileExists(atPath: f.file.path))
        } else if stage == .willWriteCandidate {
            #expect(info.st_size == 0)
            #expect(security == initialSecurity)
        } else if stage == .willInstall {
            #expect(security == initialSecurity)
            #expect(try JSONDecoder().decode(AtomicSafetyValue.self, from: Data(contentsOf: candidate)) == value)
        }
    }
    #expect(stages == [.openedCandidate, .willWriteCandidate, .willInstall])
    #expect(try atomicFixtureSecurity(f.file) == initialSecurity)
    #expect(try f.readValue() == value)
    #expect(try f.entries() == ["plan.json"])
}

@Test func archiveNewCompareAndSaveAlsoInstallsPrivateFile() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let value = AtomicSafetyValue(title: "Private reviewed archive", revision: 1)
    var candidateSecurity: JournalFileSecurity.Facts?
    try archive.compareAndSaveForTesting(value) {
        let security = try atomicFixtureSecurity(f.candidate())
        #expect(security.owner == geteuid())
        #expect((security.mode & mode_t(0o177)) == 0)
        #expect((security.mode & mode_t(0o400)) != 0)
        candidateSecurity = security
    }
    #expect(candidateSecurity != nil)
    #expect(try atomicFixtureSecurity(f.file) == candidateSecurity)
    #expect(try f.readValue() == value)
    #expect(try f.entries() == ["plan.json"])
}

@Test func archiveSaveAndComparePreserveReadOnlyPermissions() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let first = AtomicSafetyValue(title: "Original", revision: 1)
    let second = AtomicSafetyValue(title: "Saved", revision: 2)
    let third = AtomicSafetyValue(title: "Compared", revision: 3)
    let fourth = AtomicSafetyValue(title: "Staged read-only", revision: 4)
    try archive.save(first)
    let fd = try openAtomicFixture(f.file)
    defer { Darwin.close(fd) }
    try setAtomicFixtureMode(fd, mode_t(0o400))
    let restricted = try JournalFileSecurity.inspect(fd: fd)
    #expect(restricted.mode == mode_t(0o400))

    try archive.save(second)
    #expect(try f.readValue() == second)
    #expect(try atomicFixtureSecurity(f.file) == restricted)
    try archive.compareAndSave(third)
    #expect(try f.readValue() == third)
    #expect(try atomicFixtureSecurity(f.file) == restricted)

    var inspectedBeforeInstall = false
    try archive.saveForTesting(fourth) { stage in
        if stage == .willInstall {
            inspectedBeforeInstall = true
            let candidate = try f.candidate()
            let security = try atomicFixtureSecurity(candidate)
            #expect(security == restricted)
        }
    }
    #expect(inspectedBeforeInstall)
    #expect(try f.readValue() == fourth)
    #expect(try atomicFixtureSecurity(f.file) == restricted)
    #expect(try f.entries() == ["plan.json"])
}

@Test func archiveRejectsUnreadableCandidateBeforeWritingWithoutBroadening() throws {
    // Simulate restrictive umasks on isolated candidate inodes, not the
    // process-global umask shared with concurrent tests.
    for mode in [mode_t(0o200), mode_t(0o000)] {
        let f = try AtomicSafetyFixture()
        defer { f.clean() }
        let archive = StudioStorage.ArchiveFile(f.file)
        var candidateFD: Int32 = -1
        defer { if candidateFD >= 0 { Darwin.close(candidateFD) } }
        var opened = false, wouldWrite = false

        #expect(throws: CameraError.self) {
            try archive.saveForTesting(AtomicSafetyValue(title: "Never written", revision: 1)) { stage in
                if stage == .openedCandidate {
                    opened = true
                    candidateFD = try openAtomicFixture(f.candidate())
                    try setAtomicFixtureMode(candidateFD, mode)
                }
                if stage == .willWriteCandidate { wouldWrite = true }
            }
        }
        #expect(opened && !wouldWrite)
        let fd = try #require(candidateFD >= 0 ? candidateFD : nil)
        let info = try atomicFixtureStat(fd)
        #expect(info.st_size == 0)
        #expect((info.st_mode & mode_t(0o777)) == mode)
        #expect(try f.entries().isEmpty)
    }
}

@Test func archiveRechecksCandidatePermissionsImmediatelyBeforeWriting() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    var candidateFD: Int32 = -1
    defer { if candidateFD >= 0 { Darwin.close(candidateFD) } }
    var changed = false
    #expect(throws: CameraError.self) {
        try archive.saveForTesting(AtomicSafetyValue(title: "Never written", revision: 1)) { stage in
            if stage == .willWriteCandidate {
                candidateFD = try openAtomicFixture(f.candidate())
                try setAtomicFixtureMode(candidateFD, mode_t(0o644))
                changed = true
            }
        }
    }
    #expect(changed)
    let fd = try #require(candidateFD >= 0 ? candidateFD : nil)
    #expect(try atomicFixtureStat(fd).st_size == 0)
    #expect(try f.entries().isEmpty)
}

@Test func archiveRejectsExistingDenyACLWithoutChangingFile() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let original = AtomicSafetyValue(title: "Original", revision: 1)
    let update = AtomicSafetyValue(title: "Must not replace ACL", revision: 2)
    try archive.save(original)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.file.path)
    let bytes = try Data(contentsOf: f.file)
    let fd = try openAtomicFixture(f.file, flags: O_RDWR)
    defer { Darwin.close(fd) }
    _ = try JournalFileSecurity.inspect(fd: fd) // Positive control on this inode.
    guard try JournalACLTestFixture.setDeny(fd: fd) else { return }
    try expectAtomicFixtureACL(fd)
    let before = try atomicFixtureStat(fd)

    #expect(throws: CameraError.self) { try archive.save(update) }
    #expect(throws: CameraError.self) { try archive.compareAndSave(update) }
    let pathFD = try openAtomicFixture(f.file)
    defer { Darwin.close(pathFD) }
    let after = try atomicFixtureStat(pathFD)
    #expect(after.st_dev == before.st_dev && after.st_ino == before.st_ino)
    #expect((after.st_mode & mode_t(0o7777)) == (before.st_mode & mode_t(0o7777)))
    #expect(try Data(contentsOf: f.file) == bytes)
    try expectAtomicFixtureACL(pathFD)
    #expect(try f.entries() == ["plan.json"])
}

@Test func archiveRejectsInheritedCandidateACLBeforeWritingAnyBytes() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let directoryFD = try openAtomicFixture(f.root, flags: O_RDONLY | O_DIRECTORY)
    defer { Darwin.close(directoryFD) }
    // A volume that cannot set ACLs cannot create this fixture; metadata
    // support and fail-closed behavior have separate security-helper tests.
    guard try JournalACLTestFixture.setInheritableGrant(fd: directoryFD) else { return }
    let archive = StudioStorage.ArchiveFile(f.file)
    var candidateFD: Int32 = -1
    defer { if candidateFD >= 0 { Darwin.close(candidateFD) } }
    var opened = false, wouldWrite = false

    #expect(throws: CameraError.self) {
        try archive.saveForTesting(AtomicSafetyValue(title: "Never written", revision: 1)) { stage in
            if stage == .openedCandidate {
                opened = true
                candidateFD = try openAtomicFixture(f.candidate())
                let info = try atomicFixtureStat(candidateFD)
                #expect(info.st_size == 0 && (info.st_mode & mode_t(0o077)) == 0)
                try expectAtomicFixtureACL(candidateFD)
            }
            if stage == .willWriteCandidate { wouldWrite = true }
        }
    }
    #expect(opened && !wouldWrite)
    let fd = try #require(candidateFD >= 0 ? candidateFD : nil)
    #expect(try atomicFixtureStat(fd).st_size == 0) // Still empty after rejection and unlink.
    #expect(try f.entries().isEmpty)
}

@Test func archiveRejectsExistingMetadataChangeDuringCallerValidation() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let original = AtomicSafetyValue(title: "Original", revision: 1)
    let update = AtomicSafetyValue(title: "Reviewed", revision: 2)
    try archive.save(original)
    let fd = try openAtomicFixture(f.file)
    defer { Darwin.close(fd) }
    try setAtomicFixtureMode(fd, mode_t(0o600))
    let before = try atomicFixtureStat(fd)
    let bytes = try Data(contentsOf: f.file)
    var changed = false
    var published = original

    #expect(throws: StudioStorage.Conflict.self) {
        try archive.compareAndSave(update) {
            changed = true
            try setAtomicFixtureMode(fd, mode_t(0o400))
        }
        published = update
    }
    #expect(changed && published == original)
    let currentFD = try openAtomicFixture(f.file)
    defer { Darwin.close(currentFD) }
    let after = try atomicFixtureStat(currentFD)
    #expect(after.st_dev == before.st_dev && after.st_ino == before.st_ino)
    #expect((after.st_mode & mode_t(0o777)) == mode_t(0o400))
    #expect(try Data(contentsOf: f.file) == bytes)
    #expect(try f.entries() == ["plan.json"])

    // The rejected attempt did not adopt its proposed bytes as the baseline.
    try archive.compareAndSave(update)
    #expect(try f.readValue() == update)
    #expect(try atomicFixtureSecurity(f.file).mode == mode_t(0o400))
}

@Test func archiveRejectsCandidateMetadataChangeDuringCallerValidation() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let original = AtomicSafetyValue(title: "Original", revision: 1)
    let update = AtomicSafetyValue(title: "Reviewed", revision: 2)
    try archive.save(original)
    let bytes = try Data(contentsOf: f.file)
    let security = try atomicFixtureSecurity(f.file)
    var changed = false
    #expect(throws: CameraError.self) {
        try archive.compareAndSave(update) {
            let candidateFD = try openAtomicFixture(f.candidate())
            defer { Darwin.close(candidateFD) }
            try setAtomicFixtureMode(candidateFD, mode_t(0o644))
            changed = true
        }
    }
    #expect(changed)
    #expect(try Data(contentsOf: f.file) == bytes)
    #expect(try atomicFixtureSecurity(f.file) == security)
    #expect(try f.entries() == ["plan.json"])
    try archive.compareAndSave(update)
    #expect(try f.readValue() == update)
}

@Test func archiveLegacySaveDoesNotClobberLateCreatedFile() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let proposed = AtomicSafetyValue(title: "Proposed", revision: 1)
    let foreign = Data("another writer's file".utf8)
    var reachedInstall = false
    #expect(throws: StudioStorage.Conflict.self) {
        try archive.saveForTesting(proposed) { stage in
            if stage == .willInstall {
                reachedInstall = true
                #expect(!FileManager.default.fileExists(atPath: f.file.path))
                try foreign.write(to: f.file, options: .withoutOverwriting)
            }
        }
    }
    #expect(reachedInstall)
    #expect(try Data(contentsOf: f.file) == foreign)
    #expect(try f.entries() == ["plan.json"])
    try FileManager.default.removeItem(at: f.file) // The fixture's competing file only.
    try archive.save(proposed)
    #expect(try f.readValue() == proposed)
}

@Test func archiveLegacySaveDoesNotClobberLateSymlink() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let other = f.root.appendingPathComponent("unrelated.txt")
    let evidence = Data("unrelated evidence".utf8)
    try evidence.write(to: other)
    var reachedInstall = false
    #expect(throws: StudioStorage.Conflict.self) {
        try archive.saveForTesting(AtomicSafetyValue(title: "Proposed", revision: 1)) { stage in
            if stage == .willInstall {
                reachedInstall = true
                try FileManager.default.createSymbolicLink(at: f.file, withDestinationURL: other)
            }
        }
    }
    #expect(reachedInstall)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.file.path) == other.path)
    #expect(try Data(contentsOf: other) == evidence)
    #expect(try f.entries() == ["plan.json", "unrelated.txt"])
}

@Test func archiveAtomicCreateNeverClobbersAFileCreatedAfterValidation() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    #expect(try archive.load(AtomicSafetyValue.self) == nil)
    let previous = AtomicSafetyValue(title: "Previous in-memory plan", revision: 1)
    let proposed = AtomicSafetyValue(title: "Reviewed proposal", revision: 2)
    let foreign = Data("another writer's file".utf8)
    var published = previous
    var reachedFinalCheck = false, sawCandidate = false

    #expect(throws: StudioStorage.Conflict.self) {
        try archive.compareAndSaveForTesting(proposed) {
            // The first expected-byte check, staging, verification, and final
            // expected-absence check have already run inside the coordinator.
            reachedFinalCheck = true
            #expect(!FileManager.default.fileExists(atPath: f.file.path))
            sawCandidate = try f.entries().contains { $0.hasPrefix(".") && $0.hasSuffix(".tmp") }
            try foreign.write(to: f.file, options: .withoutOverwriting)
        }
        published = proposed // A caller publishes only after a successful return.
    }
    #expect(reachedFinalCheck && sawCandidate)
    #expect(published == previous)
    #expect(try Data(contentsOf: f.file) == foreign)
    #expect(try f.entries() == ["plan.json"]) // No staged proposal survives.

    // The failed compare-and-save did not adopt the candidate as its baseline.
    // The fixture owns this exact file and removes it only after preserving the
    // preceding assertions about the simulated competing writer's bytes.
    try FileManager.default.removeItem(at: f.file)
    try archive.compareAndSave(proposed)
    #expect(try f.readValue() == proposed)
    #expect(try f.entries() == ["plan.json"])
}

@Test func archiveAtomicCreateDoesNotReplaceLateSymlink() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let other = f.root.appendingPathComponent("unrelated.txt")
    let evidence = Data("unrelated evidence".utf8)
    try evidence.write(to: other)
    let proposed = AtomicSafetyValue(title: "Reviewed proposal", revision: 1)
    var reachedFinalCheck = false

    #expect(throws: StudioStorage.Conflict.self) {
        try archive.compareAndSaveForTesting(proposed) {
            reachedFinalCheck = true
            try FileManager.default.createSymbolicLink(at: f.file, withDestinationURL: other)
        }
    }
    #expect(reachedFinalCheck)
    #expect(try Data(contentsOf: other) == evidence)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.file.path) == other.path)
    #expect(try f.entries() == ["plan.json", "unrelated.txt"])
}

@Test func archiveAtomicCreateReplaceAndCooperativeConflictsStillWork() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let first = StudioStorage.ArchiveFile(f.file)
    let one = AtomicSafetyValue(title: "New", revision: 1)
    let two = AtomicSafetyValue(title: "Updated", revision: 2)
    let three = AtomicSafetyValue(title: "Newer update", revision: 3)
    try first.compareAndSave(one)
    #expect(try f.readValue() == one)
    try first.compareAndSave(two)
    #expect(try f.readValue() == two)

    let peer = StudioStorage.ArchiveFile(f.file)
    #expect(try peer.load(AtomicSafetyValue.self) == two)
    try first.compareAndSave(three)
    let latest = try Data(contentsOf: f.file)
    #expect(throws: StudioStorage.Conflict.self) { try peer.compareAndSave(one) }
    #expect(try Data(contentsOf: f.file) == latest)
    #expect(try f.readValue() == three)
    #expect(try f.entries() == ["plan.json"])
}

@Test func archiveExistingFileRechecksAfterCallerValidation() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let initial = AtomicSafetyValue(title: "Original", revision: 1)
    let candidate = AtomicSafetyValue(title: "Candidate", revision: 2)
    try archive.compareAndSave(initial)
    let external = Data("external change before final check".utf8)
    var callerValidationRan = false
    var published = initial

    // Keep the existing trailing-closure API: this callback runs before the
    // final expected-byte check, not in the test-only post-check seam.
    #expect(throws: StudioStorage.Conflict.self) {
        try archive.compareAndSave(candidate) {
            callerValidationRan = true
            try external.write(to: f.file)
        }
        published = candidate
    }
    #expect(callerValidationRan && published == initial)
    #expect(try Data(contentsOf: f.file) == external)
    #expect(try f.entries() == ["plan.json"])
}

@Test func archiveNonAtomicSaveCallersKeepTheirExistingBehavior() throws {
    let f = try AtomicSafetyFixture()
    defer { f.clean() }
    let first = AtomicSafetyValue(title: "First", revision: 1)
    let second = AtomicSafetyValue(title: "Second", revision: 2)
    let third = AtomicSafetyValue(title: "Third", revision: 3)

    try StudioStorage.save(first, at: f.file)
    #expect(try f.readValue() == first)
    try StudioStorage.save(second, at: f.file)
    #expect(try f.readValue() == second)
    let archive = StudioStorage.ArchiveFile(f.file)
    #expect(try archive.load(AtomicSafetyValue.self) == second)
    try archive.save(third)
    #expect(try f.readValue() == third)
    #expect(try f.entries() == ["plan.json"])
}
