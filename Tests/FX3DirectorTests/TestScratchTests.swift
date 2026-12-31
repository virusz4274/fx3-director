import Darwin
import Foundation
import Testing

@Test func testScratchDefaultsAndValidatesExplicitParent() throws {
    #expect(try TestScratch.directory(configured: nil) == FileManager.default.temporaryDirectory)
    let configured = try TestScratch.directory(configured: ProcessInfo.processInfo.environment["FX3_TEST_TMPDIR"])
    #expect(TestScratch.parent == configured)

    // Canonicalize Foundation's default too: /var can be a symlink on macOS.
    let base = TestScratch.parent.resolvingSymlinksInPath().standardizedFileURL
    let root = base.appendingPathComponent("ScratchParent-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)

    #expect(try TestScratch.directory(configured: root.path) == root)
    #expect(throws: TestScratch.InvalidParent.notAbsolute) { try TestScratch.directory(configured: "") }
    #expect(throws: TestScratch.InvalidParent.notAbsolute) { try TestScratch.directory(configured: "relative") }
    #expect(throws: TestScratch.InvalidParent.notCanonical) { try TestScratch.directory(configured: root.path + "/.") }
    #expect(throws: TestScratch.InvalidParent.notCanonical) { try TestScratch.directory(configured: root.path + "/missing") }

    let child = root.appendingPathComponent("child", isDirectory: true)
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    #expect(throws: TestScratch.InvalidParent.notCanonical) { try TestScratch.directory(configured: alias.path) }
    #expect(throws: TestScratch.InvalidParent.notCanonical) { try TestScratch.directory(configured: alias.path + "/child") }

    let file = root.appendingPathComponent("file")
    try Data().write(to: file)
    #expect(throws: TestScratch.InvalidParent.notPrivateDirectory) { try TestScratch.directory(configured: file.path) }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: child.path)
    #expect(throws: TestScratch.InvalidParent.notPrivateDirectory) { try TestScratch.directory(configured: child.path) }

    var info = stat()
    try #require(lstat(root.path, &info) == 0)
    #expect(TestScratch.isPrivateDirectory(info))
    var specialMode = info
    specialMode.st_mode |= mode_t(S_ISUID)
    #expect(!TestScratch.isPrivateDirectory(specialMode))
    info.st_uid = geteuid() == 0 ? 1 : 0 // Synthetic mismatch; never change a fixture's owner.
    #expect(!TestScratch.isPrivateDirectory(info))
}
