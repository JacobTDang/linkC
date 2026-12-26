import AppKit
import LinkCKit
import SwiftUI

/// A pane a split's row is asked to scroll to. `serial` tells one asking from the next for the same pane.
struct SplitReveal: Equatable {
    let pane: String
    let serial: Int
}

/// Scrolls a split's row, from behind it in its scroll view: to a pane the user goes to, by a sideways swipe over
/// any pane, as its bar asks, and under a divider held at its window's edge. It never scrolls by itself otherwise, so a row scrolled by hand stays where it was put.
struct SplitRowScroller: NSViewRepresentable {
    let row: SplitRowLayout
    let position: SplitRowPosition
    let focused: String?
    let reveal: SplitReveal?
    let reduceMotion: Bool

    func makeNSView(context: Context) -> SplitRowView { SplitRowView() }
    func updateNSView(_ view: SplitRowView, context: Context) { view.update(self) }
}

/// The scroll view's own handling would leave a swipe over a terminal or a web page to that pane, so a local
/// monitor takes the sideways ones first (`SplitSwipe`), only while this row is in a window and does not fit it.
final class SplitRowView: NSView {
    private var asked: SplitRowScroller?
    private var row: SplitRowLayout? { asked?.row }
    /// The clip view whose scrolling is reported to `SplitRowPosition`.
    private weak var followed: NSClipView?
    /// A pane to scroll to once the row has its new length and no mouse button is down: a row that moved under a
    /// pressed pointer would drag a text selection along.
    private var pending: (pane: String, animated: Bool)?
    private var monitor: Any?
    private var swipe = SplitSwipe()
    /// The swipe began over this row.
    private var isOverRow = false
    /// Steps of a swipe whose direction is not clear yet.
    private var held: [NSEvent] = []
    /// The divider being dragged sideways: how far the row was scrolled when it was taken, how far the pointer went
    /// since, and what sizes its pane.
    private var grab: (start: Double, distance: Double, size: (Double) -> Void)?
    private var pulling: Timer?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    fileprivate func update(_ next: SplitRowScroller) {
        let last = asked
        asked = next
        next.position.scroller = self
        if let last {
            if next.reveal != last.reveal, let reveal = next.reveal {
                pending = (reveal.pane, !next.reduceMotion)
            } else if next.focused != last.focused {
                pending = next.focused.map { ($0, !next.reduceMotion) }
            } else if grab == nil, next.row.viewport != last.row.viewport || next.row.length != last.row.length, pending == nil,
                      let focused = last.focused, last.row.shows(focused, at: offset) {
                // The window changed: the pane the user works in stays in sight, if it was.
                pending = (focused, false)
            }
        } else {
            // The pane last asked for may have left the split since.
            let asked = next.reveal.flatMap { next.row.span(of: $0.pane) == nil ? nil : $0.pane }
            pending = (asked ?? next.focused).map { ($0, false) }
        }
        needsLayout = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        follow()
        settle()
    }

    /// The window's edge was dragged: that takes the release of the button, which `settle` waits for.
    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return endDrag() }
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

    /// Scrolls to `pane` as when the user goes to it, without giving it the focus.
    func slide(to pane: String) {
        pending = (pane, asked?.reduceMotion == false)
        settle()
    }

    func move(to offset: Double) {
        guard let row, let clip else { return }
        pending = nil
        let target = row.clamped(offset)
        if target != self.offset { scroll(clip, to: target, animated: false) }
    }

    // MARK: Dividers

    /// A divider of the row was dragged `distance` points from where it was taken. `size` gets how far that is along the
    /// row, now and each time the row scrolls on under a pointer held at the window's edge.
    func drag(by distance: Double, size: @escaping (Double) -> Void) {
        let start = grab?.start ?? offset
        grab = (start, distance, size)
        size(distance + offset - start)
        guard pulling == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.pull() } }
        RunLoop.main.add(timer, forMode: .common)
        pulling = timer
    }

    func endDrag() {
        pulling?.invalidate()
        pulling = nil
        grab = nil
    }

    /// The row has room to scroll past its end during a drag (`SplitPane`), which the pane being sized then fills.
    private func pull() {
        guard let grab, let row, let clip, let window else { return }
        let x = clip.convert(window.mouseLocationOutsideOfEventStream, from: nil).x - clip.bounds.minX - row.margin
        let step = row.pull(at: x, moved: grab.distance)
        let target = max(0, offset + step)
        guard target != offset else { return }
        scroll(clip, to: target, animated: false)
        grab.size(grab.distance + offset - grab.start)
    }

    /// Reports every scroll from here on, whatever makes it.
    private func follow() {
        guard let clip, clip !== followed else { return }
        NotificationCenter.default.removeObserver(self)
        followed = clip
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: clip)
        scrolled()
    }

    @objc private func scrolled() { asked?.position.scrolled(to: offset) }

    private var clip: NSClipView? { enclosingScrollView?.contentView }
    private var offset: Double { clip.map { Double($0.bounds.minX) } ?? 0 }

    /// Scrolls to the pending pane, or keeps the row filling its window. Waits while the row is not laid out at the
    /// length its panes' places are reckoned in.
    private func settle() {
        guard let row, let clip, abs(bounds.width - row.length) < 1 else { return }
        guard let pending, let target = row.offset(showing: pending.pane, from: offset) else {
            self.pending = nil
            let kept = row.clamped(offset)
            if abs(kept - offset) > 0.5, grab == nil, NSEvent.pressedMouseButtons == 0 { scroll(clip, to: kept, animated: false) }
            return
        }
        guard NSEvent.pressedMouseButtons == 0 else { return }
        self.pending = nil
        if abs(target - offset) > 0.5 { scroll(clip, to: target, animated: pending.animated) }
    }

    /// A move of no duration also ends one still under way.
    private func scroll(_ clip: NSClipView, to x: Double, animated: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? Motion.slide : 0
            // Off at once and to a gentle stop, never past it.
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.7, 0.2, 1)
            clip.animator().setBoundsOrigin(NSPoint(x: x, y: clip.bounds.minY))
        }
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    // MARK: Swipes

    /// The event for whoever is under the pointer; nil when the row took it, or keeps it until the swipe's
    /// direction is clear.
    private func take(_ event: NSEvent) -> NSEvent? {
        guard let row, row.scrolls else { return event }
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
            move(to: offset - distance)
            return nil
        }
    }

    /// Whether the pointer is on the row itself or its bar, not on something drawn over it.
    private func isOver(_ event: NSEvent) -> Bool {
        guard let scroll = enclosingScrollView, let content = window?.contentView, let frame = content.superview else { return false }
        let hit = content.hitTest(frame.convert(event.locationInWindow, from: nil))
        return hit is SplitBarPointerView || hit?.isDescendant(of: scroll) == true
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
