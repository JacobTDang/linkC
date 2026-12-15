import CryptoKit
import Foundation

/// What a repository's browser file says: the repository root and the DevTools port of its Chrome.
public struct BrowserFile: Codable, Equatable, Sendable {
    public let root: String
    public let port: Int

    public init(root: String, port: Int) {
        self.root = root
        self.port = port
    }
}

/// The browser files linkC writes while a repository's Chrome runs, one per repository, named by the
/// SHA-256 of its root. The `linkc-browser` MCP server of every agent working in that repository
/// watches its file to find the browser.
public struct BrowserFiles: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// The files in linkC's own Application Support folder, shared by the app and every server.
    public static var applicationSupport: BrowserFiles {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("linkC", isDirectory: true)
            .appendingPathComponent("browsers", isDirectory: true)
        return BrowserFiles(directory: dir)
    }

    public func file(for root: String) -> URL {
        directory.appendingPathComponent("\(Self.digest(of: root)).json", isDirectory: false)
    }

    public func write(_ browser: BrowserFile) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(browser).write(to: file(for: browser.root), options: .atomic)
    }

    /// The file for `root`; nil when there is none. One that cannot be read or decoded throws naming it.
    public func read(root: String) throws -> BrowserFile? {
        let url = file(for: root)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        } catch {
            throw LinkCError.process("linkC's browser file \(url.path) cannot be read — \(error.localizedDescription)")
        }
        do {
            return try JSONDecoder().decode(BrowserFile.self, from: data)
        } catch {
            throw LinkCError.process("linkC's browser file \(url.path) is not a browser file — \(error.localizedDescription)")
        }
    }

    /// Removes the file for `root`; one already gone is fine.
    public func remove(root: String) throws {
        do {
            try FileManager.default.removeItem(at: file(for: root))
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    /// Removes every file whose port does not answer, and every file that is not a browser file, and
    /// returns what it removed: the root of each, or the path of a file it could not read. A file
    /// written again or removed while its port was checked is left as it is now.
    public func prune(answers: @Sendable (Int) async -> Bool) async throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        var removed: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name, isDirectory: false)
            let browser: BrowserFile
            do {
                browser = try JSONDecoder().decode(BrowserFile.self, from: Data(contentsOf: url))
            } catch {
                try FileManager.default.removeItem(at: url)
                removed.append(url.path)
                continue
            }
            guard await !answers(browser.port), try read(root: browser.root) == browser else { continue }
            try FileManager.default.removeItem(at: url)
            removed.append(browser.root)
        }
        return removed
    }

    static func digest(of root: String) -> String {
        SHA256.hash(data: Data(root.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
