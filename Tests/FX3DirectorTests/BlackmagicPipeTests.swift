import Darwin
import Foundation
import Testing
@testable import FX3Director

/// A fresh private home for each helper process. Only known, unchanged entries
/// are removed, and only after the child has stopped. Unexpected or replaced
/// entries are left for inspection rather than recursively deleted.
final class BlackmagicTestHome {
    struct Retained: Error, CustomStringConvertible {
        let home: URL
        let reason: String
        var description: String { "\(reason); test home retained at \(home.path)" }
    }

    private struct FixtureFile {
        let descriptor: Int32
        let info: stat
    }

    let home: URL
    let temporaryDirectory: URL
    private let parentFD: Int32, homeFD: Int32, temporaryFD: Int32
    private let homeInfo: stat, temporaryInfo: stat
    private var files: [String: FixtureFile] = [:]

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func matches(_ actual: stat, _ expected: stat) -> Bool {
        actual.st_dev == expected.st_dev && actual.st_ino == expected.st_ino
            && actual.st_mode == expected.st_mode && actual.st_uid == expected.st_uid
    }

    private static func matchesEntry(_ name: String, in directory: Int32, _ expected: stat) -> Bool {
        var actual = stat()
        let status = name.withCString { Darwin.fstatat(directory, $0, &actual, AT_SYMLINK_NOFOLLOW) }
        return status == 0 && matches(actual, expected)
    }

    private static func matchesPath(_ url: URL, _ expected: stat) -> Bool {
        var actual = stat()
        return lstat(url.path, &actual) == 0 && matches(actual, expected)
    }

