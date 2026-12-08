import AppKit
import LinkCKit
import Observation
import QuartzCore
import SwiftUI

/// The panel's content host. The body never moves the window; `WindowDragHandle` does, behind
/// the top rows.
final class PanelHostingView<Content: View>: NSHostingView<Content> {
    override var mouseDownCanMoveWindow: Bool { false }
}

/// Overriding `canBecomeKey` is REQUIRED: without it a borderless/utility panel refuses key
/// status and the embedded SwiftTerm terminal never receives keystrokes.
final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    /// Keep the whole panel on-screen — you can't drag it off any edge. AppKit calls this on every
    /// move/resize; we clamp the frame to the screen's visible area (below AppKit's default, which
    /// only keeps the title bar reachable).
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        var r = super.constrainFrameRect(frameRect, to: screen)
        guard let visible = (screen ?? self.screen ?? NSScreen.main)?.visibleFrame else { return r }
        if r.width <= visible.width {
            if r.maxX > visible.maxX { r.origin.x = visible.maxX - r.width }
            if r.minX < visible.minX { r.origin.x = visible.minX }
        }
        if r.height <= visible.height {
            if r.maxY > visible.maxY { r.origin.y = visible.maxY - r.height }
            if r.minY < visible.minY { r.origin.y = visible.minY }
        }
        return r
    }
}

