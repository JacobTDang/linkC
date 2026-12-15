import AppKit
import LinkCKit
import SwiftUI

/// A running browser: the picker and the bar over the shown page's screencast, which takes the user's
/// mouse and keys. The DevTools socket is open only while this shows: the panel hides without taking its
/// views away, so a hidden panel, or a window that cannot be seen, closes it too.
struct BrowserScreen: View {
    let model: AppModel
    let root: String
    let port: Int

    @State private var viewer = BrowserViewer()
    /// Why the socket could not be found; the viewer reports a socket that dropped once open.
    @State private var socketError: String?
    /// Bumped by `reconnect`, to connect again.
    @State private var attempt = 0
    /// Whether the window this is in can be seen; false until it says.
    @State private var windowVisible = false
    @Environment(\.displayScale) private var displayScale
    /// The panel's own visibility; true outside the panel, where the window's decides.
    @Environment(\.panelVisible) private var panelVisible

    private var shown: Bool { panelVisible && windowVisible }

    var body: some View {
        VStack(spacing: 0) {
            BrowserBar(viewer: viewer, labels: labels)
            if let error = viewer.lastError {
                Text(error)
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(Theme.error)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Theme.errorWash)
            }
            GeometryReader { geometry in
                page
                    .task(id: "\(port)#\(attempt)#\(shown)") {
                        if shown {
                            await connect(size: geometry.size)
                        } else {
                            viewer.disconnect()
                        }
                    }
                    .onChange(of: geometry.size) { _, size in
                        viewer.resize(screencast: BrowserGeometry.screencastSize(pane: size, scale: displayScale))
                    }
            }
        }
        .background(WindowVisibilityReader { windowVisible = $0 })
        .onDisappear { viewer.disconnect() }
    }

    @ViewBuilder private var page: some View {
        if let socketError {
            BrowserMessage(text: socketError, retry: reconnect)
        } else if case .failed(let reason) = viewer.connection {
            BrowserMessage(text: reason, retry: reconnect)
        } else if let frame = viewer.frame {
            BrowserCanvas(viewer: viewer, frame: frame)
        } else if viewer.targets.isEmpty {
            BrowserMessage(text: "No pages open. A page an agent opens shows here.")
        } else {
            BrowserMessage(text: "Waiting for the page…")
        }
    }

    /// Each page's picker entry: the sessions whose agents have it, and its title.
    private var labels: [String: String] {
        let owners = model.browsers.owners(in: root)
        let titles = model.sessionTitles
        return Dictionary(uniqueKeysWithValues: viewer.targets.map { target in
            let owner = BrowserTargetLabel.owner(of: target.id, owners: owners, titles: titles)
            let title = target.title.isEmpty ? target.url : target.title
            return (target.id, "\(owner) — \(title)")
        })
    }

    private func reconnect() {
        socketError = nil
        attempt += 1
    }

    private func connect(size: CGSize) async {
        socketError = nil
        do {
            let socket = try await model.browsers.browserSocket(port: port)
            guard !Task.isCancelled else { return }
            viewer.connect(transport: DevToolsConnection(url: socket),
                           screencast: BrowserGeometry.screencastSize(pane: size, scale: displayScale))
        } catch is CancellationError {
            return
        } catch {
            socketError = "Chrome on port \(port) did not give its DevTools socket — \(error.localizedDescription)"
        }
    }
}

/// The picker, back, forward, reload, the address and `driving`.
private struct BrowserBar: View {
    let viewer: BrowserViewer
    let labels: [String: String]

    @State private var address = ""
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 6) {
            picker
            TUITextButton(label: "←", help: "Back") { viewer.goBack() }
            TUITextButton(label: "→", help: "Forward") { viewer.goForward() }
            TUITextButton(label: "⟳", help: "Reload") { viewer.reload() }
            TextField("Address", text: $address)
                .textFieldStyle(.plain)
                .font(Theme.mono(Theme.smallSize))
                .focused($editing)
                .onSubmit { viewer.navigate(to: address) }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Theme.raised)
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                Text("driving")
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(Theme.attention)
                    .opacity(viewer.isDriving ? 1 : 0)
                    .help("Your input reached the page in the last 3 seconds")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Theme.surface)
        .disabled(viewer.selected == nil)
        .onChange(of: viewer.url, initial: true) { _, url in
            if !editing { address = url }
        }
    }

    private var picker: some View {
        Menu {
            ForEach(viewer.targets) { target in
                Button(labels[target.id] ?? target.title) { viewer.select(target.id) }
            }
        } label: {
            Text(viewer.selected.flatMap { labels[$0] } ?? "No page")
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 260)
        .help("The page to show")
        .disabled(viewer.targets.isEmpty)
    }
}

