import Foundation

/// A dsh terminal, read from its screen rows. The terminal runs linkC's own chat (`DshREPL`), not a TUI,
/// so what is read is its fixed marker rows (`DshMarkers`): a row that begins `dsh>` at column 0 is the idle
/// prompt (what the user has typed after it does not change that), and a row that begins `dsh working…` at
/// column 0 says a run is live until a prompt row comes after it. The last of the two on the screen decides.
/// The chat prints everything the model says indented (`DshMarkers.indent`), so an answer that quotes a
/// marker does not begin a row with it: an indented row, or one in a box, is never a marker.
enum DshScreen {
    enum State: Equatable {
        case idle
        case working
    }

    /// The state a dsh screen shows; nil when `rows` carry none of the REPL's markers.
    static func state(in rows: [String]) -> State? {
        for row in rows.reversed() {
            if row.hasPrefix(DshMarkers.prompt.trimmingCharacters(in: .whitespaces)) { return .idle }
            if row.hasPrefix(DshMarkers.workingPrefix) { return .working }
        }
        return nil
    }
}