/// Owns the menu-bar `NSStatusItem` and the `StatusPanel` that hosts `PanelView` on a solid
/// surface, replacing SwiftUI's `MenuBarExtra(.window)` so we control the panel's position and
/// size.
///
/// Placement: a compact rectangle stuck in the screen's top-right corner. One consistent size
/// regardless of selection: the user's dragged size (persisted) or a small, short default. Movable
/// (drag the top) and resizable (drag edges), always clamped fully on-screen. The window decides
/// `panelVisible`, through `PanelPresence`.
@MainActor
final class StatusPanelController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let statusItem: NSStatusItem
    private var panel: StatusPanel!
    private var presence: PanelPresence!
    private var visibleObservation: NSKeyValueObservation?
    private var spaceObserver: (any NSObjectProtocol)?
    private var occlusionObserver: (any NSObjectProtocol)?

    /// The selection value the panel width currently reflects. Guards the selection handler so
    /// that unrelated model changes (e.g. running/waiting counts) don't re-trigger it — only a
    /// genuine `selectedId` transition resizes or auto-opens the panel.
    private var lastSelectedId: String?

    /// The display `present` last put the panel on. A move off it is the user's choice only while
    /// it is still connected; otherwise macOS is evacuating an unplugged monitor.
    private var placedDisplayID: UInt32?

    /// Width: the user's persisted size, widened for the sidebar split while a session is
    /// selected. Height derives from the persisted size too.
    private let panelMinSize = CGSize(width: 340, height: 220)
    /// Comfortable width for the split (sidebar + terminal). Selection grows the panel to
    /// this when it's too narrow for the split; it never shrinks the panel.
    private let splitTargetWidth: CGFloat = 760
    /// Gap below the menu bar / in from the screen edge.
    private let edgeGap: CGFloat = 8

    private enum SizeKey {
        static let width = "StatusPanel.width"
        static let height = "StatusPanel.height"
    }

    private static let panelDisplayIDKey = "LinkCPanelDisplayID"

    init(model: AppModel) {
        self.model = model
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        setupStatusItem()
        setupPanel()
        model.panelFrame = { [weak self] in self?.panel.frame }
        syncFromModel()      // seed the button title + lastSelectedId
        observeModel()
    }

    // MARK: - Setup

    private func setupStatusItem() {
        guard let button = statusItem.button else { return }
        let image = NSImage(systemSymbolName: "square.stack.3d.up.fill", accessibilityDescription: "linkC")
        image?.isTemplate = true
        button.image = image
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(togglePanel)
    }

    private func setupPanel() {
        let panel = StatusPanel(
            contentRect: NSRect(origin: .zero, size: CGSize(width: 960, height: 540)),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = ""
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = false    // drag the top to MOVE; drag edges/corners to RESIZE
        panel.level = .floating
        panel.hidesOnDeactivate = false        // stays open while the user works elsewhere
        panel.becomesKeyOnlyIfNeeded = false   // full key so the terminal gets keystrokes
        panel.isReleasedWhenClosed = false     // reuse the same panel across show/hide
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.minSize = panelMinSize

        // A clear window behind a rounded, opaque surface view: the window's shape is the view's.
        // Hiding the traffic lights (not just mini/zoom) keeps it clean while
        // `.titled` + `canBecomeKey` still let the terminal take keystrokes.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        // Solid, opaque near-black. The window keeps a corner radius as its shape; everything inside is square.
        let surface = SolidSurfaceView()
        surface.layer?.cornerRadius = Theme.panelRadius
        surface.layer?.masksToBounds = true
        surface.layer?.borderWidth = 1
        Theme.follow { [weak surface] in surface?.layer?.borderColor = NSColor(Theme.hairline).cgColor }

        let hosting = PanelHostingView(rootView: PanelView(model: model))
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = surface.bounds
        surface.addSubview(hosting)

        panel.contentView = surface
        panel.delegate = self
        self.panel = panel

        let model = self.model
        let presence = PanelPresence(
            isOrderedIn: { panel.isVisible },
            isOnActiveSpace: { panel.isOnActiveSpace },
            publish: { model.panelVisible = $0 }
        )
        self.presence = presence

        // The controller lives as long as the app, so these observers are never removed.
        // KVO reports a passing ordered-out inside makeKeyAndOrderFront; after the hop the window has settled.
        visibleObservation = panel.observe(\.isVisible, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.presence.windowStateChanged()
                }
            }
        }

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.presence.windowStateChanged()
            }
        }

        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.presence.windowStateChanged()
            }
        }
    }

    // MARK: - Toggle / show / hide

    @objc func togglePanel() {
        if presence.isPresent {
            hide()
        } else {
            present(activating: true)
        }
    }

    /// Show the panel pinned to the top-right side of the screen, sized for the current
    /// selection. Used both by the icon toggle and programmatically (e.g. a notification click
    /// that focuses a session while the panel is hidden). A fresh appearance settles in with a
    /// short fade + drop from the menu bar; re-presenting an already-visible panel (or Reduce
    /// Motion) skips the motion.
    func present(activating: Bool) {
        let (target, displayID) = anchoredFrame()
        // Placed before the frame changes, so this call's own moves never read as the user's.
        placedDisplayID = displayID
        if rememberedPanelScreenID() == nil, let displayID { savePanelScreen(displayID) }
        let wasVisible = panel.isVisible
        presence.willPresent()
        if activating { NSApp.activate(ignoringOtherApps: true) }
        if wasVisible || reduceMotion {
            // Through a zero-length animation, which replaces a hide's fade still running; a direct
            // setFrame would let that fade's move finish and leave the panel off its anchor.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                panel.animator().alphaValue = 1
                panel.animator().setFrame(target, display: false)
            }
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.alphaValue = 0
            panel.setFrame(target.offsetBy(dx: 0, dy: 10), display: false)   // start just above
            panel.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(target, display: true)
            }
        }
        focusTerminalIfNeeded()
    }

    func hide() {
        presence.willHide()
        guard panel.isVisible, !reduceMotion else {
            panel.orderOut(nil)
            presence.didFinishHide()
            panel.alphaValue = 1
            return
        }
        let resting = panel.frame
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(resting.offsetBy(dx: 0, dy: 6), display: true)
        }, completionHandler: { [weak self] in
            // AppKit calls this on the main thread; the closure just isn't annotated.
            MainActor.assumeIsolated {
                guard let self else { return }
                // A present() during the fade wins: it already re-showed the panel at full alpha.
                guard !self.presence.isPresent else { return }
                self.panel.orderOut(nil)
                self.presence.didFinishHide()
                self.panel.alphaValue = 1
                self.panel.setFrame(resting, display: false)
            }
        })
    }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // MARK: - Model observation

    /// Re-registering `@Observable` tracking: SwiftUI drives `PanelView`, but this AppKit
    /// controller needs to react to selection and count changes too. The closure fires once
    /// per change (on will-set), so we hop to the next tick — where the new values are visible
    /// — and re-arm.
    private func observeModel() {
        withObservationTracking {
            _ = model.selectedId
            _ = model.attentionCount
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.syncFromModel()
                self.observeModel()
            }
        }
    }

    private func syncFromModel() {
        updateStatusIcon()
        let current = model.selectedId
        if current != lastSelectedId {
            let previous = lastSelectedId
            lastSelectedId = current
            selectionDidChange(from: previous, to: current)
        }
    }

    /// A session was selected. If the panel is on screen, raise it + focus its terminal; if not (a
    /// programmatic focus, e.g. a notification click, or the panel left on another Space), open it to
    /// reveal the session. Only the nil→selected transition widens for the split — switching between
    /// sessions must not resize (in narrow mode the sidebar itself is the switcher and a resize would
    /// swap it away).
    private func selectionDidChange(from previous: String?, to id: String?) {
        guard id != nil else { return }
        if presence.isPresent {
            panel.makeKeyAndOrderFront(nil)   // raise on programmatic focus
            focusTerminalIfNeeded()
            if previous == nil { ensureSplitWidth() }
        } else {
            present(activating: true)         // panelSize() already accounts for the selection
        }
    }

    /// Grow a too-narrow panel leftward (top-right stays anchored) so the split fits. Only
    /// ever widens — and only below the split's breakpoint, so a user who deliberately keeps
    /// the panel between the breakpoint and the target is left alone.
    private func ensureSplitWidth() {
        guard panel.frame.width < ShellLayout.stackBreakpoint else { return }
        var frame = panel.frame
        frame.origin.x = frame.maxX - splitTargetWidth
        frame.size.width = splitTargetWidth
        frame = clampToScreen(frame)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(frame, display: true)
        }
    }

    /// The menu-bar icon: tinted the accent (orange) while any session wants you — blocked,
    /// errored, or finished and not yet seen — otherwise the default template colour that
    /// follows the menu bar. No count text.
    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        button.title = ""
        button.imagePosition = .imageOnly
        button.contentTintColor = model.attentionCount > 0
            ? NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)   // accent coral
            : nil
    }

    // MARK: - Sizing

    /// The user's persisted (dragged) size, else a small, short default — never below the min.
    /// While a session is selected the width grows to fit the sidebar split, but only when the
    /// persisted width would not fit the split at all — a deliberately kept width between the
    /// breakpoint and the target is honored.
    private func panelSize() -> CGSize {
        let defaultWidth: CGFloat = 480
        let defaultHeight: CGFloat = 300
        let w = UserDefaults.standard.double(forKey: SizeKey.width)
        let h = UserDefaults.standard.double(forKey: SizeKey.height)
        var width = max(w > 0 ? w : defaultWidth, panelMinSize.width)
        // With a terminal open the pane splits into sidebar + terminal — a fresh present
        // starts wide enough for it. A user-dragged size wins when it's already wider.
        if model.selectedId != nil, width < ShellLayout.stackBreakpoint { width = splitTargetWidth }
        return CGSize(
            width: width,
            height: max(h > 0 ? h : defaultHeight, panelMinSize.height)
        )
    }

    /// A rectangle stuck in the chosen screen's top-right corner — right + top edges pinned to the
    /// corner, just inside the menu bar. The last screen wins while it remains connected. Returns
    /// the chosen display too, nil when there is no screen at all.
    private func anchoredFrame() -> (frame: NSRect, displayID: UInt32?) {
        let size = panelSize()
        let screens = NSScreen.screens
        let pickedID = PanelScreenChoice.pick(
            remembered: rememberedPanelScreenID(),
            connected: screens.compactMap(\.displayID),
            underMouse: screenUnderMouse()?.displayID,
            statusItem: statusItemScreen()?.displayID
        )
        guard let pickedID, let screen = screens.first(where: { $0.displayID == pickedID }) else {
            NSLog("linkC: no screen available for the status panel")
            return (NSRect(origin: panel.frame.origin, size: size), nil)
        }
        let visible = screen.visibleFrame
        let rightX = visible.maxX - edgeGap    // stuck in the top-right corner, not under the icon
        let topY = visible.maxY - edgeGap
        let frame = clampToScreen(NSRect(x: rightX - size.width, y: topY - size.height, width: size.width, height: size.height))
        return (frame, pickedID)
    }

    private func rememberedPanelScreenID() -> UInt32? {
        (UserDefaults.standard.object(forKey: Self.panelDisplayIDKey) as? NSNumber)?.uint32Value
    }

    private func savePanelScreen(_ displayID: UInt32) {
        UserDefaults.standard.set(NSNumber(value: displayID), forKey: Self.panelDisplayIDKey)
    }

    /// Tracks where the panel really is; a user's move off the placed display is also remembered.
    private func notePanelMoved() {
        let move = PanelScreenChoice.afterMove(
            to: screenContainingMost(panel.frame)?.displayID,
            placed: placedDisplayID,
            connected: NSScreen.screens.compactMap(\.displayID)
        )
        if let save = move.save { savePanelScreen(save) }
        placedDisplayID = move.placed
    }

    private func screenUnderMouse() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(location) }
    }

    /// The status-item icon's rect in screen coordinates (nil if it has no window yet — e.g. it's
    /// in the menu-bar overflow).
    private func iconScreenRect() -> NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private func statusItemScreen() -> NSScreen? {
        guard let icon = iconScreenRect() else { return nil }
        return NSScreen.screens.first { $0.frame.intersects(icon) }
    }

    /// Keep a frame fully within its screen's visible area. Prefers holding the top and right
    /// edges (the anchor), shifting only when it would otherwise spill off screen.
    private func clampToScreen(_ frame: NSRect) -> NSRect {
        guard let screen = screenContainingMost(frame) ?? NSScreen.main ?? NSScreen.screens.first else {
            NSLog("linkC: no screen available to constrain the status panel")
            return frame
        }
        let visible = screen.visibleFrame
        var f = frame
        if f.maxX > visible.maxX { f.origin.x = visible.maxX - f.width }
        if f.minX < visible.minX { f.origin.x = visible.minX }
        if f.maxY > visible.maxY { f.origin.y = visible.maxY - f.height }
        if f.minY < visible.minY { f.origin.y = visible.minY }
        return f
    }

    private func screenContainingMost(_ frame: NSRect) -> NSScreen? {
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let overlap = screen.frame.intersection(frame)
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestScreen = screen
            }
        }
        return bestScreen
    }

    // MARK: - Terminal focus

    /// Nudge the selected terminal to first responder. `TerminalHostView` already does this
    /// when SwiftUI (re)attaches the view, but re-showing an already-attached terminal after a
    /// hide won't re-run that path, so make it explicit.
    private func focusTerminalIfNeeded() {
        guard model.selectedId != nil else { return }
        DispatchQueue.main.async { [weak self] in
            // A terminal that lives in a window has no live view in the panel to take the keyboard.
            guard let self, self.panel.isVisible, let id = self.model.selectedId, self.model.host(of: id) == nil,
                  let terminalView = self.model.selectedTerminal?.terminalView else { return }
            self.panel.makeFirstResponder(terminalView)
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        // Nothing in linkC closes the panel (the menus SwiftUI builds have no Close item, so ⌘W does not), but
        // if something does, it leaves the screen like a hide, held off screen by the hide-in-flight flag until
        // the next present() clears it.
        presence.willHide()
        model.flushStateToDisk()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        // User drags fire this (programmatic frame changes don't). Persist the size so it becomes
        // the consistent default on the next open.
        UserDefaults.standard.set(Double(panel.frame.width), forKey: SizeKey.width)
        UserDefaults.standard.set(Double(panel.frame.height), forKey: SizeKey.height)
    }

    func windowDidMove(_ notification: Notification) {
        notePanelMoved()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        notePanelMoved()
    }
}

/// The opaque surface behind the panel and the torn-off windows: the theme's background, near-black in linkC's
/// own, and the light or dark look of the system that suits it.
@MainActor
final class SolidSurfaceView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        Theme.follow { [weak self] in
            self?.layer?.backgroundColor = Theme.surfaceNS.cgColor
            self?.appearance = NSAppearance(named: Theme.appearanceName)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("SolidSurfaceView is built in code only")
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
