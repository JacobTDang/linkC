import Foundation

/// The words of a session's row in the project tree. At rest the row says one thing beside its title; the rest
/// (its age, how many subagents it runs, where its role comes from) waits for the pointer, and VoiceOver hears it.
public enum SidebarRowText {
    /// The one thing on a row's right edge at rest.
    public enum Note: Equatable, Sendable {
        case none
        case role(SessionRole)
        /// Why it stopped: an error, or a usage limit.
        case stopped(String)
    }

    /// What stopped the session, else its role. The glyph says every other state.
    public static func note(_ row: SidebarSessionRow) -> Note {
        if row.status.tone == .error { return .stopped(row.status.isRateLimited ? "limited" : "error") }
        return row.role.map(Note.role) ?? .none
    }

    /// Whether a row's title is drawn bright: the open one, and any that works, wants you or stopped. The rest step
    /// back, so the eye lands on what is going on.
    public static func isBright(_ status: TUIStatus, isSelected: Bool) -> Bool {
        isSelected || [.working, .needsYou, .error, .limited].contains(status)
    }

    /// The row's hover text: its agent and whole title, then what the row leaves out.
    public static func help(_ row: SidebarSessionRow) -> String {
        let role = row.role.map { role in
            row.label != nil ? "labelled \(role.rawValue)" : "\(role.rawValue), started for a task"
        }
        return (["\(row.agentKind.displayName) — \(row.title)"]
            + [row.adopted ? "started in a terminal" : nil, fixedWords(row.status), role].compactMap { $0 })
            .joined(separator: " · ")
    }

    /// What VoiceOver says after the title: the state its glyph shows, its subagents and its role.
    public static func spoken(_ row: SidebarSessionRow) -> String {
        let status = TUIGlyph.session(state: row.state, tone: row.status.tone, limited: row.status.isRateLimited)
        let state = status.words
        return [state, fixedWords(row.status).flatMap { $0 == state ? nil : $0 }, row.role?.rawValue]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// The status's own words, for one that does not count time.
    private static func fixedWords(_ status: SessionRowStatus) -> String? {
        if case .fixed(let text) = status.format { text } else { nil }
    }
}
