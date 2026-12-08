import AppKit
import SwiftUI
import LinkCKit

/// The Board's canvas. The dot grid, frames and arrows are one `Canvas` pass; components, notes,
/// texts and frame handles are views on one layer that pans and zooms as a whole. Only what is
/// on screen is built, and a drag moves one offset until it is dropped.
struct BoardCanvas: View {
    @Bindable var board: BoardModel
    let projectPath: String
    let address: BoardAddress
    let model: AppModel
    let sidebarState: SidebarState
    /// Why this detail board couldn't be synced with the overview when it opened; nil when it
    /// was, or for the overview.
    let openError: String?
    /// Loads the board; called once when the canvas appears, before the viewport is placed.
    let prepare: () -> Void

    static let space = "board"

    private var viewportKey: String { address.viewportKey }

    @State private var catalog: BoardCatalog?
    @State private var catalogError: String?
    @State private var drillError: String?
    /// The Schema menu's last outcome — success or failure — shown on the banner row until the
    /// next Schema action replaces or clears it.
    @State private var schemaOutcome: BoardSchemaOutcome?

    private var parentTitle: String {
        if let catalog {
            let crumbs = BoardNavigation.crumbs(for: address, in: catalog)
            if crumbs.count >= 2 {
                return crumbs[crumbs.count - 2].title
            }
            if let overviewTitle = catalog.entries.first(where: { $0.slug == nil })?.path.first {
                return overviewTitle
            }
        }
        return URL(fileURLWithPath: address.projectPath).lastPathComponent
    }
    @State private var viewport: BoardViewport = .initial
    @State private var size: CGSize = .zero
    @State private var canvasFrame: CGRect = .zero
    /// Screen offset of the elements being dragged, until they are dropped.
    @State private var dragOffset: CGSize = .zero
    @State private var dragging: Set<BoardModel.Element> = []
    /// The selection box being drawn, in screen points.
    @State private var marquee: CGRect?
    @State private var spaceHeld = false
    @State private var panStart: BoardViewport?
    /// A frame being resized: its label and the proposed rect, until release.
    @State private var resizing: (label: String, rect: BoardRect)?
    @State private var input = BoardInput()
    @State private var lastKind: ComponentKind = .service
    /// The component whose inspector card is open.
    @State private var inspecting: String?
    @State private var editingNote: UUID?
    @State private var editingText: UUID?
    @State private var editingFrame: String?
    /// Why the frame label editor's own last commit was refused — never a stale reason from
    /// something else.
    @State private var frameRenameRefusal: String?
    @State private var editingArrow: BoardModel.ArrowKey?
    /// A component under the pointer, whose side handles are showing — also the focus, when
    /// nothing is hovered but exactly one component is selected.
    @State private var hovered: String?
    /// An arrow under the pointer, while the pointer moves over empty canvas.
    @State private var hoveredArrow: BoardModel.ArrowKey?
    /// The pointer's last known position, in `Self.space` screen points — where the hover card
    /// is offset from.
    @State private var pointerLocation: CGPoint = .zero
    /// What has been continuously hovered for 150 ms, so its card is showing.
    @State private var hoverCard: BoardInspectionTarget?
    @State private var hoverCardTask: Task<Void, Never>?
    /// The measured size of the last-drawn hover card, so it can be clamped inside the canvas.
    @State private var hoverCardSize: CGSize = .zero
    /// The part or arrow a single click last pinned — shown in the docked inspector until it's
    /// unpinned. Not saved.
    @State private var pinned: BoardInspectionTarget?
    /// Whether Focus is on — hides everything outside `BoardFocus.visible(...)` for `pinned`.
    /// Not saved; turns off whenever `pinned` is cleared.
    @State private var focusOn = false
    /// An arrow being drawn: the component it leaves and the pointer, in screen points.
    @State private var arrowDraft: (from: String, to: CGPoint)?
    /// A frame being drawn, in screen points.
    @State private var frameDraft: CGRect?
    /// Where the quick-add menu opens and what it places, in canvas points — fixed at the
    /// double-click, so a pan or zoom while it's open doesn't move where the choice lands.
    @State private var quickAddAt: CGPoint?
    @State private var showingSuggestions = false
    @State private var systemDraft = ""
    @FocusState private var systemFocused: Bool
    /// What the last outside change touched, glowing while `glowOpacity` fades back to 0.
    @State private var glowing: Set<BoardModel.Element> = []
    @State private var glowOpacity = 0.0

