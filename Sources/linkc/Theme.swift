import AppKit
import Observation
import os
import SwiftUI
import LinkCKit

/// Design tokens for the TUI shell: one solid near-black surface, one raised step, hairline dividers,
/// SF Mono only, and color only where state needs it. Every color, size and font a shell view uses
/// comes from here.
enum Theme {
    /// The colors of the theme in use: linkC's own, or the one the user chose from a mod. Read through the
    /// observable `ThemeState`, so a view that draws with one is drawn again when the theme changes.
    private static var palette: ModThemePalette { ThemeState.shared.palette }

    // Surface.
    /// The panel and every window: opaque, ~#0B0B0C in linkC's own theme.
    static var surface: Color { palette.background.color }
    static var surfaceNS: NSColor { palette.background.nsColor }
    /// The one raised step, for blocks: the prompt, the selected row and tab (~#161618).
    static var raised: Color { palette.raised.color }
    /// The raised step under the pointer (~#1C1C1F).
    static var raisedHover: Color { palette.hover.color }
    /// Dividers (~#1F1F22).
    static var hairline: Color { palette.hairline.color }

    // Text, three tones.
    static var textPrimary: Color { palette.textPrimary.color }     // #E4E4E6
    static var textSecondary: Color { palette.textSecondary.color } // #9A9AA0
    static var textTertiary: Color { palette.textTertiary.color }   // #5C5C63

    /// Periwinkle (~#7C9CF5): focus, selection, meters, the mode badge.
    static var ui: Color { palette.focus.color }
    /// Claude coral (~#D97757): needs you, and nothing else in the shell.
    static var accent: Color { palette.attention.color }
    static var attention: Color { accent }
    /// Amber (~#E5A84B): at work, a usage limit, a context near auto-compact.
    static var working: Color { palette.working.color }
    static var workingNS: NSColor { palette.working.nsColor }
    /// Green (~#5EB59C): a live terminal.
    static var ok: Color { palette.success.color }
    static var okNS: NSColor { palette.success.nsColor }
    /// Red (~#D9534F): errors.
    static var error: Color { palette.error.color }

    // Names the screens and the Board read.
    static var statusRunning: Color { ok }
    static var statusWorking: Color { textSecondary }
    static var statusError: Color { error }
    static var contextWarn: Color { working }

    /// The color of a TUI tone.
    static func tone(_ tone: TUITone) -> Color {
        switch tone {
        case .attention: return attention
        case .working: return working
        case .ok: return ok
        case .error: return error
        case .dim: return textTertiary
        case .secondary: return textSecondary
        }
    }

    /// The system look a window takes, so its title bar and stock controls read on the theme's background: dark
    /// on a dark background, light on a light one.
    static var appearanceName: NSAppearance.Name { palette.isDark ? .darkAqua : .aqua }
    /// The same choice for SwiftUI's `colorScheme`.
    static var colorScheme: ColorScheme { palette.isDark ? .dark : .light }

    /// The glyph a status is drawn with: the theme's own for the statuses a theme may restyle (needs you,
    /// working, idle and a plain terminal), otherwise the status's.
    static func glyph(_ status: TUIStatus) -> String {
        let glyphs = ThemeState.shared.glyphs
        let own: Character?
        switch status {
        case .needsYou: own = glyphs.needsYou
        case .working: own = glyphs.working
        case .idle: own = glyphs.idle
        case .shell: own = glyphs.shell
        default: own = nil
        }
        return own.map(String.init) ?? status.glyph
    }

    /// Runs `apply` now, and again after each change of what it reads from `Theme`: for AppKit objects that
    /// copy a color once. `apply` holds its object weakly; once the object is gone it reads nothing, and the
    /// loop ends.
    @MainActor
    static func follow(_ apply: @escaping @MainActor () -> Void) {
        withObservationTracking(apply) {
            Task { @MainActor in follow(apply) }
        }
    }

    // Type: SF Mono only.
    static let bodySize: CGFloat = 12
    static let smallSize: CGFloat = 11

