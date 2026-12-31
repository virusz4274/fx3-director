import Darwin
import Darwin.sys.acl
import Foundation
import Testing
@testable import FX3Director

/// Shared with the journal integration tests. Only use on new, private test
/// fixtures: these functions deliberately assign an ACL to the supplied fd.
/// The random UUID avoids account or directory-service lookups.
enum JournalACLTestFixture {
    static func setDeny(fd: Int32) throws -> Bool {
        try set(fd: fd, rule: "deny:read")
    }

    static func setInheritableGrant(fd: Int32) throws -> Bool {
        try set(fd: fd, rule: "allow,file_inherit,only_inherit:read")
    }

    private static func set(fd: Int32, rule: String) throws -> Bool {
        let text = "!#acl 1\nuser:\(UUID().uuidString):::\(rule)\n"
        guard let acl = text.withCString({ acl_from_text($0) }) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = acl_free(UnsafeMutableRawPointer(acl)) }
        if acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0 { return true }
        let code = errno
        if code == ENOTSUP || code == EOPNOTSUPP { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

/// Each test owns a newly-created temporary root and never touches app data,
/// registrations, settings, equipment, or real recordings.
private struct JournalMetadataFixture {
    let root: URL
    let directoryFD: Int32

    init() throws {
        let root = TestScratch.parent
            .appendingPathComponent("JournalMetadata-\(UUID().uuidString)", isDirectory: true)
        guard root.path.withCString({ Darwin.mkdir($0, mode_t(0o700)) }) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fd = root.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: root)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        self.root = root
        directoryFD = fd
    }

    func createFile(_ name: String = "journal") throws -> Int32 {
        let fd = name.withCString {
            Darwin.openat(directoryFD, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return fd
    }

    func clean() {
        Darwin.close(directoryFD)
        try? FileManager.default.removeItem(at: root)
    }
}

private func expectJournalACLRejection(_ fd: Int32) throws {
    do {
        _ = try JournalFileSecurity.inspect(fd: fd)
        Issue.record("An ACL-bearing fixture was accepted")
    } catch JournalFileSecurity.Failure.accessControlList {
        // The ACL itself, rather than a different setup failure, was rejected.
    }
}

@Test func journalSecurityReadsPrivateFactsAndDetectsModeChanges() throws {
    let fixture = try JournalMetadataFixture()
    defer { fixture.clean() }
    let fd = try fixture.createFile()
    defer { Darwin.close(fd) }
    guard fchmod(fd, mode_t(0o600)) == 0 else { throw POSIXError(.EIO) }

    let original = try JournalFileSecurity.inspect(fd: fd)
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw POSIXError(.EIO) }
    #expect(original.owner == geteuid() && original.owner == info.st_uid)
    #expect(original.group == info.st_gid && original.mode == mode_t(0o600))
    #expect(original.flags == 0 && original.flags == info.st_flags)

    guard fchmod(fd, mode_t(0o400)) == 0 else { throw POSIXError(.EIO) }
    let changed = try JournalFileSecurity.inspect(fd: fd)
    #expect(changed.mode == mode_t(0o400) && changed != original)
    #expect(fcntl(fd, F_GETFD) >= 0) // Inspect borrows, rather than closes, the fd.
}

@Test func journalSecurityRejectsInvalidAndNonRegularDescriptors() throws {
    let fixture = try JournalMetadataFixture()
    defer { fixture.clean() }
    #expect(throws: (any Error).self) { try JournalFileSecurity.inspect(fd: -1) }
    #expect(throws: (any Error).self) { try JournalFileSecurity.inspect(fd: fixture.directoryFD) }
}

@Test func journalSecurityRejectsExistingDenyACLWithoutChangingBytes() throws {
    let fixture = try JournalMetadataFixture()
    defer { fixture.clean() }
    let fd = try fixture.createFile()
    defer { Darwin.close(fd) }
    let bytes = Data("existing journal".utf8)
    let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    guard written == bytes.count else { throw POSIXError(.EIO) }
    _ = try JournalFileSecurity.inspect(fd: fd) // Positive control on the same inode.
    guard try JournalACLTestFixture.setDeny(fd: fd) else { return } // No ACL support.

    try expectJournalACLRejection(fd)
    var observed = [UInt8](repeating: 0, count: bytes.count)
    let count = observed.withUnsafeMutableBytes { Darwin.pread(fd, $0.baseAddress, $0.count, 0) }
    #expect(count == bytes.count && Data(observed) == bytes)
}

@Test func journalSecurityRejectsInheritedGrantBeforeAnyBytesAreWritten() throws {
    let fixture = try JournalMetadataFixture()
    defer { fixture.clean() }
    guard try JournalACLTestFixture.setInheritableGrant(fd: fixture.directoryFD) else { return }
    let fd = try fixture.createFile("candidate")
    defer { Darwin.close(fd) }

    var info = stat()
    guard fstat(fd, &info) == 0 else { throw POSIXError(.EIO) }
    #expect((info.st_mode & mode_t(0o077)) == 0 && info.st_size == 0)
    try expectJournalACLRejection(fd)
    guard fstat(fd, &info) == 0 else { throw POSIXError(.EIO) }
    #expect(info.st_size == 0)
}

@Test func journalSecurityRejectsSpecialModeAndUnhandledFlags() throws {
    let fixture = try JournalMetadataFixture()
    defer { fixture.clean() }
    let fd = try fixture.createFile()
    defer { Darwin.close(fd) }
    _ = try JournalFileSecurity.inspect(fd: fd)

    guard fchmod(fd, mode_t(0o4600)) == 0 else { throw POSIXError(.EIO) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw POSIXError(.EIO) }
    if (info.st_mode & mode_t(S_ISUID)) != 0 {
        do {
            _ = try JournalFileSecurity.inspect(fd: fd)
            Issue.record("A fixture with a special mode bit was accepted")
        } catch JournalFileSecurity.Failure.specialMode { }
    }
    guard fchmod(fd, mode_t(0o600)) == 0 else { throw POSIXError(.EIO) }

    if fchflags(fd, UInt32(UF_NODUMP)) != 0 {
        let code = errno
        if code == ENOTSUP || code == EOPNOTSUPP { return }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    defer { _ = fchflags(fd, 0) } // This is the test's newly-created file only.
    guard fstat(fd, &info) == 0 else { throw POSIXError(.EIO) }
    if (info.st_flags & UInt32(UF_NODUMP)) != 0 {
        do {
            _ = try JournalFileSecurity.inspect(fd: fd)
            Issue.record("A fixture with an unhandled inode flag was accepted")
        } catch JournalFileSecurity.Failure.fileFlags { }
    }
}
