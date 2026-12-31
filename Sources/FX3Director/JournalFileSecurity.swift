import Darwin
import Darwin.sys.attr
import Foundation

/// A read-only, descriptor-bound check for the owner, group, mode, flags and
/// ACL of a journal inode. Arbitrary extended attributes are not assessed or
/// preserved. The caller owns and keeps `fd` open.
enum JournalFileSecurity {
    struct Facts: Equatable {
        let owner: uid_t
        let group: gid_t
        /// Ordinary permission bits only; the file type and special bits are excluded.
        let mode: mode_t
        let flags: UInt32
    }

    enum Failure: LocalizedError {
        case unavailable
        case unsupportedVolume
        case notRegularFile
        case unexpectedOwner
        case specialMode
        case fileFlags
        case accessControlList

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return "The take log's security metadata could not be verified."
            case .unsupportedVolume:
                return "The take log's volume cannot verify the required security metadata."
            case .notRegularFile:
                return "The take log is not a regular file."
            case .unexpectedOwner:
                return "The take log is owned by a different user."
            case .specialMode, .fileFlags, .accessControlList:
                return "The take log has security settings that cannot be preserved safely."
            }
        }
    }

    /// Observe a single open inode. Success means that the extended ACL is
    /// absent, not merely empty. Call again after any interval in which an
    /// uncoordinated process could have changed the file's metadata.
    static func inspect(fd: Int32) throws -> Facts {
        // Use a fresh object for every observation. Some Darwin libc versions
        // can return success after an internal ACL-buffer allocation failure;
        // they leave the fresh filesec properties unset in that case.
        guard let security = filesec_init() else { throw Failure.unavailable }
        defer { filesec_free(security) }
        var info = stat()
        guard fstatx_np(fd, &info, security) == 0 else { throw Failure.unavailable }

        // A volume that does not report ACL support cannot prove ACL absence;
        // similarly, synthetic/ignored ownership is not an adequate owner check.
        try requireSupportedVolume(fd: fd)

        func propertyIsPresent(_ property: filesec_property_t) throws -> Bool {
            var present: Int32 = -1
            guard filesec_query_property(security, property, &present) == 0,
                  present >= 0 else { throw Failure.unavailable }
            return present != 0
        }

        guard try propertyIsPresent(FILESEC_OWNER),
              try propertyIsPresent(FILESEC_GROUP),
              try propertyIsPresent(FILESEC_MODE) else { throw Failure.unavailable }
        var owner: uid_t = 0
        var group: gid_t = 0
        var mode: mode_t = 0
        guard filesec_get_property(security, FILESEC_OWNER, &owner) == 0,
              filesec_get_property(security, FILESEC_GROUP, &group) == 0,
              filesec_get_property(security, FILESEC_MODE, &mode) == 0,
              owner == info.st_uid, group == info.st_gid, mode == info.st_mode else {
            throw Failure.unavailable
        }
        // The property is present even for an explicitly empty ACL. Reject it
        // without extracting, interpreting, or modifying the ACL.
        guard try !propertyIsPresent(FILESEC_ACL) else { throw Failure.accessControlList }
        guard (mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw Failure.notRegularFile }
        guard owner == geteuid() else { throw Failure.unexpectedOwner }
        guard (mode & ~(mode_t(S_IFMT) | mode_t(0o777))) == 0 else { throw Failure.specialMode }
        guard info.st_flags == 0 else { throw Failure.fileFlags }
        return Facts(owner: owner, group: group, mode: mode & mode_t(0o777), flags: info.st_flags)
    }

    private static func requireSupportedVolume(fd: Int32) throws {
        var mount = statfs()
        guard fstatfs(fd, &mount) == 0 else { throw Failure.unavailable }
        guard (mount.f_flags & UInt32(MNT_IGNORE_OWNERSHIP)) == 0 else { throw Failure.unsupportedVolume }

        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
        request.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_CAPABILITIES)

        // getattrlist's result is packed on four-byte boundaries: length,
        // attribute_set_t (5 words), then vol_capabilities_attr_t (8 words).
        // Request a full size and the returned-attributes bitmap so missing or
        // truncated capabilities can never be mistaken for an ACL-free volume.
        var words = [UInt32](repeating: 0, count: 14)
        let status = words.withUnsafeMutableBytes { buffer in
            fgetattrlist(fd, &request, buffer.baseAddress, buffer.count, UInt32(FSOPT_REPORT_FULLSIZE))
        }
        guard status == 0, words[0] == UInt32(words.count * MemoryLayout<UInt32>.size),
              (words[2] & UInt32(ATTR_VOL_CAPABILITIES)) != 0 else { throw Failure.unavailable }

        let aclSupport = UInt32(VOL_CAP_INT_EXTENDED_SECURITY)
        let noPermissions = UInt32(VOL_CAP_FMT_NO_PERMISSIONS)
        // capabilities[INTERFACES], valid[INTERFACES], capabilities[FORMAT], valid[FORMAT]
        guard (words[11] & aclSupport) != 0, (words[7] & aclSupport) != 0,
              (words[10] & noPermissions) != 0, (words[6] & noPermissions) == 0 else {
            throw Failure.unsupportedVolume
        }
    }
}
