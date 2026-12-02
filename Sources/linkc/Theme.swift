import AppKit
import SwiftUI
import LinkCKit

/// Design tokens for the TUI shell: one solid near-black surface, one raised step, hairline dividers,
/// SF Mono only, and color only where state needs it. Every color, size and font a shell view uses
/// comes from here.
enum Theme {
    // Surface.
    /// The panel and every window: opaque, ~#0B0B0C.
    static let surface = Color(red: 11 / 255, green: 11 / 255, blue: 12 / 255)
    static let surfaceNS = NSColor(srgbRed: 11 / 255, green: 11 / 255, blue: 12 / 255, alpha: 1)
    /// The one raised step, for blocks: the prompt, the selected row and tab (~#161618).
    static let raised = Color(red: 22 / 255, green: 22 / 255, blue: 24 / 255)
    /// The raised step under the pointer (~#1C1C1F).
    static let raisedHover = Color(red: 28 / 255, green: 28 / 255, blue: 31 / 255)
    /// Dividers (~#1F1F22).
    static let hairline = Color(red: 31 / 255, green: 31 / 255, blue: 34 / 255)

    // Text, three tones.
    static let textPrimary = Color(red: 228 / 255, green: 228 / 255, blue: 230 / 255)   // #E4E4E6
    static let textSecondary = Color(red: 154 / 255, green: 154 / 255, blue: 160 / 255) // #9A9AA0
    static let textTertiary = Color(red: 92 / 255, green: 92 / 255, blue: 99 / 255)     // #5C5C63

    /// Periwinkle (~#7C9CF5): focus, selection, meters, the mode badge.
    static let ui = Color(red: 124 / 255, green: 156 / 255, blue: 245 / 255)
    /// Claude coral (~#D97757): needs you, and nothing else in the shell.
    static let accent = Color(red: 0.851, green: 0.467, blue: 0.341)
    static let attention = accent
    /// Amber (~#E5A84B): at work, a usage limit, a context near auto-compact.
    static let working = Color(red: 229 / 255, green: 168 / 255, blue: 75 / 255)
    /// Green (~#5EB59C): a live terminal.
    static let ok = Color(red: 0.369, green: 0.710, blue: 0.612)
    /// Red (~#D9534F): errors.
    static let error = Color(red: 217 / 255, green: 83 / 255, blue: 79 / 255)

    // Kept names the screens (part 2) and the Board still read.
    static let statusRunning = ok
    static let statusWorking = textSecondary
    static let statusError = error
    static let contextWarn = working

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

    // Type: SF Mono only.
    static let bodySize: CGFloat = 12
    static let smallSize: CGFloat = 11

    static func mono(_ size: CGFloat = bodySize, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    /// One character cell of the body font: what the hint bar measures how many hints fit by.
    static let cellWidth: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: bodySize, weight: .regular)
        return font.advancement(forGlyph: font.glyph(withName: "W")).width
    }()

    /// Native brand colors for each AI agent kind. The shell draws agents by name; the Board and the
    /// prompt bar's preview still color them.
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
        case .shell: return Color(white: 0.55)
        }
    }

    /// A card's plane for the screens (part 2 replaces them): the flat raised step, coral when it needs you.
    static func cardSurface(needsYou: Bool, hovering: Bool) -> Color {
        if needsYou { return accent.opacity(hovering ? 0.22 : 0.16) }
        return hovering ? raisedHover : raised
    }

    static let hover = raisedHover
    static let errorWash = error.opacity(0.12)
    static let contentMaxWidth: CGFloat = 560

    // Square everywhere. The panel window alone keeps a corner radius, as its window shape.
    static let panelRadius: CGFloat = 10
    static let terminalRadius: CGFloat = 0
    static let rowRadius: CGFloat = 0

    static let previewHeight: CGFloat = 42

    // Motion: views swap instantly; hover is a color step.
    static let sectionSpring = Animation.linear(duration: 0)
    static let hoverEase = Animation.linear(duration: 0)
    static let viewSwap = Animation.linear(duration: 0)

    // PanelView still reads these until the shell replaces its split.
    static let splitBreakpoint: CGFloat = 600
    static let sidebarWidth: CGFloat = 260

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

/// The shared card treatment: one flat translucent fill, nothing else.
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

extension View {
    /// Render this content as a card on the content plane.
    func planeCard(needsYou: Bool = false, hovering: Bool = false) -> some View {
        modifier(PlaneCard(needsYou: needsYou, hovering: hovering))
    }
}

