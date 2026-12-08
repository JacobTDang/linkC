import Foundation

/// Where a dsh chat (`DshREPL`) records its session's id for linkC. dsh names its own sessions, so linkC
/// learns an id by reading the file its terminal was pointed at (`DshCommand.sessionFileVariable`) and
/// keeps it for Continue and restore, as it does an OpenCode conversation's.
public struct DshSessionFiles: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    private func file(for sessionId: String) -> URL {
        root.appendingPathComponent("\(sessionId).id")
    }

    /// The file `sessionId`'s chat is to write to: its folder is made private to the user, and an id a
    /// session of that name left behind is removed, so what is read later is this run's.
    public func prepare(sessionId: String) throws -> URL {
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try remove(sessionId: sessionId)
        return file(for: sessionId)
    }

    /// The dsh session id `sessionId`'s chat wrote; nil until it has written one. Throws when the file
    /// is there and cannot be read.
    public func id(for sessionId: String) throws -> String? {
        let url = file(for: sessionId)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let text = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    public func remove(sessionId: String) throws {
        let url = file(for: sessionId)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// Removes every file: a session that was live when linkC quit has none to come back to, and its chat
    /// writes its id again when it starts.
    public func sweep() throws {
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
            try FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }
}