    private static func privateDirectory(_ info: stat) -> Bool {
        (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
            && (info.st_mode & mode_t(0o7777)) == 0o700 && info.st_uid == geteuid()
    }

    init() throws {
        let parent = TestScratch.parent.resolvingSymlinksInPath().standardizedFileURL
        let parentFD = parent.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard parentFD >= 0 else { throw Self.posixError() }
        var keepParent = false
        defer { if !keepParent { Darwin.close(parentFD) } }

        var template = Array(parent.appendingPathComponent("fx3-phone-test-XXXXXX").path.utf8CString)
        let path = try template.withUnsafeMutableBufferPointer { buffer -> String in
            guard let pointer = buffer.baseAddress, mkdtemp(pointer) != nil else { throw Self.posixError() }
            return String(cString: pointer)
        }
        let home = URL(fileURLWithPath: path, isDirectory: true)
        let homeFD = home.lastPathComponent.withCString {
            Darwin.openat(parentFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard homeFD >= 0 else { throw Self.posixError() }
        var keepHome = false
        defer { if !keepHome { Darwin.close(homeFD) } }
        var homeInfo = stat()
        guard fstat(homeFD, &homeInfo) == 0, Self.privateDirectory(homeInfo),
              Self.matchesEntry(home.lastPathComponent, in: parentFD, homeInfo),
              Self.matchesPath(home, homeInfo) else {
            throw Retained(home: home, reason: "Test home is not the private directory created for this test")
        }

        guard Darwin.mkdirat(homeFD, "tmp", mode_t(0o700)) == 0 else { throw Self.posixError() }
        let temporaryFD = Darwin.openat(homeFD, "tmp", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard temporaryFD >= 0 else { throw Self.posixError() }
        var keepTemporary = false
        defer { if !keepTemporary { Darwin.close(temporaryFD) } }
        var temporaryInfo = stat()
        let temporaryDirectory = home.appendingPathComponent("tmp", isDirectory: true)
        guard fstat(temporaryFD, &temporaryInfo) == 0, Self.privateDirectory(temporaryInfo),
              Self.matchesEntry("tmp", in: homeFD, temporaryInfo),
              Self.matchesPath(temporaryDirectory, temporaryInfo) else {
            throw Retained(home: home, reason: "Test temporary directory changed")
        }

        self.home = home
        self.temporaryDirectory = temporaryDirectory
        self.parentFD = parentFD
        self.homeFD = homeFD
        self.temporaryFD = temporaryFD
        self.homeInfo = homeInfo
        self.temporaryInfo = temporaryInfo
        keepParent = true
        keepHome = true
        keepTemporary = true
    }

    deinit {
        for file in files.values { Darwin.close(file.descriptor) }
        Darwin.close(temporaryFD)
        Darwin.close(homeFD)
        Darwin.close(parentFD)
    }

    func makeFile(_ name: String, contents: Data) throws -> URL {
        guard !name.contains("/"), name != ".", name != "..", name != "tmp", files[name] == nil else {
            throw Retained(home: home, reason: "Invalid fixture file name")
        }
        let fd = name.withCString {
            Darwin.openat(homeFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else { throw Self.posixError() }
        var keepFile = false
        defer { if !keepFile { Darwin.close(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              (info.st_mode & mode_t(0o7777)) == 0o600, info.st_uid == geteuid() else {
            throw Retained(home: home, reason: "Fixture file is not private")
        }
        // Pin the inode until cleanup so a replacement cannot reuse its number.
        files[name] = FixtureFile(descriptor: fd, info: info)
        keepFile = true
        try contents.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw Self.posixError()
                }
                guard count > 0 else { throw POSIXError(.EIO) }
                offset += count
            }
        }
        return home.appendingPathComponent(name)
    }

    private func entries(in directory: Int32) throws -> Set<String> {
        // A fresh descriptor keeps the enumeration anchored to the directory,
        // not to a path that could have been replaced.
        let fd = Darwin.openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        guard let listing = fdopendir(fd) else {
            let error = Self.posixError()
            Darwin.close(fd)
            throw error
        }
        defer { closedir(listing) }
        var result = Set<String>()
        while true {
            errno = 0
            guard let entry = readdir(listing) else {
                if errno != 0 { throw Self.posixError() }
                return result
            }
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingUTF8: $0) }
            }
            guard let name else { throw Retained(home: home, reason: "Unexpected fixture entry") }
            if name != "." && name != ".." { result.insert(name) }
            guard result.count <= 16 else { throw Retained(home: home, reason: "Unexpected fixture entries") }
        }
    }

    private func validate() throws {
        guard Self.matchesEntry(home.lastPathComponent, in: parentFD, homeInfo),
              Self.matchesPath(home, homeInfo),
              Self.matchesEntry("tmp", in: homeFD, temporaryInfo),
              Self.matchesPath(temporaryDirectory, temporaryInfo) else {
            throw Retained(home: home, reason: "Test home or temporary directory was replaced")
        }
        var expected = Set(files.keys)
        expected.insert("tmp")
        guard try entries(in: homeFD) == expected, try entries(in: temporaryFD).isEmpty else {
            throw Retained(home: home, reason: "Unexpected fixture contents")
        }
        for (name, file) in files {
            var openInfo = stat()
            guard fstat(file.descriptor, &openInfo) == 0, Self.matches(openInfo, file.info),
                  Self.matchesEntry(name, in: homeFD, file.info) else {
                throw Retained(home: home, reason: "A fixture file was replaced")
            }
        }
    }

    fileprivate func clean() throws {
        try validate()
        for name in files.keys.sorted() {
            guard let file = files[name], Self.matchesEntry(name, in: homeFD, file.info) else {
                throw Retained(home: home, reason: "A fixture file was replaced")
            }
            guard name.withCString({ Darwin.unlinkat(homeFD, $0, 0) }) == 0 else { throw Self.posixError() }
        }
        guard Self.matchesEntry("tmp", in: homeFD, temporaryInfo),
              Darwin.unlinkat(homeFD, "tmp", AT_REMOVEDIR) == 0 else {
            throw Retained(home: home, reason: "Test temporary directory changed or is not empty")
        }
        guard Self.matchesEntry(home.lastPathComponent, in: parentFD, homeInfo),
              Self.matchesPath(home, homeInfo),
              home.lastPathComponent.withCString({ Darwin.unlinkat(parentFD, $0, AT_REMOVEDIR) }) == 0 else {
            throw Retained(home: home, reason: "Test home changed or is not empty")
        }
    }

    func withPipe(python: URL, script: URL, run: (BlackmagicPipe) async throws -> Void) async throws {
        try validate()
        let isolation = BlackmagicPipe.TestIsolation(home: home, temporaryDirectory: temporaryDirectory)
        let pipe = BlackmagicPipe(python: python, script: script, testIsolation: isolation)
        let result: Result<Void, Error>
        do { try await run(pipe); result = .success(()) }
        catch { result = .failure(error) }
        do { try await pipe.finish() }
        catch { throw Retained(home: home, reason: "Helper did not finish: \(error)") }
        try clean()
        try result.get()
    }
}

/// These small, temporary scripts use only the standard library from the Mac
/// developer tools. They never import a camera helper or open a network socket.
struct BlackmagicPipeTests {
    private func fixture(_ body: String, trackClose: Bool = false,
                         run: (BlackmagicPipe, URL) async throws -> Void) async throws {
        let home = try BlackmagicTestHome()
        let script = try home.makeFile("fixture.py", contents: Data(("import os, sys\n" + body).utf8))
        if trackClose { _ = try home.makeFile("fixture.py.closed", contents: Data()) }
        try await home.withPipe(python: URL(fileURLWithPath: "/usr/bin/python3"), script: script) { pipe in
            try await run(pipe, script)
        }
    }

    @Test func isolatedProcessHandlesMultipleExchangesAndClosesOnEOF() async throws {
        try await fixture(#"""
        assert len(sys.argv) == 1 and sys.flags.isolated and sys.dont_write_bytecode
        assert 'PYTHONPATH' not in os.environ and os.environ.get('NO_PROXY') == '*'
        for line in sys.stdin.buffer:
            sys.stdout.buffer.write(line)
        open(__file__ + '.closed', 'wb').write(b'closed')
        """#, trackClose: true) { pipe, script in
            let small = Data(#"{"action":"frame"}"#.utf8)
            var large = Data(#"{"frame":""#.utf8)
            large.append(Data(repeating: 65, count: 4 * 1024 * 1024 - large.count - 2))
            large.append(contentsOf: #""}"#.utf8)
            let largeRequest = large
            async let first = pipe.exchange(small, timeout: .seconds(10))
            async let second = pipe.exchange(largeRequest, timeout: .seconds(10))
            let (one, two) = try await (first, second)
            #expect(one == small)
            #expect(two == largeRequest)
            try await pipe.finish()
            #expect(try Data(contentsOf: URL(fileURLWithPath: script.path + ".closed")) == Data("closed".utf8))
            await #expect(throws: BlackmagicPipeError.closed) {
                try await pipe.exchange(small, timeout: .seconds(1))
            }
        }
    }

    @Test func testIsolationPassesThePrivateEnvironmentWithoutInheritance() async throws {
        try await fixture(#"""
        import json
        for line in sys.stdin:
            request = json.loads(line)
            assert request['action'] == 'status'
            expected = {
                'PATH': '/usr/bin:/bin', 'LC_ALL': 'en_US.UTF-8',
                'NO_PROXY': '*', 'no_proxy': '*', 'HOME': request['home'],
                'CFFIXED_USER_HOME': request['home'], 'TMPDIR': request['tmp']
            }
            # The macOS /usr/bin/python3 developer-tools launcher and CF can
            # add these after Process receives its explicit environment.
            platform_keys = {'CPATH', 'LIBRARY_PATH', 'MANPATH', 'SDKROOT', '__CF_USER_TEXT_ENCODING'}
            # Return only booleans: a failure must not print any inherited secrets.
            reply = {
                'home': os.environ.get('HOME') == request['home'],
                'cfHome': os.environ.get('CFFIXED_USER_HOME') == request['home'],
                'tmp': os.environ.get('TMPDIR') == request['tmp'],
                'workingDirectory': os.getcwd() == request['home'],
                'expectedValues': all(os.environ.get(k) == v for k, v in expected.items()),
                'noOtherKeys': set(os.environ) <= set(expected) | platform_keys
            }
            sys.stdout.write(json.dumps(reply) + '\n')
            sys.stdout.flush()
        """#) { pipe, script in
            let home = script.deletingLastPathComponent()
            let tmp = home.appendingPathComponent("tmp", isDirectory: true)
            let isolation = BlackmagicPipe.TestIsolation(home: home, temporaryDirectory: tmp)
            #expect(BlackmagicPipe.launchEnvironment(testIsolation: nil) == [
                "PATH": "/usr/bin:/bin", "LC_ALL": "en_US.UTF-8", "NO_PROXY": "*", "no_proxy": "*"
            ])
            #expect(BlackmagicPipe.launchEnvironment(testIsolation: isolation) == [
                "PATH": "/usr/bin:/bin", "LC_ALL": "en_US.UTF-8",
                "NO_PROXY": "*", "no_proxy": "*", "HOME": home.path,
                "CFFIXED_USER_HOME": home.path, "TMPDIR": tmp.path
            ])
            let request = try JSONSerialization.data(withJSONObject: [
                "action": "status", "home": home.path, "tmp": tmp.path
            ])
            let data = try await pipe.exchange(request, timeout: .seconds(10))
            struct Reply: Decodable {
                let home: Bool, cfHome: Bool, tmp: Bool, workingDirectory: Bool, expectedValues: Bool, noOtherKeys: Bool
            }
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            #expect(reply.home && reply.cfHome && reply.tmp && reply.workingDirectory)
            #expect(reply.expectedValues && reply.noOtherKeys)
        }
    }

    @Test func fixtureDoesNotCleanAReplacedTemporaryDirectory() throws {
        let fixture = try BlackmagicTestHome()
        let other = try BlackmagicTestHome()
        let parentFD = fixture.home.deletingLastPathComponent().path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        try #require(parentFD >= 0)
        defer { Darwin.close(parentFD) }
        let rootFD = fixture.home.lastPathComponent.withCString {
            Darwin.openat(parentFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        try #require(rootFD >= 0)
        defer { Darwin.close(rootFD) }
        let temporaryFD = Darwin.openat(rootFD, "tmp", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(temporaryFD >= 0)
        defer { Darwin.close(temporaryFD) }

        var rootInfo = stat(), original = stat(), entry = stat()
        try #require(fstat(rootFD, &rootInfo) == 0 && fstat(temporaryFD, &original) == 0)
        try #require(Darwin.fstatat(rootFD, "tmp", &entry, AT_SYMLINK_NOFOLLOW) == 0)
        try #require(entry.st_dev == original.st_dev && entry.st_ino == original.st_ino)
        try #require(Darwin.unlinkat(rootFD, "tmp", AT_REMOVEDIR) == 0)
        let made = other.home.path.withCString { Darwin.symlinkat($0, rootFD, "tmp") }
        try #require(made == 0)
        var replacement = stat()
        try #require(Darwin.fstatat(rootFD, "tmp", &replacement, AT_SYMLINK_NOFOLLOW) == 0)
        try #require((replacement.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK))

        #expect(throws: BlackmagicTestHome.Retained.self) { try fixture.clean() }
        var after = stat(), otherTemporary = stat()
        try #require(Darwin.fstatat(rootFD, "tmp", &after, AT_SYMLINK_NOFOLLOW) == 0)
        #expect(after.st_dev == replacement.st_dev && after.st_ino == replacement.st_ino)
        #expect(lstat(other.temporaryDirectory.path, &otherTemporary) == 0)

        // Remove only this test's still-identical symlink and original root.
        try #require(after.st_dev == replacement.st_dev && after.st_ino == replacement.st_ino
                     && (after.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK))
        try #require(Darwin.unlinkat(rootFD, "tmp", 0) == 0)
        var rootEntry = stat()
        let rootStatus = fixture.home.lastPathComponent.withCString {
            Darwin.fstatat(parentFD, $0, &rootEntry, AT_SYMLINK_NOFOLLOW)
        }
        try #require(rootStatus == 0 && rootEntry.st_dev == rootInfo.st_dev && rootEntry.st_ino == rootInfo.st_ino
                     && (rootEntry.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR))
        let removed = fixture.home.lastPathComponent.withCString { Darwin.unlinkat(parentFD, $0, AT_REMOVEDIR) }
        try #require(removed == 0)
        try other.clean()
    }

    @Test(arguments: [
        #"sys.stdout.write('{"partial":"private"}')"#,
        #"os.write(1, b'{}\n{}\n')"#,
        #"sys.stdout.write('\n')"#,
        #"sys.stdout.write('x' * (4 * 1024 * 1024 + 1) + '\n')"#
    ])
    func badFrameEndsSession(_ output: String) async throws {
        try await fixture("sys.stdin.readline()\n" + output) { pipe, _ in
            let request = Data("{}".utf8)
            await #expect(throws: BlackmagicPipeError.framing) {
                try await pipe.exchange(request, timeout: .seconds(8))
            }
            await #expect(throws: BlackmagicPipeError.closed) {
                try await pipe.exchange(request, timeout: .seconds(1))
            }
        }
    }

    @Test func timeoutCannotReuseAStaleReply() async throws {
        try await fixture(#"""
        sys.stdin.readline()
        sys.stderr.write("private")
        sys.stdin.readline()
        """#) { pipe, _ in
            let request = Data("{}".utf8)
            await #expect(throws: BlackmagicPipeError.timeout) {
                try await pipe.exchange(request, timeout: .milliseconds(120))
            }
            await #expect(throws: BlackmagicPipeError.closed) {
                try await pipe.exchange(request, timeout: .seconds(1))
            }
        }
    }

    @Test func rejectsEmbeddedCommandsAndHidesLaunchDetails() async throws {
        let invalidHome = try BlackmagicTestHome()
        let invalidPath = invalidHome.home.appendingPathComponent("missing")
        try await invalidHome.withPipe(python: invalidPath, script: invalidPath) { invalid in
            await #expect(throws: BlackmagicPipeError.framing) {
                try await invalid.exchange(Data("{}\n{}".utf8), timeout: .seconds(1))
            }
        }
        let brokenHome = try BlackmagicTestHome()
        let brokenPath = brokenHome.home.appendingPathComponent("missing")
        try await brokenHome.withPipe(python: brokenPath, script: brokenPath) { broken in
            await #expect(throws: BlackmagicPipeError.unavailable) {
                try await broken.exchange(Data("{}".utf8), timeout: .seconds(1))
            }
        }
    }
}
