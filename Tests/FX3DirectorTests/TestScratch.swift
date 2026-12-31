import Darwin
import Foundation

/// Test fixtures keep their usual Foundation parent unless a private parent is
/// explicitly supplied. Never fall back if the supplied parent is unsafe.
enum TestScratch {
    enum InvalidParent: Error, Equatable {
        case notAbsolute
        case notCanonical
        case notPrivateDirectory
    }

    static var parent: URL {
        do {
            return try directory(configured: ProcessInfo.processInfo.environment["FX3_TEST_TMPDIR"])
        } catch {
            fatalError("FX3_TEST_TMPDIR must name an existing canonical absolute directory owned by the effective user with mode 0700: \(error)")
        }
    }

    static func directory(configured path: String?) throws -> URL {
        guard let path else { return FileManager.default.temporaryDirectory }
        guard path.hasPrefix("/") else { throw InvalidParent.notAbsolute }

        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        let canonical = resolved.withUnsafeMutableBufferPointer { realpath(path, $0.baseAddress!) != nil }
        guard canonical, String(cString: resolved) == path else { throw InvalidParent.notCanonical }

        var info = stat()
        guard lstat(path, &info) == 0, isPrivateDirectory(info) else { throw InvalidParent.notPrivateDirectory }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func isPrivateDirectory(_ info: stat) -> Bool {
        (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
            && (info.st_mode & mode_t(0o7777)) == 0o700 && info.st_uid == geteuid()
    }
}
