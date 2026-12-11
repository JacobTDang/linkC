import Foundation

/// Where a mod may read: its own folder, and nothing a link leads out of it to.
///
/// One check for every file linkC opens on a mod's behalf: its `mod.json`, its `index.ts`, the files it
/// imports, and (in a later phase) the files `$.fs` reads.
enum ModFiles {
    /// `file` with every symlink followed, when that is a file inside `folder`; nil when it is the folder
    /// itself or lies outside it, whether by `..` or by a link. `folder` itself may be a link: it is the
    /// base, and is followed too.
    static func contained(_ file: URL, in folder: URL) -> URL? {
        let base = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let real = file.resolvingSymlinksInPath().standardizedFileURL
        return real.path.hasPrefix(base + "/") ? real : nil
    }

    /// `path` (relative to `root`, or absolute) with every link followed, when it is `root` or inside it; nil
    /// when `..`, an absolute path or a link leads out. What `$.fs` and the element paths are held to.
    static func resolve(_ path: String, in root: URL) -> URL? {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let candidate = path.hasPrefix("/") ? URL(fileURLWithPath: path) : base.appendingPathComponent(path)
        let real = candidate.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        return real.path == base.path || real.path.hasPrefix(base.path + "/") ? real : nil
    }

    enum ReadError: Error, Equatable {
        case missing
        /// What was opened is not inside the root, whatever the path said.
        case outside
        /// A folder, pipe, device or link: only regular files are read.
        case notRegular
        /// The size it has, or had grown to, when the read stopped.
        case tooLarge(Int)
        case unreadable(String)
    }

    /// The file at `url`, read after it is opened and checked: the file that was opened must lie inside `root`
    /// (found from the open descriptor, so a link swapped in after the path was checked leads nowhere), must
    /// be a regular file (a pipe or device is never read, so it cannot hang linkC), and is read no further
    /// than `limit` bytes whatever its size says.
    static func readRegularFile(_ url: URL, in root: URL, limit: Int) throws -> Data {
        try withRegularFile(url, in: root, limit: limit) { fd, _ in
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count < 0 { throw ReadError.unreadable(String(cString: strerror(errno))) }
                if count == 0 { return data }
                data.append(buffer, count: count)
                if data.count > limit { throw ReadError.tooLarge(data.count) }
            }
        }
    }

    /// The first `header` bytes of the file at `url` (fewer when it is shorter) and what `fstat` says of it, under
    /// the checks `readRegularFile` makes. The rest of the file is never read: what a video element needs, which
    /// AVFoundation then reads from the file itself.
    static func inspectRegularFile(_ url: URL, in root: URL, limit: Int, header: Int) throws -> (info: stat, header: Data) {
        try withRegularFile(url, in: root, limit: limit) { fd, info in
            var buffer = [UInt8](repeating: 0, count: header)
            var filled = 0
            while filled < header {
                let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + filled, header - filled) }
                if count < 0 { throw ReadError.unreadable(String(cString: strerror(errno))) }
                if count == 0 { break }
                filled += count
            }
            return (info, Data(buffer.prefix(filled)))
        }
    }

    /// Opens `url` and runs `body` on it once the open file is known to be a regular file inside `root` of at
    /// most `limit` bytes.
    private static func withRegularFile<T>(_ url: URL, in root: URL, limit: Int, _ body: (Int32, stat) throws -> T) throws -> T {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT: throw ReadError.missing
            case ELOOP: throw ReadError.notRegular
            default: throw ReadError.unreadable(String(cString: strerror(errno)))
            }
        }
        defer { close(fd) }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) != -1, let base = realPath(root.path) else {
            throw ReadError.unreadable("it could not be located")
        }
        let opened = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        guard opened.hasPrefix(base + "/") else { throw ReadError.outside }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ReadError.unreadable(String(cString: strerror(errno))) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw ReadError.notRegular }
        guard info.st_size <= limit else { throw ReadError.tooLarge(Int(info.st_size)) }
        return try body(fd, info)
    }

    /// The entries of `folder`, stopping one past `limit`: `over` says there are more than `limit`, and a folder
    /// of a million files is not listed to find that out.
    static func entries(of folder: URL, limit: Int) throws -> (urls: [URL], over: Bool) {
        guard let directory = opendir(folder.path) else { throw ReadError.unreadable(String(cString: strerror(errno))) }
        defer { closedir(directory) }
        var urls: [URL] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            urls.append(folder.appendingPathComponent(name))
            if urls.count > limit { return (urls, true) }
        }
        return (urls, false)
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
