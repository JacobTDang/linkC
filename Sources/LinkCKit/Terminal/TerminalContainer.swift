import AppKit
import QuartzCore
import SwiftTerm
import SwiftUI

/// SwiftUI bridge that hosts a session's live `LocalProcessTerminalView`: the selected one in the
/// single pane, a pane's own in a split cell.
///
/// Swapping the shown session only detaches/attaches views — it never destroys them — so
/// background terminals keep their process and scrollback fully alive while off screen.
public struct TerminalContainer: NSViewRepresentable {
    private let session: TerminalSession?
    private let takesFocus: Bool
    private let entrance: Motion.Entrance?
    private let onFocus: (() -> Void)?
    private let onClick: (() -> Void)?

    /// `takesFocus`: grab the keyboard when the terminal is attached here — the single pane does,
    /// a split's cells only for the focused pane. `entrance`: how a terminal that was not here comes in; nil
    /// shows it at once. `onFocus`: told when a click (or anything else)
    /// gives this terminal the keyboard. `onClick`: told when the user clicks in it.
    public init(session: TerminalSession?, takesFocus: Bool = true, entrance: Motion.Entrance? = nil,
                onFocus: (() -> Void)? = nil, onClick: (() -> Void)? = nil) {
        self.session = session
        self.takesFocus = takesFocus
        self.entrance = entrance
        self.onFocus = onFocus
        self.onClick = onClick
    }

    public func makeNSView(context: Context) -> TerminalHostView {
        TerminalHostView(frame: .zero)
    }

    public func updateNSView(_ nsView: TerminalHostView, context: Context) {
        session?.terminalView.onFocus = onFocus
        session?.terminalView.onClick = onClick
        nsView.show(session?.terminalView, takesFocus: takesFocus, entrance: entrance)
    }
}

/// A plain container that shows at most one terminal view at a time, sized to fill it.
public final class TerminalHostView: NSView {
    private weak var shown: NSView?
    /// The shown view should have the keyboard and does not yet: its pane takes focus, but the host
    /// had no window to give it in. `viewDidMoveToWindow` makes good on it.
    private var wantsFocus = false
    /// The keyboard has gone to the shown view since `takesFocus` last turned true.
    private var tookFocus = false
    /// The entrance of a view shown before the host had a window to draw it in.
    private var waitingEntrance: Motion.Entrance?
    private var lastSwitch: TimeInterval?
    var now: () -> TimeInterval = CACurrentMediaTime
    static let entranceKey = "entrance"

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true   // an entrance moves the terminal, never onto what is beside it
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Show `view` (or nothing). Detaching the previously shown terminal leaves it — and its
    /// PTY — fully alive; it is only removed from the view hierarchy until reselected. A terminal
    /// moves between hosts (its own tab, a split cell), so "shown last" is not "still here": a view
    /// another host has since taken is attached again, and one this host no longer holds is never
    /// pulled out of the host that does.
    ///
    /// `takesFocus` makes the view the window's first responder when it is attached here, and again
    /// when it flips from false to true while attached (a pane that becomes the focused one). A
    /// repeat with `takesFocus` still true never takes the keyboard back from another field. A host
    /// with no window yet, as a new grid cell is on its first update, takes the keyboard once it has one.
    func show(_ view: NSView?, takesFocus: Bool = true, entrance: Motion.Entrance? = nil) {
        if let view, shown === view, view.superview === self {
            fit(view)
            wantsFocus = takesFocus && !tookFocus
        } else {
            if let shown, shown !== view, shown.superview === self {
                shown.removeFromSuperview()
            }
            shown = view
            if let view {
                // `resizeSubviews` sizes it: by the mask, a view waiting in a host with no size yet would grow by the
                // host's whole size.
                view.autoresizingMask = []
                fit(view)
                addSubview(view)
            }
            enter(view == nil ? nil : entrance)
            tookFocus = false
            wantsFocus = takesFocus
        }
        if !takesFocus { tookFocus = false }
        giveFocus()
    }

    /// Core Animation draws the entrance, so a busy main thread cannot make it stutter; the view itself is in place,
    /// at its size and taking keys, throughout. A switch on the heels of another ends that one's and has none.
    private func enter(_ entrance: Motion.Entrance?) {
        let time = now()
        defer { lastSwitch = time }
        layer?.removeAnimation(forKey: Self.entranceKey)
        waitingEntrance = Motion.plays(at: time, last: lastSwitch) ? entrance : nil
        playEntrance()
    }

    private func playEntrance() {
        guard window != nil, let layer, let entrance = waitingEntrance else { return }
        waitingEntrance = nil
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = entrance.opacity
        fade.duration = Motion.enter
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        let move = CABasicAnimation(keyPath: "sublayerTransform")
        move.fromValue = NSValue(caTransform3D: start(of: entrance, in: layer))
        move.duration = Motion.arrive
        move.timingFunction = CAMediaTimingFunction(entrance.curve)
        let both = CAAnimationGroup()
        both.animations = [fade, move]
        both.duration = Motion.arrive
        // A layer new to the window is shown once before its animation begins: that frame is the entrance's first,
        // not a flash of the view fully drawn.
        both.fillMode = .backwards
        layer.add(both, forKey: Self.entranceKey)
    }

    /// Where `entrance` has what `layer` holds begin. That turns about the layer's anchor, which AppKit puts at a
    /// corner of its view, so the scaling is moved to the entrance's own pivot. This view is not flipped: down is less.
    private func start(of entrance: Motion.Entrance, in layer: CALayer) -> CATransform3D {
        let x = (entrance.pivot - layer.anchorPoint.x) * layer.bounds.width
        let y = (0.5 - layer.anchorPoint.y) * layer.bounds.height
        let scaled = CATransform3DTranslate(
            CATransform3DScale(CATransform3DMakeTranslation(x, y, 0), entrance.scaleX, entrance.scaleY, 1), -x, -y, 0)
        return CATransform3DConcat(scaled, CATransform3DMakeTranslation(entrance.x, -entrance.y, 0))
    }

    private func giveFocus() {
        guard wantsFocus, let shown, shown.superview === self, let window else { return }
        guard window.firstResponder === shown || window.makeFirstResponder(shown) else { return }   // refused: try again
        wantsFocus = false
        tookFocus = true
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        giveFocus()
        playEntrance()
    }

    /// Gives `view` the host's size. A host SwiftUI has just made has none yet, and a terminal keeps its own until
    /// then; one that already has the size is left alone, since a terminal draws all of itself for each one it is given.
    private func fit(_ view: NSView) {
        guard !bounds.isEmpty, view.frame != bounds else { return }
        view.frame = bounds
    }

    public override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        if let shown, shown.superview === self { fit(shown) }
    }

    public override func layout() {
        super.layout()
        if let shown, shown.superview === self { fit(shown) }
    }
}

private extension CAMediaTimingFunction {
    convenience init(_ curve: Motion.Curve) {
        self.init(controlPoints: Float(curve.x1), Float(curve.y1), Float(curve.x2), Float(curve.y2))
    }
}
