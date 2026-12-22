import AppKit
import LinkCKit
import QuartzCore
import SwiftUI

/// The braille spinner, one cell wide like every other glyph (braille comes from a fallback font with a
/// wider advance). It turns only while the panel is visible; under Reduce Motion it is a still `●`.
///
/// Core Animation turns it. A `TimelineView` here made SwiftUI lay the whole window out on every frame of the
/// screen, for as long as any session worked.
struct TUISpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.panelVisible) private var panelVisible

    var body: some View {
        Group {
            // A theme's own glyph for working is drawn still, in the spinner's place: the spinner would hide it.
            if reduceMotion || !panelVisible || ThemeState.shared.glyphs.working != nil {
                Text(Theme.glyph(.working))
            } else {
                // The hidden glyph gives the spinner a text's size and baseline.
                Text(TUIGlyph.spinnerFrames[0]).hidden()
                    .overlay { SpinnerLayer(color: Theme.workingNS) }
            }
        }
        .font(Theme.mono())
        .foregroundStyle(Theme.working)
        .frame(width: Theme.cellWidth)
        .accessibilityLabel("working")
    }
}

private struct SpinnerLayer: NSViewRepresentable {
    let color: NSColor

    func makeNSView(context: Context) -> SpinnerView { SpinnerView(color: color) }
    func updateNSView(_ view: SpinnerView, context: Context) { view.color = color }
}

private final class SpinnerView: NSView {
    var color: NSColor {
        didSet { if color != oldValue { spin() } }
    }

    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .center
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// A click on the glyph is a click on its row.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        spin()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        spin()
    }

    private func spin() {
        guard let layer, let scale = window?.backingScaleFactor else { return }
        let frames = SpinnerImages.frames(color: color, scale: scale)
        let turn = CAKeyframeAnimation(keyPath: "contents")
        turn.values = frames
        turn.calculationMode = .discrete
        turn.duration = TUIGlyph.spinnerInterval * Double(frames.count)
        turn.repeatCount = .infinity
        // One start for all of them, so every spinner on screen shows the same frame.
        turn.beginTime = 1
        turn.isRemovedOnCompletion = false
        layer.contentsScale = scale
        layer.contents = frames.first
        layer.add(turn, forKey: "spin")
    }
}

/// The spinner's frames as images, kept for the last color and scale: every spinner on a screen shares them.
@MainActor
private enum SpinnerImages {
    private static var kept: (color: NSColor, scale: CGFloat, frames: [CGImage])?

    static func frames(color: NSColor, scale: CGFloat) -> [CGImage] {
        if let kept, kept.color == color, kept.scale == scale { return kept.frames }
        let font = NSFont.monospacedSystemFont(ofSize: Theme.bodySize, weight: .regular)
        let frames = TUIGlyph.spinnerFrames.compactMap { image(of: $0, font: font, color: color, scale: scale) }
        kept = (color, scale, frames)
        return frames
    }

    private static func image(of glyph: String, font: NSFont, color: NSColor, scale: CGFloat) -> CGImage? {
        let text = NSAttributedString(string: glyph, attributes: [.font: font, .foregroundColor: color])
        let size = text.size()
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        text.draw(at: .zero)
        return context.makeImage()
    }
}