    static func mono(_ size: CGFloat = bodySize, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    /// One character cell of the body font: what the hint bar measures how many hints fit by.
    static let cellWidth = cellWidth(ofSize: bodySize)
    /// One character cell of the small font, for the system bar's own measure.
    static let smallCellWidth = cellWidth(ofSize: smallSize)

    private static func cellWidth(ofSize size: CGFloat) -> CGFloat {
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        return font.advancement(forGlyph: font.glyph(withName: "W")).width
    }

    /// Native brand colors for each AI agent kind. The shell draws agents by name; the agent pill (the
    /// blackboard, dashboard, activity and terminals screens) and the prompt bar's preview still color them.
    static func agentColor(_ agent: AgentKind) -> Color {
        switch agent {
        case .claude: return Color(red: 217/255, green: 119/255, blue: 87/255) // #D97757
        case .agy: return Color(red: 122/255, green: 162/255, blue: 247/255)   // #7AA2F7
        case .cursor: return Color(red: 0/255, green: 229/255, blue: 255/255)  // #00E5FF
        case .codex: return Color(red: 16/255, green: 163/255, blue: 127/255)  // #10A37F
        case .grok: return Color(red: 229/255, green: 229/255, blue: 234/255)  // #E5E5EA
        case .opencode: return Color(red: 250/255, green: 178/255, blue: 131/255) // #FAB283
        case .freebuff: return Color(red: 251/255, green: 240/255, blue: 223/255) // #FBF0DF
        case .kilo: return Color(red: 97/255, green: 122/255, blue: 145/255) // #617A91
        case .crush: return Color(red: 107/255, green: 80/255, blue: 255/255)  // #6B50FF
        case .dsh: return Color(red: 77/255, green: 107/255, blue: 254/255)    // #4D6BFE
        case .shell: return Color(white: 0.55)
        }
    }

    /// A card's plane: the flat raised step, coral when it needs you.
    static func cardSurface(needsYou: Bool, hovering: Bool) -> Color {
        if needsYou { return accent.opacity(hovering ? 0.22 : 0.16) }
        return hovering ? raisedHover : raised
    }

    static var hover: Color { raisedHover }
    static var errorWash: Color { error.opacity(0.12) }
    /// The faint UI-blue wash inside the attention block's box.
    static var uiWash: Color { ui.opacity(0.1) }
    static let contentMaxWidth: CGFloat = 560

    // Square everywhere. The panel window alone keeps a corner radius, as its window shape.
    static let panelRadius: CGFloat = 10
    static let terminalRadius: CGFloat = 0
    static let rowRadius: CGFloat = 0

    static let previewHeight: CGFloat = 42

    // Motion (`Motion` has the timings): hover is a color step.
    static let hoverEase = Animation.linear(duration: 0)
    /// Rows that open or fold. None with Reduce Motion: they are there, or not.
    static func fold(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: Motion.fold)
    }

    // The board: a quiet dark canvas, a faint dot grid, and warm sticky notes.
    static let boardBackground = Color(red: 0.071, green: 0.071, blue: 0.078)
    static let boardDot = Color.white.opacity(0.075)
    static let boardFrameFill = Color.white.opacity(0.02)
    static let boardFrameStroke = Color.white.opacity(0.13)
    static let boardArrow = Color.white.opacity(0.45)
    static let boardBox = Color(red: 0.149, green: 0.149, blue: 0.169)
    static let boardBoxStroke = Color.white.opacity(0.09)
    /// A cylinder's top rim, lighter than the box fill so it reads as the lid.
    static let boardCylinderRim = Color(red: 0.173, green: 0.173, blue: 0.204)
    static let noteFill = Color(red: 0.231, green: 0.204, blue: 0.137)
    static let noteText = Color(red: 0.937, green: 0.886, blue: 0.749)

    // The new AI-agent and hardware kinds' accent outlines (from the approved palettes mockup).
    /// Router, control unit and human-in-the-loop outlines (~#E6C07B).
    static let boardGold = Color(red: 0.902, green: 0.753, blue: 0.482)
    /// The state kind's outline (~#B39DDB).
    static let boardViolet = Color(red: 0.702, green: 0.616, blue: 0.859)
    /// MCP and start-pill outlines (~#7CC4A0).
    static let boardGreen = Color(red: 0.486, green: 0.769, blue: 0.627)
    /// Every hardware kind's outline (~#8A9BB8).
    static let boardHardwareStroke = Color(red: 0.541, green: 0.608, blue: 0.722)
    /// A conditional or control arrow's dashed line, arrowhead and pill text — the same gold as
    /// the router and control unit outlines above.
    static let boardConditional = boardGold

    // The new AI-agent kinds' own glyph colours (from the approved palettes mockup).
    /// The agent kind's sparkle glyph (~#E8A27F).
    static let boardAgentGlyph = Color(red: 0.910, green: 0.635, blue: 0.498)
    /// The tool kind's wrench glyph, and the vector store's dot grid and memory's history glyph
    /// (~#9FB4D8).
    static let boardGlyphBlue = Color(red: 0.624, green: 0.706, blue: 0.847)
    /// The prompt kind's document glyph (~#C9B27C).
    static let boardPromptGlyph = Color(red: 0.788, green: 0.698, blue: 0.486)
    /// The clock kind's square-wave glyph (~#8AB4F8).
    static let boardClockGlyph = Color(red: 0.541, green: 0.706, blue: 0.973)
    /// A bus arrow's slash mark and bit-width digits — kind-neutral, unlike the line itself
    /// (~#C9C9D3).
    static let boardBusMark = Color(red: 0.788, green: 0.788, blue: 0.827)
    /// The hover card's and the docked inspector's plane — a shade darker than `boardBox`, from
    /// the approved mockup (~#232327).
    static let boardCardFill = Color(red: 0.137, green: 0.137, blue: 0.153)
}

