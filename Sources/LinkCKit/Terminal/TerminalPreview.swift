import Foundation

/// Turns raw terminal rows into the Terminals screen's card preview content. A Claude session's
/// last rows are usually its input-box furniture — box-drawing frames, horizontal rules, a bare
/// prompt marker — which read as noise in a 3-line preview. Rows are kept or dropped whole (kept
/// rows keep their original text); only chrome-only rows and blanks are removed.
public enum TerminalPreview {
    /// The last `lines` content rows, joined with newlines. "" when nothing qualifies.
    public static func excerpt(rows: [String], lines: Int) -> String {
        rows.filter(hasContent).suffix(lines).joined(separator: "\n")
    }

    /// A row has content when something remains after removing box-drawing/block glyphs and
    /// trimming whitespace — and that remainder is more than a bare prompt marker or one of
    /// Claude Code's status-bar banners.
    static func hasContent(_ row: String) -> Bool {
        let stripped = row.unicodeScalars.filter { !isBoxDrawing($0) }
        let text = String(String.UnicodeScalarView(stripped))
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return false }
        return !barePrompts.contains(text) && !isStatusFurniture(text)
    }

    /// Claude Code's status-bar banners — text-only chrome that sits by the input box and would
    /// otherwise dominate a 3-line preview. Patterns stay anchored so real output that carries
    /// a ⚠ or mentions MCP is never eaten.
    private static func isStatusFurniture(_ text: String) -> Bool {
        // Trailing hints are the strip's signature: the permission-mode line always ends with
        // "(shift+tab to cycle)", the spinner row with "esc to interrupt)".
        if text.hasSuffix("(shift+tab to cycle)") || text.hasSuffix("esc to interrupt)") {
            return true
        }
        if text == "? for shortcuts" { return true }

        // Banner rows, matched after any leading warning/failure glyph.
        var t = text
        if let first = t.first, "⚠✗✘".contains(first) {
            t = String(t.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        let bannerPrefixes = [
            "Transcript saving is off",
            "Context left until auto-compact:",
            "Context low (",
            "Auto-update failed",
            "Press up to edit queued messages",
        ]
        if bannerPrefixes.contains(where: t.hasPrefix) { return true }
        // The spinner row carries its token counter ("Boondoggling… (50s · ↓2.5k tokens …")
        // even when a narrow pane cuts off the "esc to interrupt" hint that usually marks it.
        if hasSpinnerTokenCounter(t) {
            return true
        }
        // The same running-spinner shape without a token counter — the thinking-phase row
        // ("✳ Bunning… (2s · thinking with xhigh effort)") has none.
        if claudeSpinnerRowPhrase(text) != nil {
            return true
        }
        return hasUsageBanner(t)
    }

    // The patterns below are compiled once. They run over every row of every session's screen once
    // a second; building each from a string literal on every call was a large share of the cost of
    // reading a screen.

    private static let spinnerTokenCounter = try! NSRegularExpression(
        pattern: #"… \(\d+[hms][\dhms ]*·\s*[↑↓]"#
    )

    private static let usageBanner = try! NSRegularExpression(
        pattern: #"^(\d+ MCP servers? needs? authentication|Approaching [\w ]{0,24}usage limit|You've used \d+% of your session limit)\b"#
    )

    private static let spinnerTimer = try! NSRegularExpression(pattern: #"… \(\d+[hms]"#)

    /// Whether `text` carries a spinner row's token counter: "… (50s · ↓2.5k tokens".
    static func hasSpinnerTokenCounter(_ text: String) -> Bool {
        spinnerTokenCounter.matches(text)
    }

    /// Whether `text` opens with one of Claude Code's usage banners.
    static func hasUsageBanner(_ text: String) -> Bool {
        usageBanner.matches(text)
    }

    /// Where a spinner timer starts in `text`: "… (12s".
    static func spinnerTimerRange(in text: String) -> Range<String.Index>? {
        spinnerTimer.firstRange(in: text)
    }

    /// Box Drawing (U+2500–U+257F) and Block Elements (U+2580–U+259F).
    private static func isBoxDrawing(_ scalar: Unicode.Scalar) -> Bool {
        (0x2500...0x259F).contains(scalar.value)
    }

    /// A prompt marker alone on its row promises input, not output — chrome either way.
    public static let barePrompts: Set<String> = ["❯", ">", "$", "›", "%", "?", "»", "→"]

    /// Checks if a line is an interactive input prompt awaiting user submission.
    public static func isPromptRow(_ text: String) -> Bool {
        if barePrompts.contains(text) { return true }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if barePrompts.contains(trimmed) { return true }
        if trimmed == "codex >" || trimmed == "agy >" || trimmed == "cursor >" { return true }
        if trimmed.hasPrefix("› Ask Codex") || trimmed.contains("Ask Codex to do anything") { return true }
        if trimmed.hasPrefix("❯ ") && trimmed.count <= 3 { return true }
        if trimmed.hasPrefix("› ") && trimmed.count <= 3 { return true }
        if trimmed.hasPrefix("> ") && trimmed.count <= 3 { return true }
        if (trimmed.hasPrefix("→") || trimmed.hasPrefix("->")) && !trimmed.contains("ctrl+c to stop") {
            if trimmed.count <= 3 || trimmed.contains("Plan, search, build anything") || trimmed.contains("Add a follow-up") {
                return true
            }
        }
        return false
    }

    /// Scans recent rows from the bottom up for a turn in progress and its phrase. An agent keeps
    /// its input box on screen while it works, so the box alone says nothing: a working marker in
    /// the footer below it is what says the turn is running, and the phrase is the spinner row
    /// above the box. Without that marker the box ends the scan, because everything above it may
    /// be a finished turn's output.
    public static func liveActivity(from rows: [String], agent: AgentKind) -> String? {
        // OpenCode's (and Kilo's) input box has none of the prompt markers the generic scan stops
        // at, so only a session known to be OpenCode or Kilo may use that dedicated reader.
        if agent == .opencode || agent == .kilo, let turn = OpenCodeScreen.turn(in: rows) {
            return turn.phrase
        }
        // Crush's footer, not its spinner (gone while text streams), says a turn runs.
        if agent == .crush, let state = CrushScreen.state(in: rows) { return state == .working ? "Working" : nil }
        // dsh's chat prints a fixed working line for the length of a run (DshMarkers).
        if agent == .dsh, let state = DshScreen.state(in: rows) { return state == .working ? "Working" : nil }
        if agent == .freebuff { return FreebuffScreen.activity(in: rows) }
        if FreebuffScreen.looksLikeFreebuff(rows) { return nil }
        return genericLiveActivity(from: rows)
    }

    /// Kilo's modal permission and provider-connect screens both require the user to choose before
    /// the terminal can accept another task.
    public static func isPermissionPrompt(_ rows: [String], agent: AgentKind) -> Bool {
        guard agent == .kilo else { return false }
        let text = rows.map(visibleText).joined(separator: "\n")
        return (text.contains("Permission required") && text.contains("Allow once") && text.contains("Reject"))
            || text.contains("Connect a provider")
    }

    /// The pre-OpenCode reader. Kept separate so the fixture sweep can prove every other agent's
    /// screen still reads exactly as it did before agent-kind gating.
    static func genericLiveActivity(from rows: [String]) -> String? {

        let recent = Array(rows.suffix(12).reversed())
        var footerSaysWorking = false
        for (index, row) in recent.enumerated() {
            let text = visibleText(row)
            guard !text.isEmpty else { continue }
            if isWorkingFooter(text) {
                footerSaysWorking = true
                continue
            }
            guard !text.hasSuffix("(shift+tab to cycle)") && text != "? for shortcuts" else { continue }

            if isPromptRow(text) {
                var above: [String] = []
                var aboveRaw: [String] = []
                for raw in recent[(index + 1)...] {
                    let visible = visibleText(raw)
                    guard !visible.isEmpty else { continue }
                    above.append(visible)
                    aboveRaw.append(raw)
                }
                if footerSaysWorking {
                    return above.compactMap { spinnerPhrase($0) }.first ?? "Working"
                }
                // Codex has no working footer: its status row ("• Working (9s • esc to interrupt)")
                // sits right above the input box, and is gone once the turn ends. Messages queued
                // mid-turn sit between the two, under a "Messages to be submitted after next tool
                // call" header, so the status row is then the one above that header. A detail
                // or warning under the status row (a tip or limit warning) sits between them too,
                // and is skipped the same way.
                let queueHeader = above.firstIndex { $0.contains("Messages to be submitted after next tool call") }
                let firstDetail = queueHeader.map { $0 + 1 } ?? 0
                let statusIndex = firstDetail + statusDetailRowCount(in: aboveRaw[firstDetail...])
                if statusIndex < above.count, above[statusIndex].contains("esc to interrupt)") {
                    let status = above[statusIndex]
                    // The bullet pulses between "•" and "◦".
                    let unbulleted = status.hasPrefix("•") || status.hasPrefix("◦")
                        ? String(status.dropFirst()).trimmingCharacters(in: .whitespaces)
                        : status
                    return spinnerPhrase(unbulleted) ?? "Working"
                }
                // Claude with a status line has no working footer either: its spinner row above
                // the box is what says the turn runs.
                return claudeSpinnerPhrase(nearestGlyphRowIn: above)
            }

            var bannerCandidate = text
            if let first = bannerCandidate.first, "⚠✗✘".contains(first) {
                bannerCandidate = String(bannerCandidate.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            let bannerPrefixes = [
                "Transcript saving is off",
                "Context left until auto-compact",
                "Context low",
                "Auto-update failed",
                "Press up to edit queued messages",
            ]
            if bannerPrefixes.contains(where: bannerCandidate.hasPrefix) {
                continue
            }

            if let phrase = spinnerPhrase(text) { return phrase }
            let cleaned = cleanLeadingSpinner(text)

            // Standalone action line ending in ellipsis or starting with an action verb
            let actionPrefixes = [
                "Thinking", "Generating", "Working", "Running", "Writing",
                "Reading", "Editing", "Searching", "Building", "Compiling",
                "Fetching", "Indexing", "Analyzing", "Checking", "Testing"
            ]
            if actionPrefixes.contains(where: { cleaned.hasPrefix($0) }) {
                if let parenIndex = cleaned.firstIndex(of: "(") {
                    let extracted = String(cleaned[..<parenIndex]).trimmingCharacters(in: .whitespaces)
                    if !extracted.isEmpty { return extracted }
                }
                if let doubleSpace = cleaned.range(of: "  ") {
                    let extracted = String(cleaned[..<doubleSpace.lowerBound]).trimmingCharacters(in: .whitespaces)
                    if !extracted.isEmpty { return extracted }
                }
                return cleaned
            }
            if (cleaned.hasSuffix("…") || cleaned.hasSuffix("...")) && !cleaned.isEmpty {
                return cleaned
            }
        }
        return footerSaysWorking ? "Working" : nil
    }

    private static let backgroundTerminals = try! NSRegularExpression(pattern: #"^\d+ background terminals? running\b"#)

    /// Whether Codex's footer says terminals it started are still running: the row it draws above
    /// the input box once a turn ends with one left ("1 background terminal running · /ps to
    /// view · /stop to close"). Only the rows near the input box are read, so the phrase quoted in
    /// output higher up is not taken for it.
    public static func hasBackgroundTerminals(in rows: [String]) -> Bool {
        rows.suffix(12).contains { backgroundTerminals.matches(visibleText($0)) }
    }

    /// Whether the screen is Codex's or Antigravity's folder-trust dialog: its question row, then
    /// its "yes" choice at the bottom of the screen. A question quoted in ordinary output has no
    /// choice under it, and a dialog left above a redrawn session has been answered.
    public static func isTrustPrompt(_ rows: [String]) -> Bool {
        let texts = rows.map { $0.trimmingCharacters(in: .whitespaces) }
        // Only the opening words: a narrow panel wraps the rest of the question onto other rows.
        guard let question = texts.lastIndex(where: { $0.hasPrefix("Do you trust the contents") }),
              let choice = texts[(question + 1)...].firstIndex(where: {
                  $0.contains("Yes, continue") || $0.contains("Yes, I trust this folder")
              })
        else { return false }
        // The dialog owns the bottom of the screen: Codex draws two rows under its choice and
        // Antigravity three, none of them an input box. A live session printing the dialog's text
        // has its own input box under it.
        let below = texts[(choice + 1)...]
        return below.count <= 3 && !below.contains(where: isPromptRow)
    }

    /// Whether a row redraws on its own while a turn runs — a working footer, a spinner row with a
    /// timer or token counter, or an animated Braille spinner. A screen signature leaves these
    /// out, so a ticking timer never looks like progress. A row led by a static glyph (Codex's
    /// "•", Claude Code's "⏺", Antigravity's "●") is ordinary output and counts. An elapsed-time
    /// counter trailing an otherwise-new row ("· 9s", "(12.4s)") is NOT filtered here — that
    /// swallowed one-shot output like "Ran 24 tests (12.4s)" too. `progressSignature` handles
    /// ticking counters instead, by normalizing time values.
    public static func isLiveMarkerRow(_ row: String) -> Bool {
        let text = visibleText(row)
        guard !text.isEmpty else { return false }
        if isWorkingFooter(text) { return true }
        if OpenCodeScreen.isProgressRow(text) { return true }
        if CrushScreen.isSpinnerRow(text) { return true }
        if text.contains("esc to interrupt") { return true }
        if hasSpinnerTokenCounter(text) { return true }
        // The same running-spinner shape without a token counter — the thinking-phase row
        // ("✳ Bunning… (2s · thinking with xhigh effort)") has none.
        if claudeSpinnerRowPhrase(text) != nil { return true }
        return text.unicodeScalars.contains { (0x2800...0x28FF).contains($0.value) }
    }

    /// A signature of `rows` for detecting a turn that has stopped producing anything new. Rows
    /// that redraw on their own are dropped, and elapsed-time shapes are normalized so a ticking
    /// clock ("· 9s" a second after "· 8s", or "(1m 46s)" a second after "(1m 45s)") reads as
    /// unchanged — but any other change, including a percentage, byte count, tally, an ETA
    /// counting down, or a size written with an "m" or "h" suffix, does not.
    public static func progressSignature(rows: [String]) -> String {
        let isFreebuff = FreebuffScreen.looksLikeFreebuff(rows)
        let kept = rows
            .filter { !isLiveMarkerRow($0) }
            .map { row in
                let normalized = normalizingElapsedTime(row)
                return isFreebuff ? bareElapsedFooter.replacingMatches(in: normalized, with: "#") : normalized
            }
        return String(kept.joined(separator: "\n").hashValue)
    }

    /// A clock reading in the two shapes this file's rows actually draw one in: right after an
    /// opening paren ("(12s", "(1m 46s)") or after a middot separator ("· 9s"). A bare number
    /// carrying a time-unit letter anywhere else — an ETA counting down, a size like "12m" of
    /// files — is a real value that changes, and normalizing it would read as no progress at all.
    private static let elapsedTime = try! NSRegularExpression(
        pattern: #"(?:(?<=\()|(?<=· ))\d+(\.\d+)?\s?(ms|s|m|h)(\s\d+(\.\d+)?\s?(ms|s|m|h))*\b"#
    )
    private static let bareElapsedFooter = try! NSRegularExpression(pattern: #"^\s*\d+(?:\.\d+)?s\s*$"#)

    /// `row` with each elapsed-time reading replaced by "#".
    static func normalizingElapsedTime(_ row: String) -> String {
        elapsedTime.replacingMatches(in: row, with: "#")
    }

    /// The phrase on a live spinner row: one carrying "(12s · esc to interrupt)" or a token
    /// counter, or one led by a spinner glyph (Braille included). nil for any other row.
    private static func spinnerPhrase(_ text: String) -> String? {
        let cleaned = cleanLeadingSpinner(text)
        if text.contains("esc to interrupt") || hasSpinnerTokenCounter(text) {
            if let parenIndex = cleaned.firstIndex(of: "(") {
                let extracted = String(cleaned[..<parenIndex]).trimmingCharacters(in: .whitespaces)
                if !extracted.isEmpty { return extracted }
            }
            if !cleaned.isEmpty { return cleaned }
        }
        guard cleaned != text, !cleaned.isEmpty else { return nil }
        if let parenIndex = cleaned.firstIndex(of: "(") {
            let extracted = String(cleaned[..<parenIndex]).trimmingCharacters(in: .whitespaces)
            if !extracted.isEmpty { return extracted }
        }
        if let doubleSpace = cleaned.range(of: "  ") {
            let extracted = String(cleaned[..<doubleSpace.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !extracted.isEmpty { return extracted }
        }
        return cleaned
    }

    /// A footer that only shows while a turn runs: Claude Code's "· esc to interrupt ·" (its
    /// spinner row instead ends "esc to interrupt)") or Antigravity's "esc to cancel".
    private static func isWorkingFooter(_ text: String) -> Bool {
        if text.hasPrefix("esc to cancel") { return true }
        // Codex, while it starts its tool servers, holds a submitted brief in the input box under
        // "Waiting for startup  · esc cancel", with no status row until the turn begins.
        if text.hasPrefix("Waiting for startup") && text.contains("esc cancel") { return true }
        return text.contains("esc to interrupt") && !text.contains("esc to interrupt)")
    }

    /// How many rows are skipped under Codex's status row: detail rows, a limit warning, and any
    /// wrapped continuation rows.
    private static let maxStatusDetailRows = 4

    /// Whether `row` is a detail or warning under Codex's status row: a "└" detail row or a "⚠"
    /// warning row. The queued-message rows ("↳") and every bulleted row are ordinary content.
    private static func isStatusDetail(_ row: String) -> Bool {
        guard let first = row.drop(while: { $0 == " " }).first else { return false }
        return first == "└" || first.unicodeScalars.first == "\u{26A0}"
    }

    /// Whether `row` continues the "└" row above it: a detail wrapped at a narrow width is indented
    /// under the text of the first row.
    private static func isDetailContinuation(_ row: String) -> Bool {
        row.hasPrefix("    ")
    }

    /// How many of `rows` (nearest the input box first) lie under the status row: the "└" detail
    /// rows or "⚠" warning rows, and the continuation rows nearest the box that wrap them, up to
    /// `maxStatusDetailRows`. Continuation rows count only when one of those sits above them, so an
    /// indented row that is anything else is not skipped.
    private static func statusDetailRowCount(in rows: ArraySlice<String>) -> Int {
        var count = 0
        for (offset, row) in rows.prefix(maxStatusDetailRows).enumerated() {
            if isStatusDetail(row) {
                count = offset + 1
            } else if !isDetailContinuation(row) {
                break
            }
        }
        return count
    }

    /// The glyphs that lead Claude Code's spinner row while a turn runs.
    private static let claudeSpinnerGlyphs: Set<Character> = ["·", "✢", "✳", "✶", "✻", "✽", "*"]

    /// The glyphs among those that lead ONLY Claude's spinner row — never ordinary prose or a
    /// markdown bullet the way "·" and "*" do. Only these are trusted to prove a running turn
    /// when the row's timer has no closing ")" at all (see `claudeSpinnerRowPhrase`).
    private static let unambiguousSpinnerGlyphs: Set<Character> = ["✢", "✳", "✶", "✻", "✽"]

    /// The phrase on a row shaped like Claude Code's live spinner: a spinner glyph, a phrase
    /// ending in "…", then a running timer — "✳ Bunning… (2s · thinking with xhigh effort)"
    /// gives "Bunning…". nil for a finished turn's "✻ Brewed for 18s" (no timer), or for a row
    /// led by anything else. Two of the glyphs, "·" and "*", also lead ordinary prose and
    /// markdown bullets, so a timer-shaped match alone isn't proof: what follows the timer's
    /// closing ")" decides. A real spinner row either ends right there, or — in linkC's narrow
    /// pane, same as `isStatusFurniture` already accounts for — gets cut off before the ")" ever
    /// appears; prose that merely contains "… (3s" keeps going past the ")" with more text, and
    /// that's the one case rejected: "* Loading… (3s) — finished" is rejected. A row with no ")"
    /// at all is pane-truncated same as a real spinner row would be, but only an unambiguous
    /// glyph is trusted there: "✳ Bunning… (12s · ↓ 417 toke" is accepted, but a truncated
    /// "· parsed 12 files… (12s" — ordinary output whose tail the pane cut off — is rejected,
    /// because that screen never changes again and would otherwise read as running forever.
    private static func claudeSpinnerRowPhrase(_ row: String) -> String? {
        guard let glyph = row.first, claudeSpinnerGlyphs.contains(glyph) else { return nil }
        let phrase = row.dropFirst().trimmingCharacters(in: .whitespaces)
        // Old-style spinner rows from before status lines end with "esc to interrupt)". When
        // we're reading the spinner row because of an idle prompt (no working footer), a row
        // still carrying that hint is one a redraw left behind from a finished turn: the input
        // box is idle now, so a stale spinner row above it must not read as running.
        if phrase.hasSuffix("esc to interrupt)") {
            return nil
        }
        guard let timer = spinnerTimerRange(in: phrase) else { return nil }
        if let closeParen = phrase[timer.lowerBound...].firstIndex(of: ")") {
            // A ")" that isn't the row's last character means text continues past the timer —
            // that's prose, not a spinner.
            if closeParen != phrase.index(before: phrase.endIndex) {
                return nil
            }
        } else if !unambiguousSpinnerGlyphs.contains(glyph) {
            // No ")" at all: the pane cut the row off before it printed one, same as a real
            // spinner row would be — but "·" and "*" lead ordinary prose too, so that alone
            // isn't proof for them.
            return nil
        }
        let words = phrase[..<timer.lowerBound].trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? nil : words + "…"
    }

    /// `claudeSpinnerRowPhrase` applied to the nearest glyph-led row above the input box — a
    /// finished turn's most recent non-spinner row (banner, effort badge, todo row, tool output)
    /// is passed over, so only the row closest to the box decides. `rows` holds visible text,
    /// nearest the input box first.
    private static func claudeSpinnerPhrase<Rows: Sequence>(nearestGlyphRowIn rows: Rows) -> String?
    where Rows.Element == String {
        guard let row = rows.first(where: { $0.first.map { claudeSpinnerGlyphs.contains($0) } ?? false }) else {
            return nil
        }
        return claudeSpinnerRowPhrase(row)
    }

    /// A row with box-drawing and block glyphs removed and surrounding whitespace trimmed.
    static func visibleText(_ row: String) -> String {
        let stripped = row.unicodeScalars.filter { !isBoxDrawing($0) }
        return String(String.UnicodeScalarView(stripped)).trimmingCharacters(in: .whitespaces)
    }

    private static func cleanLeadingSpinner(_ text: String) -> String {
        var t = text
        let spinnerChars: Set<Character> = [
            "✻", "✳", "*", "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏",
            "●", "○", "◐", "◑", "◒", "◓", "✦", "✧", "✨", "-", "|", "/", "\\"
        ]
        while let first = t.first {
            let isBraille = first.unicodeScalars.contains { (0x2800...0x28FF).contains($0.value) }
            if isBraille || spinnerChars.contains(first) || first.isWhitespace {
                t.removeFirst()
            } else {
                break
            }
        }
        return t
    }
}

private extension NSRegularExpression {
    /// The first match of the pattern in `text`, as a `String` range. Same result as
    /// `text.range(of: pattern, options: .regularExpression)`, without compiling the pattern again.
    func firstRange(in text: String) -> Range<String.Index>? {
        let found = rangeOfFirstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        guard found.location != NSNotFound else { return nil }
        return Range(found, in: text)
    }

    func matches(_ text: String) -> Bool {
        rangeOfFirstMatch(in: text, range: NSRange(text.startIndex..., in: text)).location != NSNotFound
    }

    /// `text` with every match replaced by `template`.
    func replacingMatches(in text: String, with template: String) -> String {
        stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}
