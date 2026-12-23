import Darwin
import Foundation

/// Permissions for app-owned data directories and files, never shared parents.
/// Open without following the final symlink; fchmod applies to the verified inode.
enum PrivateFiles {
    static func directory(_ url: URL) throws {
        let path = url.standardizedFileURL.path
        let shared = ["/", "/Users", "/private/tmp", "/tmp",
                      FileManager.default.homeDirectoryForCurrentUser.path,
                      FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path]
        guard url.isFileURL, !shared.contains(path) else { throw CocoaError(.fileWriteNoPermission) }
        try rejectLinkedComponents(in: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try rejectLinkedComponents(in: url)
        try protect(url, flags: O_RDONLY | O_DIRECTORY, mode: 0o700, expectedType: S_IFDIR)
    }

    static func file(_ url: URL, create: Bool = false) throws {
        try protect(url, flags: create ? O_RDWR | O_CREAT : O_RDONLY,
                    mode: 0o600, expectedType: S_IFREG, allowMissing: !create)
    }

    static func database(_ url: URL) throws {
        try directory(url.deletingLastPathComponent())
        try file(url, create: true)
        for suffix in ["-wal", "-shm", "-journal"] {
            try file(URL(fileURLWithPath: url.path + suffix))
        }
    }

    private static func protect(_ url: URL, flags: Int32, mode: mode_t, expectedType: mode_t,
                                allowMissing: Bool = false) throws {
        guard url.isFileURL else { throw CocoaError(.fileWriteInvalidFileName) }
        let descriptor = open(url.path, flags | O_CLOEXEC | O_NOFOLLOW, mode)
        if descriptor < 0 {
            if allowMissing, errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw POSIXError(.EIO) }
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == expectedType,
              expectedType == S_IFDIR || info.st_nlink == 1 else { throw CocoaError(.fileWriteNoPermission) }
        guard fchmod(descriptor, mode) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func rejectLinkedComponents(in url: URL) throws {
        let standardized = url.standardizedFileURL
        var expected = standardized
        let roots = [FileManager.default.homeDirectoryForCurrentUser, FileManager.default.temporaryDirectory]
        for root in roots {
            let source = root.standardizedFileURL.path
            let path = standardized.path
            guard path == source || path.hasPrefix(source + "/") else { continue }
            let suffix = String(path.dropFirst(source.count))
            expected = URL(fileURLWithPath: root.resolvingSymlinksInPath().standardizedFileURL.path + suffix)
            break
        }
        guard standardized.resolvingSymlinksInPath().standardizedFileURL == expected.standardizedFileURL else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }
}
