import LinkCKit
import SwiftUI

/// The user's messages beside the terminal, a tick for each, the one on screen brighter. The pointer on the rail
/// shows a message and the last words of its answer; a click, or letting go of a drag, takes the terminal there.
struct PromptRailView: View {
    static let width: CGFloat = 14
    private static let openWidth: CGFloat = 26
    private static let cardWidth: CGFloat = 340
    private static let stepHeight: CGFloat = 18

    let marks: [PromptMark]
    let current: Int?
    let onPick: (Int) -> Void

    @State private var pointed: Int?
    @State private var isOverRail = false

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let layout = PromptRailLayout(count: marks.count, room: height * 0.5)
            let top = ((height - layout.height) / 2).rounded()
            ZStack(alignment: .topLeading) {
                // Under the ticks while they are long: they reach over the terminal's first letters.
                if isOverRail {
                    Theme.surface
                        .frame(width: Self.openWidth, height: layout.height + 2 * (PromptRailLayout.spacing + Self.stepHeight))
                        .offset(y: top - PromptRailLayout.spacing - Self.stepHeight)
                        .allowsHitTesting(false)
                }
                ticks(layout)
                    .offset(y: top)
                    .allowsHitTesting(false)
                if isOverRail { steps(layout, top: top) }
                Color.clear
                    .frame(width: Self.width, height: layout.height + PromptRailLayout.spacing * 2)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let point) = phase { pointed = layout.item(at: point.y - PromptRailLayout.spacing) } else { pointed = nil }
                    }
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { pointed = layout.item(at: $0.location.y - PromptRailLayout.spacing) }
                        .onEnded { onPick(layout.item(at: $0.location.y - PromptRailLayout.spacing)) })
                    .offset(y: top - PromptRailLayout.spacing)
                if let pointed, marks.indices.contains(pointed) {
                    card(marks[pointed])
                        .alignmentGuide(.top) { card in
                            let middle = top + layout.offset(ofTick: layout.tick(of: pointed))
                            return -min(max(0, middle - card.height / 2), max(0, height - card.height))
                        }
                        .offset(x: Self.openWidth + 2)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .frame(width: Self.width)
        .onHover { isOverRail = $0 }
        .accessibilityElement()
        .accessibilityLabel("Your messages")
        .accessibilityValue(current.map { "\($0 + 1) of \(marks.count)" } ?? "")
        .accessibilityAdjustableAction { direction in
            step(direction == .increment ? 1 : -1)
        }
    }

    private func ticks(_ layout: PromptRailLayout) -> some View {
        let here = current.map(layout.tick(of:))
        let under = pointed.map(layout.tick(of:))
        return Canvas { context, _ in
            for tick in 0..<layout.ticks {
                let distance = under.map { abs($0 - tick) } ?? .max
                let rest: CGFloat = tick == here ? 7 : 4
                let width: CGFloat = switch distance { case 0: 18; case 1: 13; case 2: 9; default: rest }
                let color = tick == here ? Theme.ui : distance == 0 ? Theme.textPrimary : Theme.textTertiary.opacity(isOverRail ? 1 : 0.6)
                context.fill(Path(roundedRect: CGRect(x: 3, y: layout.offset(ofTick: tick) + 4, width: width, height: 2), cornerRadius: 1),
                             with: .color(color))
            }
        }
        .frame(width: 24, height: layout.height + 10)
        .offset(y: -5)
    }

    @ViewBuilder private func steps(_ layout: PromptRailLayout, top: CGFloat) -> some View {
        stepButton("▴", help: "Previous message", by: -1)
            .offset(y: top - PromptRailLayout.spacing - Self.stepHeight)
        stepButton("▾", help: "Next message", by: 1)
            .offset(y: top + layout.height + PromptRailLayout.spacing)
    }

    private func stepButton(_ glyph: String, help: String, by offset: Int) -> some View {
        let isOn = target(offset) != nil
        return Button { step(offset) } label: {
            Text(glyph)
                .font(Theme.mono())
                .foregroundStyle(isOn ? Theme.textSecondary : Theme.textTertiary.opacity(0.5))
                .frame(width: Self.width, height: Self.stepHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isOn)
        .help(help)
    }

    private func target(_ offset: Int) -> Int? {
        let next = (current ?? marks.count) + offset
        return marks.indices.contains(next) ? next : nil
    }

    private func step(_ offset: Int) {
        if let next = target(offset) { onPick(next) }
    }

    private func card(_ mark: PromptMark) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(mark.text).foregroundStyle(Theme.textPrimary).lineLimit(2)
            if let reply = mark.reply {
                Text(reply).foregroundStyle(Theme.textSecondary).lineLimit(3)
            }
        }
        .font(Theme.mono(Theme.smallSize))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(width: Self.cardWidth, alignment: .leading)
        .background(Theme.raised)
        .overlay { Rectangle().strokeBorder(Theme.hairline) }
    }
}

/// The rail for the terminal that shows. Its body alone reads the messages and the place, so neither redraws the pane.
struct PromptRailHost: View {
    let model: AppModel
    let session: TerminalSession
    let id: String

    @State private var rail = PromptRail()

    var body: some View {
        let marks = model.usage.sessionPrompts(id)
        ZStack {
            if rail.isAvailable, marks.count > 1 {
                PromptRailView(marks: marks, current: rail.current) { index in
                    rail.go(to: index) { model.navigationMessage.show("That message is no longer on this agent's screen") }
                }
            }
        }
        .onChange(of: marks, initial: true) { rail.follow(session, marks: marks) }
        .onChange(of: ObjectIdentifier(session)) { rail.follow(session, marks: marks) }
        .onDisappear { rail.stop() }
    }
}
