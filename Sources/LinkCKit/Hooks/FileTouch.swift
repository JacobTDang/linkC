import Foundation

/// A file one tool call read or edited, as a `PostToolUse` hook reports it. An edit made by a shell command
/// names no file, so linkC cannot see it.
public struct FileTouch: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case read, edit }

    public let kind: Kind
    /// Absolute, and spelled one way for each file (`FileTouch.path(_:from:)`).
    public let path: String

    public init(kind: Kind, path: String) {
        self.kind = kind
        self.path = path
    }

    /// The Claude Code tools that touch one named file, with the `tool_input` key that names it. A
    /// notebook is read with `Read`.
    static let tools: [String: (kind: Kind, pathKey: String)] = [
        "Read": (.read, "file_path"),
        "Edit": (.edit, "file_path"),
        "Write": (.edit, "file_path"),
        "NotebookEdit": (.edit, "notebook_path"),
    ]

    /// `path` as an absolute path without `.`, `..` or macOS's `/private` in front of `/tmp`, `/var` and
    /// `/etc`; nil for a relative path with no folder to start from. Works on the text alone: a hook answer
    /// must not wait for the disk, so other symbolic links are not followed.
    static func path(_ path: String, from folder: String?) -> String? {
        var full = path
        if !path.hasPrefix("/") {
            guard let folder, folder.hasPrefix("/"), !path.isEmpty else { return nil }
            full = folder + "/" + path
        }
        var parts: [Substring] = []
        for part in full.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        if parts.count > 1, parts[0] == "private", ["tmp", "var", "etc"].contains(parts[1]) { parts.removeFirst() }
        return "/" + parts.joined(separator: "/")
    }
}

/// The hook events linkC can answer with context for the model, by the name the answer must repeat.
public enum HookContextEvent: String, Sendable, Equatable {
    case postToolUse = "PostToolUse"
    case postToolUseFailure = "PostToolUseFailure"
    case userPromptSubmit = "UserPromptSubmit"
}
