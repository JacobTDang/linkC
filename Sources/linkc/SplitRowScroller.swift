import AppKit
import LinkCKit
import SwiftUI

/// A pane a split's row is asked to scroll to. `serial` tells one asking from the next for the same pane.
struct SplitReveal: Equatable {
    let pane: String
    let serial: Int
}

/// Scrolls a split's row, from behind it in its scroll view: to a pane the user goes to, and by a sideways swipe
/// over any pane. It never scrolls by itself otherwise, so a row scrolled by hand stays where it was put.
struct SplitRowScroller: NSViewRepresentable {
    let tree: SplitTree
    let gap: Double
    /// The points of the row that show at once.
    let viewport: Double
    let length: Double
    let focused: String?
    let reveal: SplitReveal?
    let reduceMotion: Bool

    func makeNSView(context: Context) -> SplitRowView { SplitRowView() }
    func updateNSView(_ view: SplitRowView, context: Context) { view.update(self) }

    fileprivate var scrolls: Bool { length > viewport + 0.5 }

    fileprivate func span(of pane: String) -> ClosedRange<Double>? { tree.span(of: pane, length: length, gap: gap) }
}

/// The scroll view's own handling would leave a swipe over a terminal or a web page to that pane, so a local
/// monitor takes the sideways ones first (`SplitSwipe`), only while this row is in a window and does not fit it.
final class SplitRowView: NSView {
    private var row: SplitRowScroller?
    /// A pane to scroll to once the row has its new length and no mouse button is down: a row that moved under a
    /// pressed pointer would drag a text selection along.
    private var pending: (pane: String, animated: Bool)?
    private var monitor: Any?
    private var swipe = SplitSwipe()
    /// The swipe began over this row.
    private var isOverRow = false
    /// Steps of a swipe whose direction is not clear yet.
    private var held: [NSEvent] = []

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    fileprivate func update(_ next: SplitRowScroller) {
        let last = row
        row = next
        if let last {
            if next.reveal != last.reveal, let reveal = next.reveal {
                pending = (reveal.pane, !next.reduceMotion)
            } else if next.focused != last.focused {
                pending = next.focused.map { ($0, !next.reduceMotion) }
            } else if next.viewport != last.viewport || next.length != last.length, pending == nil,
                      let focused = last.focused, let span = last.span(of: focused),
                      SplitRow.shows(span, at: offset, viewport: last.viewport) {
                // The window changed: the pane the user works in stays in sight, if it was.
                pending = (focused, false)
            }
        } else {
            pending = (next.reveal?.pane ?? next.focused).map { ($0, false) }
        }
        needsLayout = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        settle()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseUp]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if event.type == .scrollWheel { return self.take(event) }
            // After the pane under the pointer has had the release.
            if self.pending != nil { DispatchQueue.main.async { [weak self] in self?.settle() } }
            return event
        }
        needsLayout = true
    }

    // MARK: Scrolling

    private var clip: NSClipView? { enclosingScrollView?.contentView }
    private var offset: Double { clip.map { Double($0.bounds.minX) } ?? 0 }

    /// Scrolls to the pending pane, or keeps the row filling its window. Waits while the row is not laid out at the
    /// length its panes' places are reckoned in.
    private func settle() {
        guard let row, let clip, abs(bounds.width - row.length) < 1 else { return }
        guard let pending, let span = row.span(of: pending.pane) else {
            self.pending = nil
            let kept = SplitRow.clamped(offset, viewport: row.viewport, length: row.length)
            if abs(kept - offset) > 0.5, NSEvent.pressedMouseButtons == 0 { scroll(clip, to: kept, animated: false) }
            return
        }
        guard NSEvent.pressedMouseButtons == 0 else { return }
        self.pending = nil
        let target = SplitRow.offset(showing: span, from: offset, viewport: row.viewport, length: row.length)
        if abs(target - offset) > 0.5 { scroll(clip, to: target, animated: pending.animated) }
    }

    /// A move of no duration also ends one still under way.
    private func scroll(_ clip: NSClipView, to x: Double, animated: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? Motion.enter : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            clip.animator().setBoundsOrigin(NSPoint(x: x, y: clip.bounds.minY))
        }
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    // MARK: Swipes

    /// The event for whoever is under the pointer; nil when the row took it, or keeps it until the swipe's
    /// direction is clear.
    private func take(_ event: NSEvent) -> NSEvent? {
        guard let row, row.scrolls, let clip else { return event }
        let phase = Self.phase(of: event)
        if phase == .began || phase == .wheel { isOverRow = isOver(event) }
        guard isOverRow else { return event }
        switch swipe.take(SplitSwipe.Step(phase: phase, deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY)) {
        case .held:
            held.append(event)
            return nil
        case .pane:
            let waiting = held
            held = []
            waiting.forEach { window?.sendEvent($0) }   // past the monitors: they have seen it
            return event
        case .row:
            let distance = (held + [event]).map(Self.distance).reduce(0, +)
            held = []
            pending = nil
            let target = SplitRow.clamped(offset - distance, viewport: row.viewport, length: row.length)
            if target != offset { scroll(clip, to: target, animated: false) }
            return nil
        }
    }

    /// Whether the pointer is on the row itself, not on something drawn over it.
    private func isOver(_ event: NSEvent) -> Bool {
        guard let scroll = enclosingScrollView, let content = window?.contentView, let frame = content.superview else { return false }
        return content.hitTest(frame.convert(event.locationInWindow, from: nil))?.isDescendant(of: scroll) == true
    }

    private static func phase(of event: NSEvent) -> SplitSwipe.Phase {
        if !event.momentumPhase.isEmpty { return .momentum }
        if event.phase.isEmpty { return .wheel }
        if !event.phase.isDisjoint(with: [.mayBegin, .began]) { return .began }
        return event.phase.isDisjoint(with: [.ended, .cancelled]) ? .going : .ended
    }

    /// Points a step moves the row by. A wheel without precise steps reports lines, taken as 40 points each.
    private static func distance(of event: NSEvent) -> Double {
        event.scrollingDeltaX * (event.hasPreciseScrollingDeltas ? 1 : 40)
    }
}
