import Foundation
import Darwin

/// One canonical form for a project path, resolving symlinks and true on-disk letter case.
public enum ProjectPath {
    /// Resolves symlinks and the true on-disk letter case for a folder path.
    ///
    /// When the path does not exist or cannot be opened, returns `(path as NSString).standardizingPath`.
    /// A folder that was found is not looked up again for two seconds.
    public static func canonical(_ path: String) -> String {
        recent.path(path) ?? (path as NSString).standardizingPath
    }

    private static let recent = CanonicalPaths(keepFor: 2, now: { ProcessInfo.processInfo.systemUptime }, resolve: onDisk)

    /// The lookup itself, from the disk each time; nil when there is no such folder.
    static func onDisk(_ path: String) -> String? {
        let fd = open((path as NSString).standardizingPath, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) >= 0 else { return nil }
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
