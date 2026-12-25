import AppKit
import LinkCKit
import SwiftUI

/// How far a split's row is scrolled, for what is drawn around it. Only the counts, the bar and the pane titles read
/// it, so a scroll redraws no pane.
@MainActor @Observable final class SplitRowPosition {
    private(set) var offset = 0.0
    /// The row moves, or did a moment ago.
    private(set) var isMoving = false
    @ObservationIgnored weak var scroller: SplitRowView?
    @ObservationIgnored private var settling: Task<Void, Never>?

    func scrolled(to offset: Double) {
        guard offset != self.offset else { return }
        self.offset = offset
        if !isMoving { isMoving = true }
        settling?.cancel()
        settling = Task { [weak self] in
            // It throws only when the row moved again, which starts the wait anew.
            guard (try? await Task.sleep(for: .seconds(Motion.linger))) != nil else { return }
            self?.isMoving = false
        }
    }
}

/// How many panes are out of sight at each end of the row, at the ends of its title line.
struct SplitRowCounts: View {
    /// What a count covers of the title line, from the window's edge.
    static let width: CGFloat = 34

    let row: SplitRowLayout
    let position: SplitRowPosition

    var body: some View {
        let hidden = row.hidden(at: position.offset)
        HStack(spacing: 0) {
            if hidden.left > 0 { count("‹ \(hidden.left)") }
            Spacer(minLength: 0)
            if hidden.right > 0 { count("\(hidden.right) ›") }
        }
        .allowsHitTesting(false)
    }

    private func count(_ text: String) -> some View {
        Text(text)
            .font(Theme.mono(Theme.smallSize))
            .foregroundStyle(Theme.textSecondary)
            .frame(width: Self.width, height: SplitPane.titleHeight)
            .background(Theme.surface)
    }
}

/// The scroll bar under a row that does not fit: the message rail turned on its side. A dash for each column, lit as
/// far as it is in view. A click on one scrolls to its pane; a drag scrolls the row. It is slim and dim until the row
/// moves or the pointer is on it, and grows within its own strip, so no pane gives way.
struct SplitRowBarView: View {
    static let height: CGFloat = 14
    /// How far past the ends of the dashes the bar takes the pointer.
    private static let reach: CGFloat = 6

    let row: SplitRowLayout
    let room: CGFloat
    let position: SplitRowPosition

    @State private var isOver = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let bar = SplitRowBar(row: row, room: room)
        let offset = position.offset
        let standsOut = isOver || position.isMoving
        SplitBarDashes(bar: bar, offset: offset, inset: Self.reach, prominence: standsOut ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: Motion.enter), value: standsOut)
            .overlay(SplitBarPointer(bar: bar, position: position, reach: Self.reach))
            .frame(width: bar.width + 2 * Self.reach, height: Self.height)
            .onHover { isOver = $0 }
            .frame(maxWidth: .infinity)
            .accessibilityElement()
            .accessibilityLabel("Panes")
            .accessibilityValue("\(bar.panes.count), \(row.hidden(at: offset).left) hidden on the left, \(row.hidden(at: offset).right) on the right")
            .accessibilityAdjustableAction { direction in
                let step = bar.row.length / Double(bar.panes.count)
                position.scroller?.move(to: offset + (direction == .increment ? step : -step))
            }
    }
}

/// The dashes, from slim and dim at `prominence` 0 to thicker and bright at 1.
private struct SplitBarDashes: View, @preconcurrency Animatable {
    let bar: SplitRowBar
    let offset: Double
    let inset: Double
    var prominence: Double

    var animatableData: Double {
        get { prominence }
        set { prominence = newValue }
    }

    var body: some View {
        let thickness = 2 + 2 * prominence, opacity = 0.55 + 0.45 * prominence, inset = inset
        Canvas { context, size in
            func fill(_ span: ClosedRange<Double>, _ color: Color) {
                context.fill(Path(roundedRect: CGRect(x: inset + span.lowerBound, y: (size.height - thickness) / 2,
                                                      width: span.upperBound - span.lowerBound, height: thickness),
                                  cornerRadius: thickness / 2),
                             with: .color(color.opacity(opacity)))
            }
            for dash in bar.panes.indices {
                fill(bar.span(ofDash: dash), Theme.textTertiary)
                if let lit = bar.lit(dash: dash, at: offset) { fill(lit, Theme.ui) }
            }
        }
    }
}

/// Takes the pointer for the bar. A view of its own, so that a swipe over the bar can be told from one over anything
/// else that is not the row (`SplitRowView`).
private struct SplitBarPointer: NSViewRepresentable {
    let bar: SplitRowBar
    let position: SplitRowPosition
    let reach: Double

    func makeNSView(context: Context) -> SplitBarPointerView { SplitBarPointerView() }
    func updateNSView(_ view: SplitBarPointerView, context: Context) {
        view.bar = bar
        view.position = position
        view.reach = reach
    }
}

final class SplitBarPointerView: NSView {
    fileprivate var bar: SplitRowBar?
    fileprivate var position: SplitRowPosition?
    fileprivate var reach = 0.0
    /// Where the button went down on the bar, and how far the row was scrolled then.
    private var press: (x: Double, offset: Double)?
    private var isDragging = false

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let position else { return }
        press = (place(of: event), position.offset)
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let bar, let press else { return }
        let x = place(of: event)
        // Past a click's jitter.
        isDragging = isDragging || abs(x - press.x) >= 3
        if isDragging { position?.scroller?.move(to: bar.offset(draggedFrom: press.x, to: x, startingAt: press.offset)) }
    }

    override func mouseUp(with event: NSEvent) {
        if let bar, let press, !isDragging { position?.scroller?.slide(to: bar.pane(at: press.x)) }
        press = nil
    }

    private func place(of event: NSEvent) -> Double {
        Double(convert(event.locationInWindow, from: nil).x) - reach
    }
}
