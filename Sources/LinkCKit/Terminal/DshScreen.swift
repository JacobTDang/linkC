import Foundation

/// A dsh terminal, read from its screen rows. The terminal runs linkC's own chat (`DshREPL`), not a TUI,
/// so what is read is its fixed marker rows (`DshMarkers`): a row that begins `dsh>` is the idle prompt
/// (what the user has typed after it does not change that), and a row that begins `dsh working…` says a
/// run is live until a prompt row comes after it. The last of the two on the screen decides. A model's
/// answer that quotes a marker does not begin a row with it; if it does, the REPL's own next marker
/// corrects the reading.
enum DshScreen {
    enum State: Equatable {
        case idle
        case working
    }

    /// The state a dsh screen shows; nil when `rows` carry none of the REPL's markers.
    static func state(in rows: [String]) -> State? {
        for row in rows.reversed() {
            let text = TerminalPreview.visibleText(row)
            if text.hasPrefix(DshMarkers.prompt.trimmingCharacters(in: .whitespaces)) { return .idle }
            if text.hasPrefix(DshMarkers.workingPrefix) { return .working }
        }
        return nil
    }
}