    var body: some View {
        // The docked inspector is a sibling here, beside the canvas's own `GeometryReader` —
        // never inside it — so its 260 pt claims real width from the HStack and the canvas's own
        // `size`/`canvasFrame` shrink to what's left. That's what makes scrolling over the panel
        // scroll the panel instead of panning the Board underneath it (`BoardInput` only takes a
        // scroll whose location falls inside `canvasFrame`), and it's why `fitAll` and the hover
        // card's clamp — both keyed off `size` — never reach under the panel either. Opening or
        // closing it only ever changes `size`; `viewport`'s own origin is untouched, so the
        // canvas never refits around it.
        HStack(spacing: 0) {
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    background
                    drawing
                    elements
                    overlays
                    // The Spacer takes the height and doesn't hit-test, so only the bar's own strip
                    // sits over the canvas; everything above it still reaches the layers beneath.
                    // Below the hover card, which never takes a hit, so the card draws over the bar.
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        BoardScrollBarView(viewport: $viewport, content: board.contentBounds, canvasWidth: size.width)
                    }
                    hoverCardOverlay
                }
                .background(WindowReader { input.window = $0 })
                .coordinateSpace(.named(Self.space))
                .clipped()
                .onAppear {
                    size = geometry.size
                    canvasFrame = geometry.frame(in: .global)
                    prepare()
                    loadCatalog()
                    placeViewport()
                    wireInput()
                    input.start()
                }
                .onChange(of: geometry.size) { _, newSize in
                    size = newSize
                    canvasFrame = geometry.frame(in: .global)
                }
                .onDisappear {
                    input.stop()
                    sidebarState.setBoardViewport(viewport, for: viewportKey)
                }
            }
            dockedInspectorOverlay
        }
        .background(Theme.boardBackground)
        .onChange(of: board.outsideChange?.id) { _, _ in outsideChangeArrived() }
        .onChange(of: viewport.lens) { _, _ in sidebarState.setBoardViewport(viewport, for: viewportKey) }
        .onChange(of: board.map) { _, _ in unpinIfGone() }
        .onChange(of: hoverCandidate) { _, target in hoverCandidateChanged(target) }
        .onChange(of: hoverCard) { _, target in if target == nil { hoverCardSize = .zero } }
        .onChange(of: focusOn) { _, on in focusToggled(on) }
    }

    /// Reads every board of the project for the breadcrumb and the Boards menu. A failure shows
    /// on the banner row, and the navigator falls back to the current board alone.
    private func loadCatalog() {
        let projectName = URL(fileURLWithPath: projectPath).lastPathComponent
        do {
            catalog = try BoardCatalog.load(workspacePath: projectPath, projectName: projectName)
            catalogError = nil
        } catch {
            catalog = nil
            catalogError = error.localizedDescription
        }
    }

    /// Lights up what the change touched at full opacity, then — on the next runloop turn, so
    /// SwiftUI has actually rendered that full-opacity frame first — fades it out over 2 seconds.
    /// `glowing` clears itself once the fade completes, unless a newer change has since landed.
    private func outsideChangeArrived() {
        loadCatalog()
        glowing = board.outsideChange?.elements ?? []
        glowOpacity = 1
        let change = board.outsideChange?.id
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 2)) {
                glowOpacity = 0
            } completion: {
                if board.outsideChange?.id == change { glowing = [] }
            }
        }
    }

    // MARK: - Layers

    /// Empty canvas: tapping clears the selection; dragging draws a selection box, or pans while
    /// Space is held.
    private var background: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.space))
                    .onChanged(backgroundDragChanged)
                    .onEnded(backgroundDragEnded))
            .onTapGesture(count: 2, coordinateSpace: .named(Self.space)) { location in
                backgroundDoubleTapped(at: location)
            }
            .onTapGesture(count: 1, coordinateSpace: .named(Self.space)) { location in
                backgroundTapped(at: location)
            }
            .onContinuousHover { phase in
                guard dragging.isEmpty, board.tool == .select else {
                    if hoveredArrow != nil { hoveredArrow = nil }
                    return
                }
                switch phase {
                case .active(let location):
                    let found = arrowAt(location)
                    if hoveredArrow != found { hoveredArrow = found }
                    if found != nil, hovered != nil { hovered = nil }
                    pointerLocation = location
                case .ended:
                    if hoveredArrow != nil { hoveredArrow = nil }
                }
            }
    }

    /// The hovered component, the pinned part, or else the one selected component — what a focus
    /// dims everything else around. View state only; nothing here writes to the model.
    private var focusedComponent: String? {
        if let hovered { return hovered }
        if case let .part(name)? = pinned { return name }
        if board.selection.count == 1, case let .component(name)? = board.selection.first { return name }
        return nil
    }

    /// Whether `name` is the focus itself, or shares an arrow with it either way.
    private func isConnected(_ name: String, to focus: String) -> Bool {
        if name == focus { return true }
        if board.map.components.first(where: { $0.name == focus })?.uses.keys.contains(name) == true { return true }
        if board.map.components.first(where: { $0.name == name })?.uses.keys.contains(focus) == true { return true }
        return false
    }

    /// What Focus keeps visible while it's on: the pinned part or arrow, its direct neighbours and
    /// the arrows between them — `nil` when Focus is off, nothing is pinned, or the pinned item is
    /// gone, meaning everything draws as usual.
    private var focusVisible: BoardFocus.Visible? {
        guard focusOn, let pinned else { return nil }
        switch pinned {
        case .part(let name): return BoardFocus.visible(aroundPart: name, in: board.map)
        case .arrow(let key): return BoardFocus.visible(aroundArrow: key, in: board.map)
        }
    }

    /// The themed colors the `Canvas` draws with. They are read here, in the body, and not in its renderer:
    /// a read in the renderer is not tracked, so a new theme would leave the old colors on screen.
    private struct Ink {
        let accent: Color
        let textSecondary: Color

        init() {
            accent = Theme.accent
            textSecondary = Theme.textSecondary
        }
    }

    private var drawing: some View {
        let ink = Ink()
        return Canvas { context, canvasSize in
            drawGrid(in: &context, size: canvasSize)
            drawFrames(ink, in: &context)
            drawArrows(ink, in: &context)
            drawForeignKeys(ink, in: &context)
            if let marquee {
                let path = Path(roundedRect: marquee, cornerRadius: 3)
                context.fill(path, with: .color(ink.accent.opacity(0.08)))
                context.stroke(path, with: .color(ink.accent.opacity(0.6)), lineWidth: 1)
            }
            if let frameDraft {
                let path = Path(roundedRect: frameDraft, cornerRadius: 12 * viewport.zoom)
                context.stroke(path, with: .color(ink.accent.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            }
            if let arrowDraft, let source = board.map.components.first(where: { $0.name == arrowDraft.from }),
               let rect = componentRect(source) {
                let start = viewport.toScreen(CGPoint(x: Double(rect.center.x), y: Double(rect.center.y)))
                var path = Path()
                path.move(to: start)
                path.addLine(to: arrowDraft.to)
                context.stroke(path, with: .color(ink.accent), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            }
        }
        .allowsHitTesting(false)
    }

    private var elements: some View {
        let visible = visibleCanvasRect()
        let focusFilter = focusVisible
        return ZStack(alignment: .topLeading) {
            ForEach(board.map.frames.filter { frameRect($0)?.intersects(visible) == true }) { frame in
                frameHandles(frame)
                frameGlow(frame)
            }
            ForEach(board.map.components.filter { component in
                componentRect(component)?.intersects(visible) == true && (focusFilter?.parts.contains(component.name) ?? true)
            }) { component in
                if let at = component.at {
                    componentItemView(component, at: at)
                }
            }
            ForEach(board.map.notes.filter { note in note.at.map { BoardGeometry.rect(ofNoteAt: $0).intersects(visible) } ?? false }) { note in
                if let at = note.at {
                    Group {
                        if editingNote == note.id {
                            NoteEditor(text: note.text) { text in
                                board.setNoteText(note.id, to: text)
                                editingNote = nil
                            }
                        } else {
                            NoteCard(note: note, isSelected: board.selection.contains(.note(note.id)))
                                .gesture(elementDrag(.note(note.id)))
                                .onTapGesture(count: 2) { editingNote = note.id }
                                .onTapGesture { select(.note(note.id)) }
                                .overlay { glow(.note(note.id), cornerRadius: 10) }
                        }
                    }
                    .offset(x: CGFloat(at.x), y: CGFloat(at.y))
                    .offset(liveOffset(for: .note(note.id), place: nil, rect: BoardGeometry.rect(ofNoteAt: at)))
                }
            }
            ForEach(board.map.texts.filter { BoardGeometry.rect(of: $0).intersects(visible) }) { text in
                Group {
                    if editingText == text.id {
                        LineEditor(text: text.text, font: TextLabel.font(text.style), width: CGFloat(max(text.width, 120))) { words in
                            board.setText(text.id, to: words, width: TextLabel.width(of: words, style: text.style))
                            editingText = nil
                            return true
                        }
                    } else {
                        TextLabel(text: text, isSelected: board.selection.contains(.text(text.id)))
                            .gesture(elementDrag(.text(text.id)))
                            .onTapGesture(count: 2) { editingText = text.id }
                            .onTapGesture { select(.text(text.id)) }
                    }
                }
                .offset(x: CGFloat(text.at.x), y: CGFloat(text.at.y))
                .offset(liveOffset(for: .text(text.id), place: nil, rect: BoardGeometry.rect(of: text)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .scaleEffect(viewport.zoom, anchor: .topLeading)
        .offset(x: -viewport.originX * viewport.zoom, y: -viewport.originY * viewport.zoom)
    }

    /// The soft accent outline an outside change leaves on a component or note; nothing when it
    /// isn't glowing. `inset` pulls it to a kind's drawn outline rather than the box behind it —
    /// zero, the box itself, for a note or any kind whose shape already reaches every edge.
    @ViewBuilder
    private func glow(
        _ element: BoardModel.Element, cornerRadius: CGFloat,
        inset: (left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) = (0, 0, 0, 0)
    ) -> some View {
        if glowing.contains(element) {
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(Theme.accent.opacity(glowOpacity), lineWidth: 2)
                .padding(EdgeInsets(top: inset.top, leading: inset.left, bottom: inset.bottom, trailing: inset.right))
        }
    }

    /// The same outline for a frame — a view overlay, not a `Canvas` stroke: `Canvas` never
    /// re-invokes its content closure per animation frame just because a plain `@State` it reads
    /// is being animated with `withAnimation`, so a stroke drawn there jumps instead of fading.
    /// A real view, like the component and note glow, participates in SwiftUI's animation system
    /// properly and fades exactly as they do.
    @ViewBuilder
    private func frameGlow(_ frame: BoardFrame) -> some View {
        if glowing.contains(.frame(frame.label)), let rect = frameRect(frame) {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Theme.accent.opacity(glowOpacity), lineWidth: 2)
                .frame(width: CGFloat(rect.w), height: CGFloat(rect.h))
                .offset(x: CGFloat(rect.x), y: CGFloat(rect.y))
                .offset(liveOffset(for: .frame(frame.label), place: nil))
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func frameHandles(_ frame: BoardFrame) -> some View {
        if let rect = frameRect(frame) {
            let offset = liveOffset(for: .frame(frame.label), place: nil)
            Group {
                if editingFrame == frame.label {
                    LineEditor(text: frame.label, font: .system(size: 10, weight: .semibold), width: 160,
                               refusal: frameRenameRefusal) { label in
                        if board.renameFrame(frame.label, to: label) {
                            editingFrame = nil
                            frameRenameRefusal = nil
                            return true
                        }
                        frameRenameRefusal = board.refusal
                        return false
                    }
                } else {
                    FrameLabel(label: frame.label, isSelected: board.selection.contains(.frame(frame.label)))
                        .gesture(elementDrag(.frame(frame.label)))
                        .onTapGesture(count: 2) { editingFrame = frame.label; frameRenameRefusal = nil }
                        .onTapGesture { select(.frame(frame.label)) }
                }
            }
            .offset(x: CGFloat(rect.x + 12), y: CGFloat(rect.y) - 9)
            .offset(offset)
            FrameGrip()
                .offset(x: CGFloat(rect.maxX) - 16, y: CGFloat(rect.maxY) - 16)
                .offset(offset)
                .gesture(resizeDrag(frame.label))
        }
    }

    @ViewBuilder
    private func componentItemView(_ component: BoardComponent, at: BoardPoint) -> some View {
        let isGhost = component.outside != nil
        let isPinned = pinned == .part(component.name)
        let isSelected = isPinned || board.selection.contains(.component(component.name))
        let opacity: Double = isPinned ? 1 : (focusedComponent.map { isConnected(component.name, to: $0) ? 1.0 : 0.3 } ?? 1.0)
        let content = ComponentBox(component: component, status: board.statuses[component.name],
                                   isSelected: isSelected)
            .opacity(opacity)
            .overlay { if hovered == component.name && board.tool == .select && dragging.isEmpty { handles(for: component) } }
            .overlay { glow(.component(component.name), cornerRadius: 10, inset: BoardShape.insets(for: component.kind)) }
            .onContinuousHover(coordinateSpace: .named(Self.space)) { phase in
                switch phase {
                case .active(let location):
                    let arrowHit = (dragging.isEmpty && board.tool == .select) ? arrowAt(location) : nil
                    switch BoardHitTest.pick(arrow: arrowHit, component: component.name) {
                    case .arrow(let key):
                        hovered = nil
                        if hoveredArrow != key { hoveredArrow = key }
                    case .component(let name):
                        if hoveredArrow != nil { hoveredArrow = nil }
                        if hovered != name { hovered = name }
                    case nil:
                        if hovered != nil { hovered = nil }
                        if hoveredArrow != nil { hoveredArrow = nil }
                    }
                    pointerLocation = location
                case .ended:
                    if hovered == component.name { hovered = nil }
                    if hoveredArrow != nil { hoveredArrow = nil }
                }
            }
            .popover(isPresented: Binding(get: { inspecting == component.name }, set: { if !$0 { inspecting = nil } }),
                     arrowEdge: .trailing) {
                ComponentInspector(
                    component: component,
                    livesIn: component.place,
                    uses: component.uses.keys.sorted().map { ($0, component.uses[$0]?.label ?? "") },
                    commit: { fields, rename in board.updateComponent(component.name, fields: fields, rename: rename) },
                    currentRefusal: { board.refusal },
                    close: { inspecting = nil })
            }
            .offset(x: CGFloat(at.x), y: CGFloat(at.y))
            .offset(liveOffset(for: .component(component.name), place: component.place))

        if isGhost {
            if board.tool == .arrow {
                content
                    .gesture(arrowDrag(from: component.name))
                    .onTapGesture(count: 2) { select(.component(component.name)) }
                    .onTapGesture(count: 1, coordinateSpace: .named(Self.space)) { location in
                        componentTapped(component.name, at: location)
                    }
            } else {
                content
                    .onTapGesture(count: 2) { select(.component(component.name)) }
                    .onTapGesture(count: 1, coordinateSpace: .named(Self.space)) { location in
                        componentTapped(component.name, at: location)
                    }
            }
        } else {
            content
                .contextMenu {
                    Button("↳ Go deeper") { goDeeper(into: component.name) }
                    Button("Edit…") { editComponent(component.name) }
                }
                .gesture(board.tool == .arrow ? AnyGesture(arrowDrag(from: component.name).map { _ in () })
                                              : AnyGesture(elementDrag(.component(component.name)).map { _ in () }))
                .onTapGesture(count: 2) {
                    select(.component(component.name))
                    editComponent(component.name)
                }
                .onTapGesture(count: 1, coordinateSpace: .named(Self.space)) { location in
                    componentTapped(component.name, at: location)
                }
        }
    }

    /// Single click on a component: pins the arrow when within 6 pt of its drawn line, else
    /// pins and selects the component.
    private func componentTapped(_ componentName: String, at location: CGPoint) {
        let arrowHit = board.tool == .select ? arrowAt(location) : nil
        switch BoardHitTest.pick(arrow: arrowHit, component: componentName) {
        case .arrow(let key):
            select(.arrow(key))
            pinned = .arrow(key)
        case .component(let name):
            select(.component(name))
            pinned = .part(name)
        case nil:
            break
        }
    }

    @ViewBuilder
    private var overlays: some View {
        switch board.state {
        case .failed(let reason):
            BoardNotice(
                title: "This map couldn't be read", detail: reason, tone: Theme.statusError,
                action: ("Try again", { board.reload() }))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            BoardEmptyState(
                runningCount: board.suggestions.count,
                addRunning: { board.addAllRunning(); fitAll() },
                startEmpty: { board.startMap() })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            ZStack {
                VStack(spacing: 6) {
                    HStack(spacing: 8) {
                        BoardNavigator(address: address, catalog: catalog) { target in
                            board.saveNow()
                            model.showBoard(target)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 4)

                    HStack(alignment: .top) {
                        TextField("What is this project?", text: $systemDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(maxWidth: 360, alignment: .leading)
                            .focused($systemFocused)
                            .onSubmit { board.setSystem(systemDraft) }
                            .onChange(of: systemFocused) { _, focused in
                                if !focused { board.setSystem(systemDraft) }
                            }
                        Spacer()
                        if !board.suggestions.isEmpty {
                            Button { showingSuggestions = true } label: {
                                Text("\(board.suggestions.count) running, not on the map ›")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.accent)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Capsule().fill(Theme.accent.opacity(0.12)))
                                    .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.3), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .popover(isPresented: $showingSuggestions) {
                                SuggestionList(
                                    suggestions: board.suggestions,
                                    add: { board.addSuggestion($0) },
                                    addAll: { board.addAllRunning(); showingSuggestions = false })
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    HStack {
                        BoardLensChips(lens: $viewport.lens, focusOn: $focusOn, canFocus: pinned != nil)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    if board.changedOnDisk {
                        BoardBanner(text: "system-map.json keeps changing under the Board. Reload takes the file; edits not saved here are dropped.",
                                    tone: Theme.contextWarn, action: ("Reload", { board.reload() }))
                    }
                    if let failure = board.writeFailure {
                        BoardBanner(text: "Couldn't save the map: \(failure)", tone: Theme.contextWarn,
                                    action: ("Retry", { board.saveNow() }))
                    }
                    if let catalogError {
                        BoardBanner(text: "Couldn't read this project's boards: \(catalogError)", tone: Theme.contextWarn)
                    }
                    if let openError {
                        BoardBanner(text: "Couldn't sync this board with the overview: \(openError)", tone: Theme.contextWarn)
                    }
                    if let drillError {
                        BoardBanner(text: "Couldn't open the detail board: \(drillError)", tone: Theme.contextWarn)
                    }
                    if let liveUpdatesOff = board.liveUpdatesOff {
                        BoardBanner(text: liveUpdatesOff, tone: Theme.textTertiary)
                    }
                    if let schemaOutcome {
                        BoardBanner(text: schemaOutcome.text, tone: schemaOutcome.color)
                    }
                    Spacer()
                    if let refusal = board.refusal {
                        Text(refusal).font(.system(size: 11)).foregroundStyle(Theme.accent)
                    }
                    BoardToolbar(board: board, lastKind: $lastKind, projectPath: projectPath, schemaOutcome: $schemaOutcome)
                        .padding(.bottom, 12)
                }
                .padding(.top, 10)

                if let quickAddAt {
                    Color.clear
                        .frame(width: 1, height: 1)
                        .position(viewport.toScreen(quickAddAt))
                        .popover(isPresented: Binding(get: { self.quickAddAt != nil }, set: { if !$0 { self.quickAddAt = nil } })) {
                            QuickAddMenu { choice in
                                place(choice, at: quickAddAt)
                                self.quickAddAt = nil
                            }
                        }
                }

                if let editingArrow, let points = board.routes[editingArrow]?.points, let mid = labelPoint(
                    points.map { viewport.toScreen(CGPoint(x: Double($0.x), y: Double($0.y))) }) {
                    let arrow = board.map.components.first { $0.name == editingArrow.from }?.uses[editingArrow.to] ?? BoardArrow()
                    ArrowEditor(label: arrow.label, style: arrow.style, bits: arrow.bits) { label, style, bits in
                        board.setArrow(editingArrow, label: label, style: style, bits: bits)
                        self.editingArrow = nil
                    }
                    .position(mid)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: board.map.system, initial: true) { _, system in
                if !systemFocused { systemDraft = system ?? "" }
            }
        }
    }

    /// The hover card, offset 14 pt from the pointer and clamped inside the canvas so it never
    /// runs off the edge.
    @ViewBuilder
    private var hoverCardOverlay: some View {
        if let hoverCard, let content = inspectionContent(for: hoverCard) {
            let isMeasured = hoverCardSize.width > 0 && hoverCardSize.height > 0
            BoardHoverCard(content: content, parentTitle: parentTitle)
                .background(GeometryReader { proxy in
                    Color.clear.onAppear { hoverCardSize = proxy.size }
                        .onChange(of: proxy.size) { _, size in hoverCardSize = size }
                })
                .offset(clampedHoverCardOrigin())
                .opacity(isMeasured ? 1 : 0)
        }
    }

    /// Where the hover card's top-left corner lands: 14 pt past the pointer on both axes, pulled
    /// back so the whole card — at its last measured size — stays inside the canvas.
    private func clampedHoverCardOrigin() -> CGSize {
        let x = min(max(pointerLocation.x + 14, 4), max(4, size.width - hoverCardSize.width - 4))
        let y = min(max(pointerLocation.y + 14, 4), max(4, size.height - hoverCardSize.height - 4))
        return CGSize(width: x, height: y)
    }

    /// The docked inspector — a sibling of the canvas's own `GeometryReader` in `body`'s `HStack`,
    /// not an overlay inside it, so it claims real width at the Board's right edge instead of
    /// covering the canvas: neither pans nor zooms with it, and never sits over it.
    @ViewBuilder
    private var dockedInspectorOverlay: some View {
        if let pinned, let content = inspectionContent(for: pinned) {
            BoardDockedInspector(
                content: content,
                parentTitle: parentTitle,
                edit: editPinned,
                goDeeper: {
                    if case .part(let name) = pinned {
                        goDeeper(into: name)
                    }
                },
                close: unpin,
                columns: columnsGridInput(for: pinned)
            )
        }
    }

    /// The editable grid input for a pinned local table, or nil for any other inspection target.
    private func columnsGridInput(for target: BoardInspectionTarget) -> BoardColumnsGridInput? {
        guard case .part(let name) = target,
              let table = board.map.components.first(where: { $0.name == name }),
              table.kind == .table,
              table.outside == nil
        else {
            return nil
        }
        return BoardColumnsGridInput(
            tableName: table.name,
            columns: table.columns,
            referenceOptions: BoardColumn.referenceOptions(in: board.map, excludingTable: table.name),
            commit: { columns in
                try board.setColumns(of: table.name, to: columns)
            })
    }

    // MARK: - Inspection

    /// `target`, read from the map right now — `nil` once its part or arrow no longer exists.
    private func inspectionContent(for target: BoardInspectionTarget) -> BoardInspectionContent? {
        switch target {
        case .part(let name): return BoardInspection.part(name, in: board.map).map(BoardInspectionContent.part)
        case .arrow(let key): return BoardInspection.arrow(key, in: board.map).map(BoardInspectionContent.arrow)
        }
    }

    /// What the pointer is over right now, gated to the Select tool and no drag in progress — the
    /// hover card's own 150 ms timer keys off this changing.
    private var hoverCandidate: BoardInspectionTarget? {
        guard board.tool == .select, dragging.isEmpty else { return nil }
        if let hoveredArrow { return .arrow(hoveredArrow) }
        if let hovered { return .part(hovered) }
        return nil
    }

    /// Cancels any pending card, and — unless `target` is nil, or it's already what the docked
    /// inspector is pinned to — starts a fresh 150 ms wait before showing it. A later call before
    /// that wait finishes cancels this one in turn.
    private func hoverCandidateChanged(_ target: BoardInspectionTarget?) {
        hoverCardTask?.cancel()
        hoverCard = nil
        hoverCardSize = .zero
        guard let target, target != pinned else { return }
        hoverCardTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            hoverCard = target
        }
    }

    /// Opens the component inspector for `name`, panning the viewport to centre the component
    /// first if its rect isn't fully visible on screen.
    private func editComponent(_ name: String) {
        if let component = board.map.components.first(where: { $0.name == name }),
           let rect = componentRect(component) {
            let visible = viewport.visibleRect(width: Double(size.width), height: Double(size.height))
            if !visible.contains(rect) {
                let centreX = Double(rect.center.x)
                let centreY = Double(rect.center.y)
                viewport.originX = centreX - Double(size.width) / (2 * viewport.zoom)
                viewport.originY = centreY - Double(size.height) / (2 * viewport.zoom)
            }
        }
        inspecting = name
    }

    /// Opens the pinned item's editor: `ComponentInspector` for a part, `ArrowEditor` for an
    /// arrow — the docked inspector's own Edit….
    private func editPinned() {
        guard let pinned else { return }
        switch pinned {
        case .part(let name):
            if board.map.components.first(where: { $0.name == name })?.outside == nil {
                editComponent(name)
            }
        case .arrow(let key): editingArrow = key
        }
    }

    /// ↳ Go deeper: saves this board, opens `partName`'s detail board — creating it and its
    /// link when it has none — and shows it. A failure shows on the banner row.
    private func goDeeper(into partName: String) {
        board.saveNow()
        do {
            let slug = try BoardDrill.detail(of: partName, onBoard: address.slug, workspacePath: projectPath)
            drillError = nil
            model.showBoard(BoardAddress(projectPath: projectPath, slug: slug))
        } catch {
            drillError = error.localizedDescription
        }
    }

    /// Clears the pin and closes the docked inspector. Focus always goes with it — it has nothing
    /// left to focus around once nothing is pinned.
    private func unpin() {
        pinned = nil
        focusOn = false
    }

    /// Unpins once the pinned part or arrow has left the map — deleted here, undone, or removed
    /// by an agent's edit.
    private func unpinIfGone() {
        guard let pinned, inspectionContent(for: pinned) == nil else { return }
        unpin()
    }

    /// The moment Focus turns on, trims the selection to what it keeps visible — a part or arrow
    /// selected beforehand, now hidden, must never still be there for Delete to reach.
    private func focusToggled(_ on: Bool) {
        guard on, let focusVisible else { return }
        board.selection = focusVisible.trimmed(board.selection)
    }

    // MARK: - Drawing

    private func drawGrid(in context: inout GraphicsContext, size: CGSize) {
        var spacing = 16.0
        while spacing * viewport.zoom < 12 { spacing *= 2 }
        let visible = viewport.visibleRect(width: Double(size.width), height: Double(size.height))
        let startX = (Double(visible.minX) / spacing).rounded(.down) * spacing
        let startY = (Double(visible.minY) / spacing).rounded(.down) * spacing
        var dots = Path()
        var x = startX
        while x <= Double(visible.maxX) {
            var y = startY
            while y <= Double(visible.maxY) {
                let point = viewport.toScreen(CGPoint(x: x, y: y))
                dots.addEllipse(in: CGRect(x: point.x - 0.8, y: point.y - 0.8, width: 1.6, height: 1.6))
                y += spacing
            }
            x += spacing
        }
        context.fill(dots, with: .color(Theme.boardDot))
    }

    private func drawFrames(_ ink: Ink, in context: inout GraphicsContext) {
        for frame in board.map.frames {
            guard let rect = frameRect(frame) else { continue }
            let offset = liveOffset(for: .frame(frame.label), place: nil)
            let origin = viewport.toScreen(CGPoint(x: Double(rect.x), y: Double(rect.y)))
            let screen = CGRect(x: origin.x + offset.width * viewport.zoom, y: origin.y + offset.height * viewport.zoom,
                                width: Double(rect.w) * viewport.zoom, height: Double(rect.h) * viewport.zoom)
            let path = Path(roundedRect: screen, cornerRadius: 12 * viewport.zoom)
            context.fill(path, with: .color(Theme.boardFrameFill))
            let selected = board.selection.contains(.frame(frame.label))
            context.stroke(path, with: .color(selected ? ink.accent.opacity(0.7) : Theme.boardFrameStroke), lineWidth: 1)
        }
    }

    /// One arrow's points, and whether they are a live drag preview rather than its real route.
    private struct ArrowDraw {
        let points: [BoardPoint]
        let isPreview: Bool
    }

    /// Every arrow: routed, with rounded corners, ending at its kind's drawn outline rather than
    /// the box behind it, its label pill where the layout placed one; a focus turns its own
    /// arrows to the accent colour and shows every one of their labels, and dims every other
    /// arrow to 12% with its pill hidden — unless that other arrow is itself hovered, which shows
    /// its label and brings it to full opacity for the hover, focus or not. A bundle's pill draws
    /// once for the whole bundle, never once per member. Every pill is hidden while an arrow it
    /// touches is being dragged; the drag's own straight preview line still draws. An arrow whose
    /// style the lens excludes draws at 10% opacity, with no pill and no bus mark — the strongest
    /// of the dimmings, so it applies whether or not the arrow would otherwise be highlighted.
    ///
    /// A conditional or control arrow draws dashed 5/4 in gold, with a gold arrowhead and gold
    /// pill text — the only arrows that ever dash; an arrow into a planned part draws exactly as
    /// one into a real part, since planned already shows on the part's own dashed outline. A bus
    /// draws 2.6 pt thick, with a slash mark near the source; its pill, when placed, carries its
    /// width. Focus and hover still override every style with the accent.
    private func drawArrows(_ ink: Ink, in context: inout GraphicsContext) {
        let focus = focusedComponent
        let focusFilter = focusVisible
        var drawnBundlePills: Set<String> = []
        let bundleArrows = board.bundleArrows
        let componentsByName = Dictionary(uniqueKeysWithValues: board.map.components.map { ($0.name, $0) })
        for component in board.map.components {
            for (target, arrow) in component.uses {
                let key = BoardModel.ArrowKey(from: component.name, to: target)
                guard focusFilter?.arrows.contains(key) ?? true else { continue }
                guard let draw = arrowDraw(for: key, componentsByName: componentsByName),
                      let canvasPoints = drawnPolyline(for: key, draw: draw, componentsByName: componentsByName)
                else { continue }
                let screen = canvasPoints.map { viewport.toScreen(CGPoint(x: Double($0.x), y: Double($0.y))) }
                let isPinned = pinned == .arrow(key)
                let touchesFocus = focus != nil && (key.from == focus || key.to == focus)
                let isHovered = hoveredArrow == key
                let highlighted = isPinned || touchesFocus || isHovered || board.selection.contains(.arrow(key))
                let dimmed = !isPinned && focus != nil && !touchesFocus && !isHovered
                let inLens = viewport.lens.includes(arrow.style)
                let colour = arrowColor(ink, style: arrow.style, highlighted: highlighted).opacity(!inLens ? 0.1 : (dimmed ? 0.12 : 1))
                let lineWidth: CGFloat = arrow.style == .bus ? 2.6 : (highlighted ? 1.8 : 1.3)
                let headScale: CGFloat = arrow.style == .bus ? lineWidth / 1.3 : 1
                // A bus's thick line stops at its arrowhead's base, butt-capped, so no square nub
                // pokes past the head's point.
                let lineScreen = arrow.style == .bus && !draw.isPreview ? endingAtHeadBase(screen, headScale: headScale) : screen
                let path = draw.isPreview ? straightPath(lineScreen) : roundedArrowPath(lineScreen)
                let dashed = arrow.style == .conditional || arrow.style == .control
                context.stroke(path, with: .color(colour),
                               style: StrokeStyle(lineWidth: lineWidth, lineCap: arrow.style == .bus ? .butt : .round, lineJoin: .round,
                                                  dash: draw.isPreview ? [4, 4] : (dashed ? [5, 4] : [])))
                if !draw.isPreview, let head = arrowHead(screen, scale: headScale) {
                    context.fill(head, with: .color(colour))
                }
                if inLens, arrow.style == .bus, !draw.isPreview, !isMoving(key.from), !isMoving(key.to),
                   let mark = busMarkPoint(canvasPoints) {
                    drawBusMark(ink, at: mark, highlighted: highlighted, dimmed: dimmed, in: &context)
                }
                guard inLens, !isMoving(key.from), !isMoving(key.to), let rect = board.labelRects[key] else { continue }
                if focus != nil, !touchesFocus, !isHovered, !isPinned { continue }
                let bundleId = board.routes[key]?.bundle
                if let bundleId, drawnBundlePills.contains(bundleId) { continue }
                if let bundleId { drawnBundlePills.insert(bundleId) }
                let widthText = bundleId.flatMap { bundleArrows[$0] }.flatMap(BoardLabels.bundleWidths) ?? arrow.bits.map(String.init)
                drawPill(ink, at: rect.center, arrow: arrow, widthText: widthText, style: arrow.style, highlighted: highlighted, in: &context)
            }
        }
    }

    /// Foreign-key lines between table rows: `board.foreignKeyRoutes`' real routes, each a 1.2 pt
    /// line in `Theme.textSecondary` at 70% with a small filled arrowhead at the referenced end
    /// (`route.points.last`) and a 3 pt dot at the foreign-key end (`route.points.first` — always
    /// the source in a route `BoardRouter.foreignKeyRoutes` built, self-references included), plus
    /// `board.foreignKeyStubs` for a key whose reference isn't resolved on the board, the same line
    /// style with "→ <refTable>.<refColumn>" in 10 pt secondary text at the stub's far end. Data,
    /// like a plain arrow: hidden outright under the Control lens (they're never control flow), and
    /// — while Focus is on — drawn only when Focus keeps the key's own table visible; a resolved
    /// route additionally needs the referenced table visible too, since a stub's referenced table
    /// is by definition not even on the board for Focus to ever keep visible.
    private func drawForeignKeys(_ ink: Ink, in context: inout GraphicsContext) {
        guard viewport.lens != .control else { return }
        let focusFilter = focusVisible
        let color = ink.textSecondary.opacity(0.7)
        for (key, route) in board.foreignKeyRoutes {
            guard focusFilter?.parts.contains(key.table) ?? true, focusFilter?.parts.contains(key.refTable) ?? true else { continue }
            let screen = route.points.map { viewport.toScreen(CGPoint(x: Double($0.x), y: Double($0.y))) }
            context.stroke(roundedArrowPath(screen), with: .color(color), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
            if let head = arrowHead(screen, scale: 0.7) {
                context.fill(head, with: .color(color))
            }
            if let from = screen.first {
                context.fill(Path(ellipseIn: CGRect(x: from.x - 1.5, y: from.y - 1.5, width: 3, height: 3)), with: .color(color))
            }
        }
        for (key, stub) in board.foreignKeyStubs {
            guard focusFilter?.parts.contains(key.table) ?? true else { continue }
            let from = viewport.toScreen(CGPoint(x: Double(stub.from.x), y: Double(stub.from.y)))
            let to = viewport.toScreen(CGPoint(x: Double(stub.to.x), y: Double(stub.to.y)))
            var path = Path()
            path.move(to: from)
            path.addLine(to: to)
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            let text = Text("→ \(key.refTable).\(key.refColumn)").font(.system(size: 10)).foregroundColor(ink.textSecondary)
            context.draw(context.resolve(text), at: CGPoint(x: to.x + 4, y: to.y), anchor: .leading)
        }
    }

    /// Whether `name`'s box is being dragged right now, either directly or carried by its frame.
    private func isMoving(_ name: String) -> Bool {
        guard !dragging.isEmpty else { return false }
        if dragging.contains(.component(name)) { return true }
        guard let place = board.map.components.first(where: { $0.name == name })?.place else { return false }
        return dragging.contains(.frame(place))
    }

    /// `points` with the first and last segment's endpoint moved from the box edge to the kind's
    /// actual drawn outline on that side — so an arrow visibly touches the shape, not the fixed
    /// 176×84 box behind it.
    private func extendedEndpoints(
        _ points: [BoardPoint],
        from sourceName: String,
        to targetName: String,
        componentsByName: [String: BoardComponent]? = nil
    ) -> [BoardPoint] {
        guard points.count >= 2 else { return points }
        var points = points
        let source = componentsByName?[sourceName] ?? board.map.components.first(where: { $0.name == sourceName })
        if let source, let rect = componentRect(source) {
            points[0] = insetEndpoint(points[0], box: rect, kind: source.kind)
        }
        let last = points.count - 1
        let target = componentsByName?[targetName] ?? board.map.components.first(where: { $0.name == targetName })
        if let target, let rect = componentRect(target) {
            points[last] = insetEndpoint(points[last], box: rect, kind: target.kind)
        }
        return points
    }

    /// `port`, sitting on one edge of `box`, moved inward along that same edge's normal until it
    /// lies inside the kind's own drawn outline at that exact point on the side — not the one
    /// mid-height inset every port on a side used to share. Spread ends put several ports at
    /// different heights or offsets on the same side (`BoardRouter`), and a side's outline can
    /// slant or notch away from what a flat mid-height measurement gives (the ALU's notched left
    /// side, the mux/demux trapezoids, the control ellipse, the adder circle) — this keeps every
    /// one of them on the shape actually drawn.
    private func insetEndpoint(_ port: BoardPoint, box: BoardRect, kind: ComponentKind) -> BoardPoint {
        if port.x == box.minX { return BoardPoint(x: port.x + Int(heightTrimmedInset(kind: kind, side: .left, port: port, box: box)), y: port.y) }
        if port.x == box.maxX { return BoardPoint(x: port.x - Int(heightTrimmedInset(kind: kind, side: .right, port: port, box: box)), y: port.y) }
        if port.y == box.minY { return BoardPoint(x: port.x, y: port.y + Int(heightTrimmedInset(kind: kind, side: .top, port: port, box: box))) }
        if port.y == box.maxY { return BoardPoint(x: port.x, y: port.y - Int(heightTrimmedInset(kind: kind, side: .bottom, port: port, box: box))) }
        return port
    }

    /// One side of a component's fixed 176×84 box — named the way `insetEndpoint` and
    /// `heightTrimmedInset` use it below.
    private enum BoardEdgeSide: Hashable { case left, right, top, bottom }

    private struct InsetCacheKey: Hashable { let kindRaw: String; let side: BoardEdgeSide; let offsetFromMid: Int }

    /// Every `(kind, side, offset)` inset already walked, so the same combination is never walked
    /// twice — the box is always the same fixed size wherever a component sits, so the trim never
    /// depends on where in the map the part is, only on these three things. A static, not
    /// per-canvas state: sharing it costs nothing (the geometry it caches is the same for every
    /// Board) and it survives this view being torn down and rebuilt.
    private static var insetCache: [InsetCacheKey: CGFloat] = [:]

    /// How far `kind`'s drawn outline sits inside its box on `side`, at `port`'s own height or
    /// offset — walked from the box edge inward along the side's normal, in 0.5 pt steps across
    /// the whole side, until the point lies inside the shape `BoardShape.path(for:)` draws. A
    /// side whose constant mid-height inset (`BoardShape.insets(for:)`) is already zero draws
    /// flush with the box at every height for every kind so measured, so it skips the walk and
    /// gives 0, as before — walking there would land exactly on the outline's own edge, where
    /// point containment is unreliable. When the walk finds nothing along the whole side — the
    /// constant inset itself exceeds that on the mux, demux and adder's slanted sides — the
    /// constant is used instead, so an arrow still stops at a sensible point rather than reaching
    /// into the shape.
    private func heightTrimmedInset(kind: ComponentKind, side: BoardEdgeSide, port: BoardPoint, box: BoardRect) -> CGFloat {
        let constant = BoardShape.insets(for: kind)
        let constantForSide: CGFloat
        switch side {
        case .left: constantForSide = constant.left
        case .right: constantForSide = constant.right
        case .top: constantForSide = constant.top
        case .bottom: constantForSide = constant.bottom
        }
        guard constantForSide != 0 else { return 0 }

        let w = CGFloat(BoardGeometry.componentSize.x), h = CGFloat(BoardGeometry.componentSize.y)
        let offsetFromMid: Int
        switch side {
        case .left, .right: offsetFromMid = port.y - (box.minY + Int(h / 2))
        case .top, .bottom: offsetFromMid = port.x - (box.minX + Int(w / 2))
        }

        let key = InsetCacheKey(kindRaw: kind.raw, side: side, offsetFromMid: offsetFromMid)
        if let cached = Self.insetCache[key] { return cached }

        let localStart: CGPoint
        let direction: CGPoint
        switch side {
        case .left: localStart = CGPoint(x: 0, y: h / 2 + CGFloat(offsetFromMid)); direction = CGPoint(x: 1, y: 0)
        case .right: localStart = CGPoint(x: w, y: h / 2 + CGFloat(offsetFromMid)); direction = CGPoint(x: -1, y: 0)
        case .top: localStart = CGPoint(x: w / 2 + CGFloat(offsetFromMid), y: 0); direction = CGPoint(x: 0, y: 1)
        case .bottom: localStart = CGPoint(x: w / 2 + CGFloat(offsetFromMid), y: h); direction = CGPoint(x: 0, y: -1)
        }
        let path = BoardShape.path(for: kind)
        var distance: CGFloat = 0
        var found = constantForSide
        // A shape can sit most of the way across its box (a mux's slanted side, the adder's
        // circle), so the walk may cross the whole box before giving up.
        let limit = (side == .left || side == .right) ? w : h
        while distance <= limit {
            let point = CGPoint(x: localStart.x + direction.x * distance, y: localStart.y + direction.y * distance)
            if path.contains(point) { found = distance; break }
            distance += 0.5
        }
        Self.insetCache[key] = found
        return found
    }

    /// An arrow's route, or — while its source or target is being dragged — a straight line
    /// between their live centres. The router never runs during a drag; the model re-routes on
    /// release.
    private func arrowDraw(for key: BoardModel.ArrowKey, componentsByName: [String: BoardComponent]? = nil) -> ArrowDraw? {
        guard !dragging.isEmpty else {
            guard let points = board.routes[key]?.points else { return nil }
            return ArrowDraw(points: points, isPreview: false)
        }
        let lookup = componentsByName ?? Dictionary(uniqueKeysWithValues: board.map.components.map { ($0.name, $0) })
        func liveRect(_ name: String) -> BoardRect? {
            guard let component = lookup[name], let rect = componentRect(component) else { return nil }
            let offset = liveOffset(for: .component(name), place: component.place)
            return rect.offsetBy(dx: Int(offset.width), dy: Int(offset.height))
        }
        guard let from = liveRect(key.from), let to = liveRect(key.to) else { return nil }
        let fromPlace = lookup[key.from]?.place
        let toPlace = lookup[key.to]?.place
        let moved = liveOffset(for: .component(key.from), place: nil) != .zero
            || liveOffset(for: .component(key.to), place: nil) != .zero
            || (fromPlace != nil && dragging.contains(.frame(fromPlace!)))
            || (toPlace != nil && dragging.contains(.frame(toPlace!)))
        guard moved else {
            guard let points = board.routes[key]?.points else { return nil }
            return ArrowDraw(points: points, isPreview: false)
        }
        return ArrowDraw(points: [from.center, to.center], isPreview: true)
    }

    /// The polyline points actually drawn for `key`: the routed points with their ends extended
    /// to the shaped component outlines (or the straight drag preview line if dragging).
    private func drawnPolyline(
        for key: BoardModel.ArrowKey,
        draw: ArrowDraw? = nil,
        componentsByName: [String: BoardComponent]? = nil
    ) -> [BoardPoint]? {
        guard let draw = draw ?? arrowDraw(for: key, componentsByName: componentsByName) else { return nil }
        return draw.isPreview ? draw.points : extendedEndpoints(draw.points, from: key.from, to: key.to, componentsByName: componentsByName)
    }

    /// A routed arrow's corners round off by 7 pt; a straight (2-point) arrow, routed or a drag
    /// preview, is just the line between them.
    private func roundedArrowPath(_ points: [CGPoint], radius: CGFloat = 7) -> Path {
        guard points.count > 2 else { return straightPath(points) }
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        func towards(_ a: CGPoint, _ b: CGPoint, _ dist: CGFloat) -> CGPoint {
            let length = max(abs(b.x - a.x) + abs(b.y - a.y), 0.0001)
            let k = min(dist, length / 2) / length
            return CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)
        }
        for i in 1..<(points.count - 1) {
            let p0 = points[i - 1], p1 = points[i], p2 = points[i + 1]
            path.addLine(to: towards(p1, p0, radius))
            path.addQuadCurve(to: towards(p1, p2, radius), control: p1)
        }
        path.addLine(to: points[points.count - 1])
        return path
    }

    private func straightPath(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first, let last = points.last else { return path }
        path.move(to: first)
        path.addLine(to: last)
        return path
    }

    /// `points` with its last point pulled back along the final segment to where the arrowhead's
    /// base crosses it, never past the segment's start.
    private func endingAtHeadBase(_ points: [CGPoint], headScale: CGFloat) -> [CGPoint] {
        guard points.count >= 2, let tip = points.last else { return points }
        let from = points[points.count - 2]
        let dx = tip.x - from.x, dy = tip.y - from.y
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 0 else { return points }
        let back = min(7.0 * headScale * cos(0.45), length)
        var trimmed = points
        trimmed[trimmed.count - 1] = CGPoint(x: tip.x - dx / length * back, y: tip.y - dy / length * back)
        return trimmed
    }

    /// The head points along the arrow's last segment, `scale` times its ordinary 7 pt length —
    /// a bus passes its line width's own ratio to `1.3` (the plain arrow's line width) here, so
    /// its thicker line gets a proportionally bigger head instead of the same small one a thin
    /// line gets.
    private func arrowHead(_ points: [CGPoint], scale: CGFloat = 1) -> Path? {
        guard points.count >= 2, let tip = points.last else { return nil }
        let from = points[points.count - 2]
        let angle = atan2(Double(tip.y - from.y), Double(tip.x - from.x))
        let length = 7.0 * Double(scale)
        var path = Path()
        path.move(to: tip)
        path.addLine(to: CGPoint(x: tip.x - length * cos(angle - 0.45), y: tip.y - length * sin(angle - 0.45)))
        path.addLine(to: CGPoint(x: tip.x - length * cos(angle + 0.45), y: tip.y - length * sin(angle + 0.45)))
        path.closeSubpath()
        return path
    }

    /// An arrow's line, arrowhead and bus mark colour: the accent when highlighted — focus and
    /// hover always win — else gold for a conditional or control arrow, the hardware kinds' own
    /// neutral blue-grey for a bus (the mockup reuses that exact colour), or the plain arrow
    /// colour for everything else.
    private func arrowColor(_ ink: Ink, style: BoardArrowStyle, highlighted: Bool) -> Color {
        guard !highlighted else { return ink.accent }
        switch style {
        case .conditional, .control: return Theme.boardConditional
        case .bus: return Theme.boardHardwareStroke
        case .plain: return Theme.boardArrow
        }
    }

    /// Where a bus's slash mark sits: about 30 canvas points along the arrow's first segment,
    /// which already starts at the kind's drawn outline rather than the box behind it — never
    /// more than half that segment's own length, so a short first leg into a box still lands the
    /// mark on the line instead of past its far end.
    private func busMarkPoint(_ points: [BoardPoint]) -> BoardPoint? {
        guard points.count >= 2 else { return nil }
        let a = points[0], b = points[1]
        let dx = Double(b.x - a.x), dy = Double(b.y - a.y)
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 0 else { return nil }
        let distance = min(30.0, length / 2)
        let t = distance / length
        return BoardPoint(x: a.x + Int((dx * t).rounded()), y: a.y + Int((dy * t).rounded()))
    }

    /// A bus's slash mark: a 14 pt line at 45°, scaled by the viewport's zoom. At rest it draws in
    /// the kind-neutral `Theme.boardBusMark`; it turns the accent with a highlighted arrow and
    /// fades with a dimmed one. Its width no longer draws here — a bus's pill carries it instead,
    /// so no number stacks beside the mark near the source.
    private func drawBusMark(_ ink: Ink, at center: BoardPoint, highlighted: Bool, dimmed: Bool, in context: inout GraphicsContext) {
        let scale = viewport.zoom
        let screenCenter = viewport.toScreen(CGPoint(x: Double(center.x), y: Double(center.y)))
        let half = 7 * scale * 0.7071
        let markColor = (highlighted ? ink.accent : Theme.boardBusMark).opacity(dimmed ? 0.12 : 1)
        var mark = Path()
        mark.move(to: CGPoint(x: screenCenter.x - half, y: screenCenter.y + half))
        mark.addLine(to: CGPoint(x: screenCenter.x + half, y: screenCenter.y - half))
        context.stroke(mark, with: .color(markColor), lineWidth: 1.4 * scale)
    }

    /// The zoom below which an unhighlighted pill draws nothing at rest — it would be unreadably
    /// small, and at that scale pills tend to overlap boxes and each other.
    private static let pillHiddenBelowZoom = 0.45

    /// An arrow label's pill: a rounded rect in `Theme.boardBackground`, stroked in a faint
    /// white, its text centred in it — drawn at `center` (canvas points), 10 pt text, 7 pt
    /// padding and 18 pt height scaled by the viewport's zoom, exactly like its placed canvas
    /// rect scaled the same way. The text is `arrow.label`, then two spaces and the width in bold
    /// when `arrow.bits` is set; with no label, the width alone draws bold — the same combined
    /// text `BoardLabels.pillText(for:)` sized for placement, so it never overflows the placed
    /// rect. `highlighted` (focused, hovered or selected) turns the text `Theme.accent`, floors
    /// the scale at 1 so it stays readable however far zoomed out, and skips the
    /// below-`pillHiddenBelowZoom` hide — the one case a pill may draw larger than its placed
    /// rect × zoom. A conditional or control arrow's pill text is gold instead, unless
    /// highlighted. Never drawn for an arrow the placer found no room for — no fallback centre is
    /// ever forced here, whatever focuses or hovers it.
    private func drawPill(
        _ ink: Ink, at center: BoardPoint, arrow: BoardArrow, widthText: String?, style: BoardArrowStyle, highlighted: Bool,
        in context: inout GraphicsContext
    ) {
        guard highlighted || viewport.zoom >= Self.pillHiddenBelowZoom else { return }
        let scale = highlighted ? max(viewport.zoom, 1) : viewport.zoom
        let screenCenter = viewport.toScreen(CGPoint(x: Double(center.x), y: Double(center.y)))
        let textColor = highlighted ? ink.accent : (style == .conditional || style == .control ? Theme.boardConditional : ink.textSecondary)
        let font = Font.system(size: 10 * scale)
        var text = Text(arrow.label).font(font).foregroundColor(textColor)
        if let widthText {
            let boldFont = Font.system(size: 10 * scale, weight: .bold)
            let formatted = Text(arrow.label.isEmpty ? widthText : "  \(widthText)").font(boldFont).foregroundColor(textColor)
            text = arrow.label.isEmpty ? formatted : text + formatted
        }
        let resolved = context.resolve(text)
        let measured = resolved.measure(in: CGSize(width: 320 * scale, height: 30 * scale))
        let box = CGRect(x: screenCenter.x - measured.width / 2 - 7 * scale, y: screenCenter.y - 9 * scale,
                         width: measured.width + 14 * scale, height: 18 * scale)
        let path = Path(roundedRect: box, cornerRadius: 9 * scale)
        context.fill(path, with: .color(Theme.boardBackground))
        context.stroke(path, with: .color(Color.white.opacity(0.12)), lineWidth: 1)
        context.draw(resolved, at: screenCenter)
    }

    private func labelPoint(_ points: [CGPoint]) -> CGPoint? {
        guard points.count >= 2 else { return nil }
        let index = (points.count - 1) / 2
        let a = points[index], b = points[index + 1]
        return CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    }

    // MARK: - Geometry helpers

    private func visibleCanvasRect() -> BoardRect {
        let rect = viewport.visibleRect(width: Double(size.width), height: Double(size.height))
        return BoardRect(x: rect.x - 64, y: rect.y - 64, w: rect.w + 128, h: rect.h + 128)
    }

    private func componentRect(_ component: BoardComponent) -> BoardRect? {
        BoardGeometry.rect(of: component)
    }

    private func frameRect(_ frame: BoardFrame) -> BoardRect? {
        if let resizing, resizing.label == frame.label { return resizing.rect }
        return frame.rect
    }

    /// The canvas offset of an element mid-drag: its own, or the frame's it lives in or sits
    /// wholly inside.
    private func liveOffset(for element: BoardModel.Element, place: String?, rect: BoardRect? = nil) -> CGSize {
        guard !dragging.isEmpty else { return .zero }
        let carriedByPlace = place.map { dragging.contains(.frame($0)) } ?? false
        let carriedByFrame = rect.map { rect in
            board.map.frames.contains { frame in
                dragging.contains(.frame(frame.label)) && (frame.rect.map { BoardGeometry.interior(of: $0).contains(rect) } ?? false)
            }
        } ?? false
        guard dragging.contains(element) || carriedByPlace || carriedByFrame else { return .zero }
        return CGSize(width: dragOffset.width / viewport.zoom, height: dragOffset.height / viewport.zoom)
    }

    // MARK: - Viewport

    private func placeViewport() {
        if let saved = sidebarState.boardViewport(for: viewportKey) {
            viewport = saved
        } else if !board.isEmpty {
            fitAll()
        } else {
            viewport = .initial
        }
    }

    private func fitAll() {
        guard let bounds = board.contentBounds else { return }
        viewport = BoardViewport.fitting(bounds, width: Double(size.width), height: Double(size.height), lens: viewport.lens)
    }

    private func wireInput() {
        input.canvasFrame = { canvasFrame }
        input.onSpace = { spaceHeld = $0 }
        input.onScroll = { point, dx, dy, precise, command in
            if command {
                let factor = precise ? exp(Double(dy) * 0.01) : (dy > 0 ? 1.1 : 1 / 1.1)
                viewport = viewport.zoomed(by: factor, aroundScreen: point)
            } else {
                let scale = precise ? 1.0 : 8.0
                viewport = viewport.panned(byScreenDX: Double(dx) * scale, dy: Double(dy) * scale)
            }
        }
        input.onMagnify = { point, magnification in
            viewport = viewport.zoomed(by: 1 + Double(magnification), aroundScreen: point)
        }
        input.onKey = { press in
            guard let command = BoardKeyMap.command(for: press, isEditingText: BoardInput.isEditingText) else { return false }
            perform(command)
            return true
        }
    }

    private func perform(_ command: BoardCommand) {
        switch command {
        case .delete: board.delete(board.selection)
        case .cancel:
            // Esc peels one layer at a time: a live tool or draft cancels first, back to Select —
            // Focus and the docked inspector are untouched by it. Only once neither remains does
            // Esc turn Focus off, then close the inspector, and only once none of those apply
            // does it fall through to clearing the selection.
            let toolActive = board.tool != .select || inspecting != nil || quickAddAt != nil || arrowDraft != nil || frameDraft != nil
            if toolActive {
                board.tool = .select
                inspecting = nil
                quickAddAt = nil
                arrowDraft = nil
                frameDraft = nil
                return
            }
            if focusOn {
                focusOn = false
                return
            }
            if pinned != nil {
                unpin()
                return
            }
            board.selection = []
        case .undo: board.undo()
        case .redo: board.redo()
        case .fitAll: fitAll()
        case .selectTool: board.tool = .select
        case .componentTool: board.tool = .component(lastKind)
        case .arrowTool: board.tool = .arrow
        case .frameTool: board.tool = .frame
        case .noteTool: board.tool = .note
        case .textTool: board.tool = .text
        case .goUp:
            if let parent = address.up {
                board.saveNow()
                model.showBoard(parent)
            }
        case .pan(let pan):
            viewport = viewport.panned(pan, width: Double(size.width), height: Double(size.height))
        }
    }

    // MARK: - Gestures

    private func select(_ element: BoardModel.Element) {
        if NSEvent.modifierFlags.contains(.shift) {
            if board.selection.contains(element) { board.selection.remove(element) } else { board.selection.insert(element) }
        } else {
            board.selection = [element]
        }
    }

    private func elementDrag(_ element: BoardModel.Element) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.space))
            .onChanged { value in
                if dragging.isEmpty {
                    if !board.selection.contains(element) { board.selection = [element] }
                    dragging = board.selection.filter { if case .arrow = $0 { return false } else { return true } }
                }
                dragOffset = value.translation
            }
            .onEnded { value in
                let delta = BoardPoint(x: Int((value.translation.width / viewport.zoom).rounded()),
                                       y: Int((value.translation.height / viewport.zoom).rounded()))
                let moved = dragging
                dragging = []
                dragOffset = .zero
                board.move(moved, by: delta)
            }
    }

    private func resizeDrag(_ label: String) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.space))
            .onChanged { value in
                guard let rect = board.map.frames.first(where: { $0.label == label })?.rect else { return }
                resizing = (label, BoardRect(x: rect.x, y: rect.y,
                                             w: rect.w + Int(value.translation.width / viewport.zoom),
                                             h: rect.h + Int(value.translation.height / viewport.zoom)))
            }
            .onEnded { _ in
                if let resizing { board.resizeFrame(resizing.label, to: resizing.rect) }
                resizing = nil
            }
    }

    /// The four side handles on a hovered component, on the kind's drawn outline rather than the
    /// box behind it; dragging one draws an arrow. Sized to the component's own box —
    /// `BoardGeometry.size(of:)`, a table's grown box included, not the fixed 176×84 every other
    /// kind still uses.
    private func handles(for component: BoardComponent) -> some View {
        let size = BoardGeometry.size(of: component)
        let inset = BoardShape.insets(for: component.kind)
        let points = [CGPoint(x: CGFloat(size.x) / 2, y: inset.top), CGPoint(x: CGFloat(size.x) - inset.right, y: CGFloat(size.y) / 2),
                      CGPoint(x: CGFloat(size.x) / 2, y: CGFloat(size.y) - inset.bottom), CGPoint(x: inset.left, y: CGFloat(size.y) / 2)]
        return ZStack(alignment: .topLeading) {
            ForEach(points.indices, id: \.self) { index in
                Circle()
                    .fill(Theme.boardBackground)
                    .overlay(Circle().strokeBorder(Theme.accent, lineWidth: 1.5))
                    .frame(width: 10, height: 10)
                    .position(points[index])
                    .gesture(arrowDrag(from: component.name))
            }
        }
        .frame(width: CGFloat(size.x), height: CGFloat(size.y))
    }

    private func arrowDrag(from name: String) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.space))
            .onChanged { value in arrowDraft = (name, value.location) }
            .onEnded { value in
                arrowDraft = nil
                let point = viewport.toCanvas(value.location)
                let dropped = BoardPoint(x: Int(point.x), y: Int(point.y))
                if let target = board.map.components.first(where: { componentRect($0)?.contains(dropped) == true }) {
                    board.addArrow(from: name, to: target.name)
                }
                board.tool = .select
            }
    }

    private func backgroundDragChanged(_ value: DragGesture.Value) {
        if spaceHeld || panStart != nil {
            if panStart == nil { panStart = viewport }
            if let panStart {
                viewport = panStart.panned(byScreenDX: Double(value.translation.width), dy: Double(value.translation.height))
            }
            return
        }
        if board.tool == .frame {
            frameDraft = CGRect(x: min(value.startLocation.x, value.location.x), y: min(value.startLocation.y, value.location.y),
                                width: abs(value.location.x - value.startLocation.x), height: abs(value.location.y - value.startLocation.y))
            return
        }
        guard board.tool == .select else { return }
        marquee = CGRect(x: min(value.startLocation.x, value.location.x), y: min(value.startLocation.y, value.location.y),
                         width: abs(value.location.x - value.startLocation.x), height: abs(value.location.y - value.startLocation.y))
    }

    private func backgroundDragEnded(_ value: DragGesture.Value) {
        if panStart != nil {
            panStart = nil
            return
        }
        if let frameDraft {
            self.frameDraft = nil
            let topLeft = viewport.toCanvas(frameDraft.origin)
            let bottomRight = viewport.toCanvas(CGPoint(x: frameDraft.maxX, y: frameDraft.maxY))
            editingFrame = board.addFrame(BoardRect(x: Int(topLeft.x), y: Int(topLeft.y),
                                                    w: Int(bottomRight.x - topLeft.x), h: Int(bottomRight.y - topLeft.y)))
            frameRenameRefusal = nil
            board.tool = .select
            return
        }
        guard let marquee else { return }
        self.marquee = nil
        let topLeft = viewport.toCanvas(marquee.origin)
        let bottomRight = viewport.toCanvas(CGPoint(x: marquee.maxX, y: marquee.maxY))
        let area = BoardRect(x: Int(topLeft.x), y: Int(topLeft.y),
                             w: Int(bottomRight.x - topLeft.x), h: Int(bottomRight.y - topLeft.y))
        // While Focus is on, a marquee drawn over what looks like empty space must never pick a
        // part it's hiding.
        let picked = BoardModel.marqueePick(in: area, map: board.map, visibleParts: focusVisible?.parts)
        board.selection = NSEvent.modifierFlags.contains(.shift) ? board.selection.union(picked) : picked
    }

    /// A tap on empty canvas places what the tool makes, or — with Select — pins and selects the
    /// arrow under it, or clears the selection and closes the docked inspector.
    private func backgroundTapped(at location: CGPoint) {
        let point = viewport.toCanvas(location)
        switch board.tool {
        case .component(let kind): place(.component(kind), at: point)
        case .note: place(.note, at: point)
        case .text: place(.text, at: point)
        case .frame: place(.frame, at: point)
        case .arrow: board.selection = []
        case .select:
            if let arrow = arrowAt(location) {
                select(.arrow(arrow))
                pinned = .arrow(arrow)
            } else {
                board.selection = []
                unpin()
            }
        }
    }

    private func backgroundDoubleTapped(at location: CGPoint) {
        guard board.tool == .select else { return }
        if let arrow = arrowAt(location) {
            board.selection = [.arrow(arrow)]
            editingArrow = arrow
        } else {
            quickAddAt = viewport.toCanvas(location)
        }
    }

    /// Places one thing centred on `point` (canvas), opens its editor, and returns to Select.
    private func place(_ choice: QuickAddChoice, at point: CGPoint) {
        let x = Int(point.x), y = Int(point.y)
        switch choice {
        case .component(let kind):
            let size = BoardGeometry.componentSize
            if let name = board.addComponent(kind: kind, at: BoardPoint(x: x - size.x / 2, y: y - size.y / 2)) {
                inspecting = name
            }
        case .note:
            let size = BoardGeometry.noteSize
            editingNote = board.addNote(at: BoardPoint(x: x - size.x / 2, y: y - size.y / 2))
        case .text:
            let width = TextLabel.width(of: "Text", style: .label)
            editingText = board.addText(at: BoardPoint(x: x - width / 2, y: y - 10), style: .label, text: "Text", width: width)
        case .frame:
            editingFrame = board.addFrame(BoardRect(x: x - 160, y: y - 100, w: 320, h: 200))
            frameRenameRefusal = nil
        }
        board.tool = .select
    }

    /// Every arrow's route with points matching what is actually drawn on canvas
    /// (endpoints extended into component shape outlines, or drag preview lines).
    private var drawnRoutes: [BoardModel.ArrowKey: BoardRoute] {
        var routes: [BoardModel.ArrowKey: BoardRoute] = [:]
        let componentsByName = Dictionary(uniqueKeysWithValues: board.map.components.map { ($0.name, $0) })
        for (key, route) in board.routes {
            let points = drawnPolyline(for: key, componentsByName: componentsByName) ?? route.points
            routes[key] = BoardRoute(points: points, bundle: route.bundle)
        }
        return routes
    }

    /// The nearest arrow to `location` (a screen point) within the lens and, while Focus is on,
    /// within what it keeps visible — by the canvas-space hit test every caller here shares: a
    /// 6 pt screen tolerance, converted to canvas units by the current zoom, against the arrow's
    /// drawn polyline. A stale key — one `arrowStyle` can no longer resolve, between a delete and
    /// the reroute that follows it — is never hit; a moment's staleness must never let a gone arrow
    /// be hovered or pinned.
    private func arrowAt(_ location: CGPoint) -> BoardModel.ArrowKey? {
        let point = viewport.toCanvas(location)
        return BoardHitTest.arrow(
            atX: Double(point.x), y: Double(point.y), routes: drawnRoutes, tolerance: 6 / viewport.zoom,
            including: { key in
                guard let style = arrowStyle(for: key), viewport.lens.includes(style) else { return false }
                return focusVisible?.arrows.contains(key) ?? true
            })
    }

    /// `key`'s own drawn style, read straight off its source component — `nil` when the key no
    /// longer names a real arrow.
    private func arrowStyle(for key: BoardModel.ArrowKey) -> BoardArrowStyle? {
        board.map.components.first { $0.name == key.from }?.uses[key.to]?.style
    }
}

/// The Board of a project with no map: start from what is running, or start empty.
struct BoardEmptyState: View {
    let runningCount: Int
    let addRunning: () -> Void
    let startEmpty: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Text("No map for this project yet")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Text(runningCount > 0
                 ? "linkC can see \(runningCount) container\(runningCount == 1 ? "" : "s") running for this project. Start from those, or draw it yourself."
                 : "Draw what this project is made of: its databases, services and hosts, and how they talk.")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            HStack(spacing: 8) {
                if runningCount > 0 {
                    Button("Add what's running (\(runningCount))", action: addRunning)
                        .buttonStyle(.borderedProminent)
                }
                Button("Start empty", action: startEmpty)
                    .buttonStyle(.bordered)
            }
            .controlSize(.regular)
            Text("Nothing is written until you add something.")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textTertiary.opacity(0.8))
        }
    }
}

/// A centred notice for a Board that cannot be used as it is.
struct BoardNotice: View {
    let title: String
    let detail: String
    let tone: Color
    let action: (String, () -> Void)

    var body: some View {
        VStack(spacing: 8) {
            Label(title, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tone)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button(action.0, action: action.1)
                .buttonStyle(.bordered)
        }
    }
}

/// A one-line banner across the top of the canvas.
struct BoardBanner: View {
    let text: String
    let tone: Color
    /// `nil` for a quiet banner with nothing to do about it — the watcher being off, say, where
    /// there is no retry that means anything.
    var action: (String, () -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(tone)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
            if let action {
                Button(action.0, action: action.1)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tone)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule().fill(Theme.boardBox))
        .overlay(Capsule().strokeBorder(tone.opacity(0.35), lineWidth: 1))
    }
}