/// The screencast frame, scaled to fit and centred, taking the mouse and keys for the page.
private struct BrowserCanvas: NSViewRepresentable {
    let viewer: BrowserViewer
    let frame: BrowserViewer.Frame

    func makeNSView(context: Context) -> BrowserCanvasView {
        let view = BrowserCanvasView()
        view.viewer = viewer
        return view
    }

    func updateNSView(_ view: BrowserCanvasView, context: Context) {
        view.viewer = viewer
        view.show(frame.jpeg)
    }
}

final class BrowserCanvasView: NSView {
    weak var viewer: BrowserViewer?
    private var shown: Data?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = Theme.surfaceNS.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func show(_ jpeg: Data) {
        guard jpeg != shown else { return }
        shown = jpeg
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        layer?.contents = image
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        send(.pressed, event, .left)
    }

    override func mouseUp(with event: NSEvent) { send(.released, event, .left) }
    override func mouseDragged(with event: NSEvent) { send(.moved, event, .left) }
    override func mouseMoved(with event: NSEvent) { send(.moved, event, .none) }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        send(.pressed, event, .right)
    }

    override func rightMouseUp(with event: NSEvent) { send(.released, event, .right) }
    override func rightMouseDragged(with event: NSEvent) { send(.moved, event, .right) }

    override func scrollWheel(with event: NSEvent) {
        // Lines, for a wheel without precise deltas, at Chrome's 40 pixels each.
        let scale = event.hasPreciseScrollingDeltas ? 1.0 : 40.0
        viewer?.wheel(at: convert(event.locationInWindow, from: nil), pane: bounds.size,
                      deltaX: -event.scrollingDeltaX * scale, deltaY: -event.scrollingDeltaY * scale)
    }

    private func send(_ kind: BrowserViewer.MouseKind, _ event: NSEvent, _ button: BrowserViewer.MouseButton) {
        viewer?.mouse(kind, at: convert(event.locationInWindow, from: nil), pane: bounds.size, button: button,
                      clicks: kind == .moved ? 0 : event.clickCount, modifiers: Self.modifiers(event))
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        if let key = Self.special[event.keyCode] {
            viewer?.key(key.text == nil ? .rawDown : .down, key: key.key, code: key.key, keyCode: key.code,
                        text: key.text, modifiers: Self.modifiers(event))
        } else if event.modifierFlags.intersection([.command, .control]).isEmpty,
                  let text = event.characters, !text.isEmpty {
            viewer?.insertText(text)
        } else {
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        guard let key = Self.special[event.keyCode] else { return super.keyUp(with: event) }
        viewer?.key(.up, key: key.key, code: key.key, keyCode: key.code, text: nil, modifiers: Self.modifiers(event))
    }

    /// The keys that are not text, by macOS key code: their DOM name, Windows key code and any text.
    private static let special: [UInt16: (key: String, code: Int, text: String?)] = [
        36: ("Enter", 13, "\r"), 76: ("Enter", 13, "\r"), 48: ("Tab", 9, nil), 51: ("Backspace", 8, nil),
        117: ("Delete", 46, nil), 53: ("Escape", 27, nil), 123: ("ArrowLeft", 37, nil), 124: ("ArrowRight", 39, nil),
        125: ("ArrowDown", 40, nil), 126: ("ArrowUp", 38, nil), 115: ("Home", 36, nil), 119: ("End", 35, nil),
        116: ("PageUp", 33, nil), 121: ("PageDown", 34, nil),
    ]

    /// DevTools' modifier bits: Alt 1, Control 2, Meta 4, Shift 8.
    private static func modifiers(_ event: NSEvent) -> Int {
        let flags = event.modifierFlags
        return (flags.contains(.option) ? 1 : 0) | (flags.contains(.control) ? 2 : 0)
            | (flags.contains(.command) ? 4 : 0) | (flags.contains(.shift) ? 8 : 0)
    }
}

/// Reports whether the window it sits in can be seen: AppKit's occlusion state, which goes off when the
/// window is ordered out, minimised or fully covered, and false while it is in no window.
private struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> VisibilityView {
        let view = VisibilityView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: VisibilityView, context: Context) {
        view.onChange = onChange
    }

    final class VisibilityView: NSView {
        var onChange: (Bool) -> Void = { _ in }
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = window.map { window in
                NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                }
            }
            // Not from inside AppKit's view-hierarchy change: the report writes SwiftUI state.
            DispatchQueue.main.async { [weak self] in self?.report() }
        }

        private func report() {
            onChange(window?.occlusionState.contains(.visible) ?? false)
        }
    }
}
