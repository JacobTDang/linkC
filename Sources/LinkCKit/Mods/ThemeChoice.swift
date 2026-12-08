import Foundation

/// Which theme linkC draws with: what the user saved, against the themes the mods define now.
public enum ThemeChoice: Equatable, Sendable {
    /// linkC's own palette: nothing was chosen.
    case builtIn
    /// The chosen theme, defined by a mod that is on.
    case mod(ModTheme)
    /// A theme was chosen, but no mod defines it now (its mod is off, failed, changed or gone). linkC's own
    /// palette is drawn, and Settings says so.
    case unavailable(String)

    /// `selected` is the saved theme id, nil for the built-in theme.
    public static func resolve(selected: String?, themes: [ModTheme]) -> ThemeChoice {
        guard let selected else { return .builtIn }
        guard let theme = themes.first(where: { $0.id == selected }) else { return .unavailable(selected) }
        return .mod(theme)
    }

    /// The mod theme to draw, if there is one.
    public var theme: ModTheme? {
        if case .mod(let theme) = self { return theme }
        return nil
    }
}
