import Darwin
import Foundation
import Testing
@testable import FX3Director

private struct UncertainArchiveValue: Codable, Equatable {
    let title: String
    let revision: Int
}

/// Only synthetic files inside a unique private TestScratch fixture are used.
private struct UncertainArchiveFixture {
    let root: URL
    let sentinelBytes = Data("unrelated fixture evidence".utf8)

    var folder: URL { root.appendingPathComponent("archive", isDirectory: true) }
    var moved: URL { root.appendingPathComponent("archive-moved", isDirectory: true) }
    var file: URL { folder.appendingPathComponent("plan.json") }
    var captured: URL { root.appendingPathComponent("captured-candidate.json") }
    var sentinel: URL { root.appendingPathComponent("unrelated.txt") }

    init() throws {
        root = TestScratch.parent
            .appendingPathComponent("ArchiveUncertainSafety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try sentinelBytes.write(to: sentinel, options: .withoutOverwriting)
    }

    func entries(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    func candidate() throws -> URL {
        let names = try entries(in: folder).filter { $0.hasPrefix(".") && $0.hasSuffix(".tmp") }
        #expect(names.count == 1)
        return folder.appendingPathComponent(try #require(names.first))
    }

    func value(at url: URL) throws -> UncertainArchiveValue {
        try JSONDecoder().decode(UncertainArchiveValue.self, from: Data(contentsOf: url))
    }

    func expectSentinelUnchanged() throws {
        #expect(try Data(contentsOf: sentinel) == sentinelBytes)
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

private enum UncertainArchiveHookError: Error { case injected }

private func uncertainArchiveStat(_ url: URL) throws -> stat {
    var info = stat()
    guard url.path.withCString({ Darwin.lstat($0, &info) }) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return info
}

private func uncertainArchiveSecurity(_ url: URL) throws -> JournalFileSecurity.Facts {
    let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { Darwin.close(fd) }
    return try JournalFileSecurity.inspect(fd: fd)
}

private func expectPrivateUncertainCandidate(_ url: URL) throws {
    let info = try uncertainArchiveStat(url)
    let security = try uncertainArchiveSecurity(url)
    #expect((info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG))
    #expect(security.owner == geteuid())
    #expect((security.mode & mode_t(0o177)) == 0)
    #expect((security.mode & mode_t(0o400)) != 0)
}

private func setUncertainFixtureMode(_ url: URL, _ mode: mode_t) throws {
    guard url.path.withCString({ Darwin.chmod($0, mode) }) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// Change bytes on the same known regular inode, without following a symlink.
private func overwriteUncertainFixture(_ url: URL, with bytes: Data) throws {
    let fd = url.path.withCString { Darwin.open($0, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
        throw POSIXError(.EINVAL)
    }
    guard ftruncate(fd, 0) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    try bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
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

private func expectUncertainArchiveQuarantine(_ archive: StudioStorage.ArchiveFile,
                                               retry: UncertainArchiveValue) {
    // Even loading again cannot silently authorize further writes by this instance.
    #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) {
        _ = try archive.load(UncertainArchiveValue.self)
    }
    #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) { try archive.save(retry) }
    #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) { try archive.compareAndSave(retry) }
}

@Test func archiveVerifiedCreateAndReplacementStillSucceed() throws {
    let f = try UncertainArchiveFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let first = UncertainArchiveValue(title: "Created", revision: 1)
    let second = UncertainArchiveValue(title: "Replaced", revision: 2)
    let third = UncertainArchiveValue(title: "Compared", revision: 3)
    let expected: [StudioStorage.ArchiveFile.WriteStage] = [
        .openedCandidate, .willWriteCandidate, .willInstall, .didInstall, .didCoordinate
    ]
    var createStages: [StudioStorage.ArchiveFile.WriteStage] = []
    var replaceStages: [StudioStorage.ArchiveFile.WriteStage] = []

    try archive.saveForTesting(first) { createStages.append($0) }
    #expect(createStages == expected)
    #expect(try f.value(at: f.file) == first)
    #expect(try f.entries(in: f.folder) == ["plan.json"])
    try archive.saveForTesting(second) { replaceStages.append($0) }
    #expect(replaceStages == expected)
    #expect(try f.value(at: f.file) == second)
    try archive.compareAndSave(third)
    #expect(try f.value(at: f.file) == third)
    #expect(try f.entries(in: f.folder) == ["plan.json"])
    try f.expectSentinelUnchanged()
}

@Test func archiveReportsRegularCandidateSubstitutionAfterInstall() throws {
    // Include a distinct inode with identical bytes and security: comparing
    // contents and permissions alone must not authorize the installed file.
    for replacement in [false, true] {
        for identicalBytes in [false, true] {
            let f = try UncertainArchiveFixture()
            defer { f.clean() }
            let archive = StudioStorage.ArchiveFile(f.file)
            let original = UncertainArchiveValue(title: "Original", revision: 1)
            let proposed = UncertainArchiveValue(title: "Proposed", revision: 2)
            let foreign = UncertainArchiveValue(title: "Another writer", revision: 3)
            if replacement { try archive.save(original) }
            var substituted: URL?
            var reachedInstall = false

            #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) {
                try archive.saveForTesting(proposed) { stage in
                    if stage == .willInstall {
                        let candidate = try f.candidate()
                        substituted = candidate
                        try FileManager.default.moveItem(at: candidate, to: f.captured)
                        try FileManager.default.copyItem(at: f.captured, to: candidate)
                        if !identicalBytes {
                            try overwriteUncertainFixture(candidate, with: JSONEncoder().encode(foreign))
                        }
                        let held = try uncertainArchiveStat(f.captured)
                        let impostor = try uncertainArchiveStat(candidate)
                        #expect(held.st_dev != impostor.st_dev || held.st_ino != impostor.st_ino)
                        #expect(try uncertainArchiveSecurity(f.captured) == uncertainArchiveSecurity(candidate))
                        if identicalBytes {
                            #expect(try Data(contentsOf: f.captured) == Data(contentsOf: candidate))
                        }
                    }
                    if stage == .didInstall { reachedInstall = true }
                }
            }

            #expect(reachedInstall)
            let candidate = try #require(substituted)
            let installed = identicalBytes ? proposed : foreign
            #expect(try f.value(at: f.file) == installed)
            #expect(try f.value(at: f.captured) == proposed)
            try expectPrivateUncertainCandidate(f.captured)
            if !replacement {
                // linkat left the substituted source entry. Cleanup must not
                // knowingly unlink this different inode.
                #expect(try f.value(at: candidate) == installed)
            }
            expectUncertainArchiveQuarantine(archive, retry: proposed)
            #expect(try f.value(at: f.file) == installed)
            if !replacement { #expect(try f.value(at: candidate) == installed) }
            try f.expectSentinelUnchanged()
        }
    }
}

@Test func archiveReportsSymlinkCandidateSubstitutionAfterRename() throws {
    let f = try UncertainArchiveFixture()
    defer { f.clean() }
    let archive = StudioStorage.ArchiveFile(f.file)
    let original = UncertainArchiveValue(title: "Original", revision: 1)
    let proposed = UncertainArchiveValue(title: "Proposed", revision: 2)
    try archive.save(original)
    var reachedInstall = false

    #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) {
        try archive.saveForTesting(proposed) { stage in
            if stage == .willInstall {
                let candidate = try f.candidate()
                try FileManager.default.moveItem(at: candidate, to: f.captured)
                try FileManager.default.createSymbolicLink(at: candidate, withDestinationURL: f.sentinel)
            }
            if stage == .didInstall { reachedInstall = true }
        }
    }
    #expect(reachedInstall)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.file.path) == f.sentinel.path)
    #expect(try f.value(at: f.captured) == proposed)
    expectUncertainArchiveQuarantine(archive, retry: proposed)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.file.path) == f.sentinel.path)
    try f.expectSentinelUnchanged()
}

@Test func archiveRetainsPrivateCreateCandidateWhenInstalledEntryDisappears() throws {
    for replacement in [false, true] {
        for insertForeign in [false, true] {
            let f = try UncertainArchiveFixture()
            defer { f.clean() }
            let archive = StudioStorage.ArchiveFile(f.file)
            let original = UncertainArchiveValue(title: "Original", revision: 1)
            let proposed = UncertainArchiveValue(title: "Proposed", revision: 2)
            let foreign = UncertainArchiveValue(title: "Foreign destination", revision: 3)
            if replacement { try archive.save(original) }
            var candidate: URL?
            var reachedInstall = false

            #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) {
                try archive.saveForTesting(proposed) { stage in
                    if stage == .willInstall { candidate = try f.candidate() }
                    if stage == .didInstall {
                        reachedInstall = true
                        #expect(try f.value(at: f.file) == proposed)
                        try FileManager.default.removeItem(at: f.file)
                        if insertForeign {
                            try JSONEncoder().encode(foreign).write(to: f.file, options: .withoutOverwriting)
                        }
                    }
                }
            }
            #expect(reachedInstall)
            let staged = try #require(candidate)
            if !replacement {
                // A create used linkat, so the private source is still
                // available even when its newly installed name disappears.
                #expect(try f.value(at: staged) == proposed)
                try expectPrivateUncertainCandidate(staged)
            }
            if insertForeign {
                #expect(try f.value(at: f.file) == foreign)
            } else {
                #expect(!FileManager.default.fileExists(atPath: f.file.path))
            }
            expectUncertainArchiveQuarantine(archive, retry: proposed)
            if !replacement { #expect(try f.value(at: staged) == proposed) }
            if insertForeign { #expect(try f.value(at: f.file) == foreign) }
            try f.expectSentinelUnchanged()
        }
    }
}

@Test func archiveReportsFolderMovedAfterInstallWithoutTouchingReplacement() throws {
    for replacement in [false, true] {
        let f = try UncertainArchiveFixture()
        defer { f.clean() }
        let archive = StudioStorage.ArchiveFile(f.file)
        let original = UncertainArchiveValue(title: "Original", revision: 1)
        let proposed = UncertainArchiveValue(title: "Proposed", revision: 2)
        let foreign = UncertainArchiveValue(title: "Replacement folder", revision: 3)
        if replacement { try archive.save(original) }
        var candidateName: String?
        var reachedInstall = false

        #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) {
            try archive.saveForTesting(proposed) { stage in
                if stage == .willInstall { candidateName = try f.candidate().lastPathComponent }
                if stage == .didInstall {
                    reachedInstall = true
                    try FileManager.default.moveItem(at: f.folder, to: f.moved)
                    try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                    try JSONEncoder().encode(foreign).write(to: f.file, options: .withoutOverwriting)
                }
            }
        }
        #expect(reachedInstall)
        let installedInMovedFolder = f.moved.appendingPathComponent("plan.json")
        #expect(try f.value(at: installedInMovedFolder) == proposed)
        #expect(try f.value(at: f.file) == foreign)
        if !replacement {
            let retained = f.moved.appendingPathComponent(try #require(candidateName))
            #expect(try f.value(at: retained) == proposed)
            try expectPrivateUncertainCandidate(retained)
        }
        expectUncertainArchiveQuarantine(archive, retry: proposed)
        #expect(try f.value(at: installedInMovedFolder) == proposed)
        #expect(try f.value(at: f.file) == foreign)
        try f.expectSentinelUnchanged()
    }
}

@Test func archiveReportsPostInstallChangesOnTheSameInode() throws {
    for replacement in [false, true] {
        for changeMode in [false, true] {
            let f = try UncertainArchiveFixture()
            defer { f.clean() }
            let archive = StudioStorage.ArchiveFile(f.file)
            let original = UncertainArchiveValue(title: "Original", revision: 1)
            let proposed = UncertainArchiveValue(title: "Proposed", revision: 2)
            let foreign = UncertainArchiveValue(title: "Changed in place", revision: 3)
            if replacement { try archive.save(original) }
            var reachedInstall = false
            var changedMode: mode_t?

            #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) {
                try archive.saveForTesting(proposed) { stage in
                    if stage == .didInstall {
                        reachedInstall = true
                        let before = try uncertainArchiveStat(f.file)
                        let security = try uncertainArchiveSecurity(f.file)
                        if changeMode {
                            let mode: mode_t = (security.mode & mode_t(0o200)) != 0 ? 0o400 : 0o600
                            try setUncertainFixtureMode(f.file, mode)
                            changedMode = mode
                        } else {
                            try overwriteUncertainFixture(f.file, with: JSONEncoder().encode(foreign))
                            #expect(try uncertainArchiveSecurity(f.file) == security)
                        }
                        let after = try uncertainArchiveStat(f.file)
                        #expect(before.st_dev == after.st_dev && before.st_ino == after.st_ino)
                    }
                }
            }
            #expect(reachedInstall)
            #expect(try f.value(at: f.file) == (changeMode ? proposed : foreign))
            if changeMode {
                let mode = try #require(changedMode)
                #expect(try uncertainArchiveSecurity(f.file).mode == mode)
            }
            expectUncertainArchiveQuarantine(archive, retry: proposed)
            #expect(try f.value(at: f.file) == (changeMode ? proposed : foreign))
            try f.expectSentinelUnchanged()
        }
    }
}

@Test func archiveReportsThrownPostInstallAndCoordinatorHooksAsUncertain() throws {
    let failureStages: [StudioStorage.ArchiveFile.WriteStage] = [.didInstall, .didCoordinate]
    for replacement in [false, true] {
        for failureStage in failureStages {
            let f = try UncertainArchiveFixture()
            defer { f.clean() }
            let archive = StudioStorage.ArchiveFile(f.file)
            let original = UncertainArchiveValue(title: "Original", revision: 1)
            let proposed = UncertainArchiveValue(title: "Proposed", revision: 2)
            if replacement { try archive.save(original) }
            var candidate: URL?
            var reachedFailure = false

            #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) {
                try archive.saveForTesting(proposed) { stage in
                    if stage == .willInstall { candidate = try f.candidate() }
                    if stage == failureStage {
                        reachedFailure = true
                        throw UncertainArchiveHookError.injected
                    }
                }
            }
            #expect(reachedFailure)
            #expect(try f.value(at: f.file) == proposed)
            if !replacement {
                let retained = try #require(candidate)
                #expect(try f.value(at: retained) == proposed)
                try expectPrivateUncertainCandidate(retained)
            }
            expectUncertainArchiveQuarantine(archive, retry: proposed)
            #expect(try f.value(at: f.file) == proposed)
            try f.expectSentinelUnchanged()
        }
    }
}

@Test(.enabled(if: geteuid() != 0))
func archiveReportsPreInstallCandidateCleanupFailure() throws {
    let f = try UncertainArchiveFixture()
    defer {
        // Restore only this unique fixture, including on an assertion/throw.
        try? setUncertainFixtureMode(f.folder, 0o700)
        f.clean()
    }
    let archive = StudioStorage.ArchiveFile(f.file)
    let proposed = UncertainArchiveValue(title: "Unsaved private proposal", revision: 1)
    var candidate: URL?
    var reachedInstall = false
    var cleanupFailure: StudioStorage.ArchiveFile.CandidateCleanupFailed?

    do {
        try archive.saveForTesting(proposed) { stage in
            if stage == .willInstall {
                let staged = try f.candidate()
                candidate = staged
                #expect(try f.value(at: staged) == proposed)
                reachedInstall = true
                try setUncertainFixtureMode(f.folder, 0o500)
                throw UncertainArchiveHookError.injected
            }
        }
        Issue.record("An injected pre-install error unexpectedly succeeded")
    } catch let error as StudioStorage.ArchiveFile.CandidateCleanupFailed {
        cleanupFailure = error
    } catch {
        Issue.record("Expected candidate cleanup guidance, got \(error)")
    }
    try setUncertainFixtureMode(f.folder, 0o700)
    #expect(reachedInstall)
    let failure = try #require(cleanupFailure)
    let guidance = try #require(failure.errorDescription)
    #expect(guidance.contains(f.file.lastPathComponent))
    #expect(guidance.contains("temporary file"))
    #expect(guidance.contains("may contain unsaved data"))
    let retained = try #require(candidate)
    #expect(try f.value(at: retained) == proposed)
    try expectPrivateUncertainCandidate(retained)
    #expect(!FileManager.default.fileExists(atPath: f.file.path))
    try f.expectSentinelUnchanged()
}

@Test(.enabled(if: geteuid() != 0))
func archiveReportsPostInstallCandidateCleanupFailureAsUncertain() throws {
    let f = try UncertainArchiveFixture()
    defer {
        try? setUncertainFixtureMode(f.folder, 0o700)
        f.clean()
    }
    let archive = StudioStorage.ArchiveFile(f.file)
    let proposed = UncertainArchiveValue(title: "Installed private proposal", revision: 1)
    var candidate: URL?
    var reachedCoordinate = false

    #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) {
        try archive.saveForTesting(proposed) { stage in
            if stage == .willInstall { candidate = try f.candidate() }
            if stage == .didCoordinate {
                reachedCoordinate = true
                try setUncertainFixtureMode(f.folder, 0o500)
            }
        }
    }
    try setUncertainFixtureMode(f.folder, 0o700)
    #expect(reachedCoordinate)
    let retained = try #require(candidate)
    #expect(try f.value(at: f.file) == proposed)
    #expect(try f.value(at: retained) == proposed)
    try expectPrivateUncertainCandidate(retained)
    expectUncertainArchiveQuarantine(archive, retry: proposed)
    #expect(try f.value(at: f.file) == proposed)
    #expect(try f.value(at: retained) == proposed)
    try f.expectSentinelUnchanged()
}