/// The theme linkC draws with now. `Theme` reads its palette from here, and being observable is what makes a
/// view that draws with a themed color draw again when the theme changes. It is read from anywhere (the board
/// draws with themed colors off the main actor's own functions) and changed only by `apply`, on the main actor.
final class ThemeState: Observable, Sendable {
    static let shared = ThemeState()

    private struct Snapshot: Sendable {
        var palette = ModThemePalette.linkC
        var glyphs = ModThemeGlyphs()
    }

    private let registrar = ObservationRegistrar()
    private let snapshot = OSAllocatedUnfairLock(initialState: Snapshot())

    var palette: ModThemePalette {
        registrar.access(self, keyPath: \.palette)
        return snapshot.withLock { $0.palette }
    }

    var glyphs: ModThemeGlyphs {
        registrar.access(self, keyPath: \.glyphs)
        return snapshot.withLock { $0.glyphs }
    }

    /// Draws with `choice`: a mod's theme, or linkC's own for the built-in one and for a chosen theme that no
    /// mod defines now. Only what changed is announced, so a theme that reloads with the same colors redraws
    /// nothing.
    @MainActor
    func apply(_ choice: ThemeChoice) {
        let palette = choice.theme?.palette ?? .linkC
        if snapshot.withLock({ $0.palette }) != palette {
            registrar.withMutation(of: self, keyPath: \.palette) { snapshot.withLock { $0.palette = palette } }
        }
        let glyphs = choice.theme?.glyphs ?? ModThemeGlyphs()
        if snapshot.withLock({ $0.glyphs }) != glyphs {
            registrar.withMutation(of: self, keyPath: \.glyphs) { snapshot.withLock { $0.glyphs = glyphs } }
        }
    }
}

extension ModThemePalette {
    /// linkC's own colors, as `Theme` has always drawn them.
    static let linkC = ModThemePalette(
        background: ModColor(r: 11, g: 11, b: 12), raised: ModColor(r: 22, g: 22, b: 24), hover: ModColor(r: 28, g: 28, b: 31),
        hairline: ModColor(r: 31, g: 31, b: 34),
        textPrimary: ModColor(r: 228, g: 228, b: 230), textSecondary: ModColor(r: 154, g: 154, b: 160),
        textTertiary: ModColor(r: 92, g: 92, b: 99),
        focus: ModColor(r: 124, g: 156, b: 245), attention: ModColor(r: 217, g: 119, b: 87), working: ModColor(r: 229, g: 168, b: 75),
        success: ModColor(r: 94, g: 181, b: 156), error: ModColor(r: 217, g: 83, b: 79))
}

extension ModColor {
    var color: Color { Color(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255) }
    var nsColor: NSColor { NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1) }
}

/// The shared card treatment: one flat fill, nothing else.
private struct PlaneCard: ViewModifier {
    let needsYou: Bool
    let hovering: Bool

    func body(content: Content) -> some View {
        content
            .background(
                Rectangle()
                    .fill(Theme.cardSurface(needsYou: needsYou, hovering: hovering))
            )
    }
}

/// The part of an entrance that moves, and the part that brightens: they run at their own pace.
private struct EntranceMove: ViewModifier {
    let entrance: Motion.Entrance

    func body(content: Content) -> some View {
        content
            .scaleEffect(x: entrance.scaleX, y: entrance.scaleY, anchor: UnitPoint(x: entrance.pivot, y: 0.5))
            .offset(x: entrance.x, y: entrance.y)
    }
}

extension AnyTransition {
    /// How a view that takes another's place comes in; the one it replaces goes at once, and with it any claim on the
    /// keyboard. It carries its own animation, so nothing beside it moves: a terminal must never be sized in steps.
    static func entrance(_ move: NavigationMove? = nil, style: Motion.Style = .slide, reduceMotion: Bool) -> AnyTransition {
        let entrance = Motion.entrance(move, style: style, reduceMotion: reduceMotion), curve = entrance.curve
        let moves = AnyTransition.modifier(active: EntranceMove(entrance: entrance), identity: EntranceMove(entrance: .rest))
            .animation(.timingCurve(curve.x1, curve.y1, curve.x2, curve.y2, duration: Motion.arrive))
        let brightens = AnyTransition.modifier(active: EntranceOpacity(opacity: entrance.opacity), identity: EntranceOpacity(opacity: 1))
            .animation(.easeOut(duration: Motion.enter))
        return .asymmetric(insertion: moves.combined(with: brightens), removal: .identity)
    }
}

private struct EntranceOpacity: ViewModifier {
    let opacity: Double

    func body(content: Content) -> some View { content.opacity(opacity) }
}

extension View {
    /// Render this content as a card on the content plane.
    func planeCard(needsYou: Bool = false, hovering: Bool = false) -> some View {
        modifier(PlaneCard(needsYou: needsYou, hovering: hovering))
    }
}

