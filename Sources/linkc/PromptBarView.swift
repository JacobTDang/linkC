import SwiftUI
import LinkCKit

/// The prompt block at the bottom of the center, shown while ⌘K has it open: type a task, see which agent,
/// model and effort the router picks for it, and Enter opens that session here. Tab picks the next agent
/// that could take it and Shift-Tab the previous one; Esc clears, and closes the block when already empty.
/// In a project with an orchestrator session Enter sends the text there and shows it, and Option-Enter sends it
/// without leaving what is on screen; Tab goes on to the agents for a new session.
struct PromptBarView: View {
    @Bindable var bar: PromptBar
    /// The project on screen, which the session opens in: the pick is read again when it changes.
    let project: String?
    /// Bumped by ⌘K; each change puts the cursor in the field.
    let focusRequest: Int
    /// The field gained or lost the keyboard.
    let onFocusChange: (Bool) -> Void
    /// The block closes: the field lost the keyboard with nothing typed, or the block left the screen.
    let onClose: () -> Void
    /// Esc on an empty field closes the block and gives the keyboard back to the terminal.
    let onEscapeClose: () -> Void

    var body: some View {
        PromptBarField(
            text: $bar.text, line: bar.line, isOpening: bar.isOpening, isBound: bar.isBound, focusRequest: focusRequest,
            onSubmit: { bar.submit() }, onSubmitStaying: { bar.submit(staying: true) }, onTab: { bar.cycleAgent(backward: $0) != nil }, onEscape: { bar.clear() },
            onFocusChange: onFocusChange, onClose: onClose, onEscapeClose: onEscapeClose)
            .onChange(of: project) { _, _ in bar.projectChanged() }
            .onAppear { bar.opened() }
            .onChange(of: focusRequest) { _, _ in bar.opened() }
    }
}

/// The field and its preview line, drawn from plain values so it can be looked at without the app.
struct PromptBarField: View {
    @Binding var text: String
    let line: PromptBarLine
    let isOpening: Bool
    /// Enter sends to the project's orchestrator, not to a new session.
    let isBound: Bool
    let focusRequest: Int
    let onSubmit: () -> Void
    /// Option-Enter while bound: sends without leaving what is on screen.
    let onSubmitStaying: () -> Void
    /// Moves the pick to the next agent, or the previous one for Shift-Tab; false when there is none
    /// to move to, and the key moves focus as usual.
    let onTab: (_ backward: Bool) -> Bool
    let onEscape: () -> Void
    let onFocusChange: (Bool) -> Void
    let onClose: () -> Void
    let onEscapeClose: () -> Void

    @FocusState private var focused: Bool
    /// Whether the field had the keyboard when Enter started opening a pick.
    @State private var hadFocusWhenOpening = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            TextField(isBound ? "message the orchestrator" : "describe a task — linkC picks the agent", text: $text)
                .textFieldStyle(.plain)
                .font(Theme.mono())
                .foregroundStyle(Theme.textPrimary)
                .focused($focused)
                .disabled(isOpening)
                // Disabling a focused field ends its editing on macOS. Give the focus back once the pick is
                // open or waits to be confirmed, so the second Enter lands in the field.
                .onChange(of: isOpening) { wasOpening, opening in
                    if opening { hadFocusWhenOpening = focused } else if wasOpening, hadFocusWhenOpening { focused = true }
                }
                .onSubmit(onSubmit)
                // Reaches the field before its editor, which would put a line break in the text.
                .onKeyPress(keys: [.return], phases: .down) { press in
                    guard isBound, press.modifiers.contains(.option) else { return .ignored }
                    onSubmitStaying()
                    return .handled
                }
                // Both reach the field before its editor moves focus. Shift-Tab arrives as backtab (U+0019).
                .onKeyPress(.tab) { onTab(false) ? .handled : .ignored }
                .onKeyPress(KeyEquivalent("\u{19}")) { onTab(true) ? .handled : .ignored }
                // The first Esc clears the bar; one on an empty bar closes it and returns the keyboard.
                .onKeyPress(.escape) {
                    let wasEmpty = text.isEmpty
                    onEscape()
                    if wasEmpty { onEscapeClose() }
                    return .handled
                }
            PromptBarPreviewLine(line: line, palette: .theme)
                .font(Theme.mono(Theme.smallSize))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.raised)
        .overlay(alignment: .leading) { Rectangle().fill(Theme.ui).frame(width: 2) }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onAppear { focused = true }
        .onChange(of: focusRequest) { _, _ in focused = true }
        .onChange(of: focused) { _, isFocused in
            onFocusChange(isFocused)
            if !isFocused && text.isEmpty && !isOpening { onClose() }
        }
        // The block's open and focused flags live in the model, so a block that leaves the screen (a screen
        // opens, the layout swaps panes, the project closes) clears them. The next mount is then ⌘K's, and
        // `.onAppear` takes the keyboard only for it. What was typed stays in the prompt model.
        .onDisappear {
            onFocusChange(false)
            onClose()
        }
    }
}

extension PromptBarPreviewLine.Palette {
    /// The line in linkC's own colours.
    static let theme = PromptBarPreviewLine.Palette(
        quiet: Theme.textTertiary, secondary: Theme.textSecondary, error: Theme.statusError, accent: Theme.ui,
        agent: { Theme.agentColor($0) })
}
