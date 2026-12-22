import Foundation
import os

/// Remembers which files each session has read or written, and tells a session, in the answer to its own
/// next hook, which of them another session has edited since.
///
/// In memory only. The agent's tool call waits for the answer, so everything here is a short, bounded piece
/// of work under one lock, with no disk access. Files are keyed by absolute path, so two worktrees of one
/// repository never match. Events count in the order they reach the hook server.
public final class FileTouchLedger: Sendable {
    /// The most files kept for one session, its subagents' included. Past it the oldest is dropped, and an
    /// edit to that file is not told.
    static let maxFilesPerSession = 1000
    /// The most files one notice names.
    static let maxNamedFiles = 10
    static let maxTitleLength = 60

    private struct Editor: Equatable {
        let sessionId: String
        /// As it was at the edit: the session may be gone when the notice is given.
        let title: String?
    }

    /// One file a conversation knows. It is dropped once told, so the next notice needs a new read.
    private struct Known {
        let order: Int
        var editedBy: Editor?
    }

    private struct SessionFiles {
        var title: String?
        /// By conversation: the session's own (nil) and each of its subagents', since context added to a
        /// subagent's tool call reaches that subagent alone.
        var known: [String?: [String: Known]] = [:]
    }

    private struct State {
        var sessions: [String: SessionFiles] = [:]
        var nextOrder = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let log: LogOnce

    public convenience init() { self.init(log: .shared) }

    init(log: LogOnce) { self.log = log }

    /// Takes one hook event in, and returns what to tell the model in its answer, if anything.
    public func answer(to event: HookEvent) -> String? {
        if let unreadable = event.unreadable {
            log.say("a \(event.kind.rawValue) hook could not be read for file notices: \(unreadable)")
        }
        guard let session = event.linkcSessionId else { return nil }
        if event.kind == .sessionEnd {
            forget(sessionId: session)
            return nil
        }
        let edits: [(path: String, editor: Editor)] = state.withLock { state in
            // A read brings the conversation up to date with the file, so it goes in first. An edit does
            // not: the CLI allows one on a file that changed since it was read.
            if let touch = event.fileTouch, touch.kind == .read {
                Self.record(touch, by: session, agent: event.agentId, in: &state)
            }
            let owed = event.contextEvent == nil ? [] : Self.takeOwed(session, agent: event.agentId, in: &state)
            if let touch = event.fileTouch, touch.kind == .edit {
                Self.record(touch, by: session, agent: event.agentId, in: &state)
            }
            return owed
        }
        return edits.isEmpty ? nil : Self.notice(edits, folder: event.cwd)
    }

    /// The conversation's title, which names the session in the notices about its edits.
    public func setTitle(_ title: String?, sessionId: String) {
        let line = title.map { String($0.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(Self.maxTitleLength)) }
        let shown = line?.isEmpty == true ? nil : line
        state.withLock { $0.sessions[sessionId, default: SessionFiles()].title = shown }
    }

    /// Drops what a session read when it ends. Its edits stay news to the others.
    public func forget(sessionId: String) {
        state.withLock { _ = $0.sessions.removeValue(forKey: sessionId) }
    }

    func fileCount(sessionId: String) -> Int {
        state.withLock { $0.sessions[sessionId]?.known.values.reduce(0) { $0 + $1.count } ?? 0 }
    }

    // MARK: - Under the lock

    private static func record(_ touch: FileTouch, by session: String, agent: String?, in state: inout State) {
        if touch.kind == .edit {
            let editor = Editor(sessionId: session, title: state.sessions[session]?.title)
            for other in state.sessions.keys where other != session {
                for conversation in state.sessions[other]!.known.keys {
                    state.sessions[other]!.known[conversation]![touch.path]?.editedBy = editor
                }
            }
        }
        var files = state.sessions[session] ?? SessionFiles()
        let known = Known(order: state.nextOrder)
        state.nextOrder += 1
        files.known[agent, default: [:]][touch.path] = known
        // The session relies on what its subagent reports, so it knows the file too, but no better than
        // it already did.
        if agent != nil, files.known[nil]?[touch.path] == nil {
            files.known[nil, default: [:]][touch.path] = known
        }
        dropOldest(from: &files)
        state.sessions[session] = files
    }

    private static func dropOldest(from files: inout SessionFiles) {
        var excess = files.known.values.reduce(0) { $0 + $1.count } - maxFilesPerSession
        while excess > 0 {
            let oldest = files.known
                .flatMap { conversation, known in known.map { (conversation, path: $0.key, order: $0.value.order) } }
                .min { $0.order < $1.order }
            guard let oldest else { return }
            files.known[oldest.0]?[oldest.path] = nil
            if files.known[oldest.0]?.isEmpty == true { files.known[oldest.0] = nil }
            excess -= 1
        }
    }

    private static func takeOwed(_ session: String, agent: String?, in state: inout State) -> [(path: String, editor: Editor)] {
        guard let known = state.sessions[session]?.known[agent] else { return [] }
        let owed = known.compactMap { path, file in file.editedBy.map { (path: path, editor: $0) } }
        for file in owed { state.sessions[session]?.known[agent]?[file.path] = nil }
        return owed.sorted { $0.path < $1.path }
    }

    // MARK: - Wording

    /// A file's name with a `?` for each control character and line break, so that the name cannot pass for
    /// more of linkC's own text.
    private static func oneLine(_ name: String) -> String {
        let breaking = CharacterSet.controlCharacters.union(.newlines)
        return String(String.UnicodeScalarView(name.unicodeScalars.map { breaking.contains($0) ? "?" : $0 }))
    }

    private static func notice(_ edits: [(path: String, editor: Editor)], folder: String?) -> String {
        var editors: [Editor] = []
        for edit in edits where !editors.contains(where: { $0.sessionId == edit.editor.sessionId }) { editors.append(edit.editor) }
        let titles = editors.compactMap(\.title)
        let named = titles.isEmpty ? "" : " (\(titles.joined(separator: "; ")))"
        let who = (editors.count == 1 ? "another session" : "other sessions") + named

        // The agent resolves a relative path from its current folder, so that is what names are relative to.
        let base = folder.flatMap { FileTouch.path($0, from: nil) }.map { $0 == "/" ? $0 : $0 + "/" }
        var files = edits.prefix(maxNamedFiles).map { edit in
            guard let base, edit.path.hasPrefix(base) else { return oneLine(edit.path) }
            return oneLine(String(edit.path.dropFirst(base.count)))
        }
        if edits.count > maxNamedFiles { files.append("+\(edits.count - maxNamedFiles) more") }
        return "linkC: \(who) edited these after you read them: \(files.joined(separator: ", ")). "
            + "Re-read them or check git diff before relying on what you read."
    }
}
