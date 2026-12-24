import Foundation

/// The way to one of the user's messages on a full-screen Claude Code, a move at a time: each is chosen from what the
/// screen shows after the last. The program scrolls itself, takes wheel events that speed up in a burst, and goes to
/// the message its header names when that is clicked, so how far a move went is only known by looking.
///
/// It looks first for a message no other has the words of, the target or the nearest after it, and steps up from
/// there one message at a time.
struct PromptJump {
    enum Move: Equatable {
        /// That many wheel events: down the conversation, or up when negative.
        case wheel(Int)
        /// A click on the top row.
        case header
        case start
        case end
    }

    enum End: Equatable {
        case reached
        /// The conversation on screen does not hold it, or it could not be found.
        case gone
    }

    enum Step: Equatable {
        case move(Move)
        case ended(End)
    }

    private enum Phase {
        case seeking
        /// The end of the conversation was asked for: every message on screen is before `at`.
        case fromTheEnd
        /// Message `at` was at `row`, saying `text`, before the view went up a little; nil when none showed.
        case above(PromptScreen.Prompt?)
        /// The header was clicked, so that the row above the top belongs to the message before.
        case onTop
        case overTheTop
        /// The target was at `row`, and the view went down to bring it to `expected`.
        case raising(row: Int, expected: Int)
        case landed
    }

    private static let mostMoves = 90

    private let target: Int
    private let marks: [PromptMark]
    private let columns: Int
    /// The message to look for first; nil when no message from the target on has words of its own.
    private let anchor: Int?
    /// The message the walk up has reached.
    private var at: Int
    private var phase = Phase.seeking
    private var moves = 0
    private var previous: PromptScreen?
    private var events = 0
    /// The message at the top before the last wheel move; nil after a move that says nothing of the way.
    private var seen: Int?
    private var isUnderWay = false
    /// The most wheel events a move may have.
    private var longest = 200
    private var tries = 0
    /// How many moves in a row changed nothing. One is not the end: the first wheel event the other way is lost.
    private var still = 0

    init(target: Int, marks: [PromptMark], columns: Int) {
        self.target = target
        self.marks = marks
        self.columns = columns
        anchor = (target..<max(target, marks.count)).first {
            PromptScreen.candidates(for: marks[$0].firstRow, in: marks, columns: columns) == [$0]
        }
        at = anchor ?? marks.count
    }

    mutating func next(_ screen: PromptScreen) -> Step {
        moves += 1
        guard marks.indices.contains(target), moves <= Self.mostMoves else { return .ended(.gone) }
        defer { previous = screen }
        still = screen == previous ? still + 1 : 0
        let prompts = screen.prompts
        switch phase {
        case .seeking:
            return seek(screen)
        case .fromTheEnd:
            return walk(prompts, from: prompts.count)
        case .above(let old):
            if still == 1 { return .move(.wheel(-1)) }
            if still > 1 { return .ended(.gone) }
            let same = prompts.firstIndex { $0.row >= (old?.row ?? .max) && $0.text == old?.text }
            return walk(prompts, from: same ?? prompts.count)
        case .onTop:
            phase = .overTheTop
            return .move(.wheel(-1))
        case .overTheTop:
            if still == 1 { return .move(.wheel(-1)) }
            guard still == 0, prompts.first?.row == 0 else { return .ended(.gone) }
            return walk(prompts, from: 1)
        case .raising(let row, let expected):
            let found = prompts.filter { matches($0, target) }.min { abs($0.row - expected) < abs($1.row - expected) }
            if let found, found.row <= row {
                // The end of the conversation: it cannot go higher.
                return found.row == row ? .ended(.reached) : finish(at: found.row)
            }
            // Further than it was meant to go: up again.
            tries += 1
            guard tries < 4 else { return .ended(.gone) }
            phase = .raising(row: .max, expected: 1)
            return .move(.wheel(-1))
        case .landed:
            if let first = prompts.first, first.row <= 1, matches(first, target) { return .ended(.reached) }
            phase = .seeking
            at = anchor ?? marks.count
            return seek(screen)
        }
    }

    private func matches(_ prompt: PromptScreen.Prompt, _ index: Int) -> Bool {
        PromptScreen.candidates(for: prompt.text, in: marks, columns: columns).contains(index)
    }

    /// Towards the anchor, by as many events as the last move says it takes.
    private mutating func seek(_ screen: PromptScreen) -> Step {
        guard let anchor else {
            phase = .fromTheEnd
            return .move(.end)
        }
        let sighted = screen.prompts.enumerated().compactMap { position, prompt -> (position: Int, index: Int)? in
            let found = PromptScreen.candidates(for: prompt.text, in: marks, columns: columns)
            return found.count == 1 ? (position, found[0]) : nil
        }
        if let hit = sighted.first(where: { $0.index == anchor }) { return walk(screen.prompts, from: hit.position) }
        if still > 1 { return .ended(.gone) }
        if still == 1, events != 0 { return .move(.wheel(events)) }
        guard let here = sighted.first?.index else {
            // Nothing to tell where this is: on, and further.
            events = events == 0 ? -8 : max(-longest, min(longest, events * 2))
            return .move(.wheel(events))
        }
        let left = anchor - here
        if !isUnderWay {
            isUnderWay = true
            let fromEnd = marks.count - 1 - anchor
            if min(anchor, fromEnd) < abs(left) {
                events = 0
                seen = nil
                return .move(anchor < fromEnd ? .start : .end)
            }
        }
        var size: Int
        if let seen, events != 0, (seen < anchor) == (here > anchor) {
            if longest == 1 {
                // Between a row too far up and one too far down it is under the header, which names it a row late.
                // A few up, it shows below the header.
                events = -4
                self.seen = here
                return .move(.wheel(events))
            }
            // Past it: from now on no move is longer than half of the one that went past.
            longest = max(1, abs(events) / 2)
            size = longest
        } else if events != 0, let seen, seen != here, (events < 0) == (left < 0) {
            size = max(1, Int((Double(abs(events)) / Double(abs(seen - here)) * Double(abs(left))).rounded()))
        } else {
            size = max(abs(left) * 3, seen == here ? abs(events) * 2 : 0)
        }
        size = min(size, longest)
        seen = here
        events = left < 0 ? -size : size
        return .move(.wheel(events))
    }

    /// Up from message `at`, which is at `position` among the prompts on screen, or after them all.
    private mutating func walk(_ prompts: [PromptScreen.Prompt], from position: Int) -> Step {
        var position = position
        while at > target, position > 0 {
            position -= 1
            // One that is no mark, a command say, is passed over.
            if matches(prompts[position], at - 1) { at -= 1 }
        }
        if at == target { return finish(at: prompts[position].row) }
        guard let top = prompts.first, top.row == 0 else {
            phase = .above(prompts.first)
            return .move(.wheel(-1))
        }
        phase = .onTop
        return .move(.header)
    }

    /// The target is on screen, at `row`: brings it to the top, just below the header.
    private mutating func finish(at row: Int) -> Step {
        switch row {
        case 0:
            phase = .landed
            return .move(.header)
        case 1...2:
            return .ended(.reached)
        default:
            break
        }
        // Few enough events that each is still one row.
        let size = min(row - 1, 3)
        phase = .raising(row: row, expected: row - size)
        return .move(.wheel(size))
    }
}
