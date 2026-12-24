import Foundation

/// One page of Settings, chosen from the switcher at its top. Settings shows one page at a time and
/// opens on the last one chosen (`AppPreferences.settingsCategory`).
public enum SettingsCategory: String, CaseIterable, Sendable, Identifiable {
    /// Launch at login, the shortcut, the code graph and the theme.
    case general
    /// The system bar, where the inspector goes, the left column's section order, and the mod canvas.
    case layout
    case providers
    case models
    /// The user's own tool servers: when they start, which sessions get, and closing them.
    case servers
    case mods
    case apps
    case discord

    public var id: String { rawValue }

    /// The switcher's word for the page.
    public var label: String { rawValue }

    /// The page that a "Settings > X" reference in `text` names, such as "Turn one on in Settings > Providers.";
    /// nil when there is none. Sections that are rows of General now (Theme, Code graph, Shortcut) find General.
    /// "System Settings > …" is macOS's, not linkC's.
    public init?(referenceIn text: String) {
        let marker = "Settings > "
        var searchStart = text.startIndex
        while let found = text.range(of: marker, range: searchStart..<text.endIndex) {
            searchStart = found.upperBound
            if text[..<found.lowerBound].hasSuffix("System ") { continue }
            let name = text[found.upperBound...].lowercased()
            if let match = Self.names.first(where: { name.hasPrefix($0.name) }) {
                self = match.category
                return
            }
        }
        return nil
    }

    /// Every name a reference can use: each page's own, and the sections General took in.
    private static let names: [(name: String, category: SettingsCategory)] =
        allCases.map { ($0.label, $0) } + [
            ("theme", .general),
            ("code graph", .general),
            ("shortcut", .general),
        ]
}
