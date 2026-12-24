import AppKit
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
    private let onFocus: (() -> Void)?
    private let onClick: (() -> Void)?

    /// `takesFocus`: grab the keyboard when the terminal is attached here — the single pane does,
    /// a split's cells only for the focused pane. `onFocus`: told when a click (or anything else)
    /// gives this terminal the keyboard. `onClick`: told when the user clicks in it.
    public init(session: TerminalSession?, takesFocus: Bool = true, onFocus: (() -> Void)? = nil, onClick: (() -> Void)? = nil) {
        self.session = session
        self.takesFocus = takesFocus
        self.onFocus = onFocus
        self.onClick = onClick
    }

    public func makeNSView(context: Context) -> TerminalHostView {
        TerminalHostView(frame: .zero)
    }

    public func updateNSView(_ nsView: TerminalHostView, context: Context) {
        session?.terminalView.onFocus = onFocus
        session?.terminalView.onClick = onClick
        nsView.show(session?.terminalView, takesFocus: takesFocus)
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

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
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
    func show(_ view: NSView?, takesFocus: Bool = true) {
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
            tookFocus = false
            wantsFocus = takesFocus
        }
        if !takesFocus { tookFocus = false }
        giveFocus()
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
