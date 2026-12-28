import AppKit
import LinkCKit

/// Translates ⌥H/⌥J/⌥K/⌥L into Left/Down/Up/Right arrow key events in linkC's key window.
@MainActor
final class VimArrowKey {
    private var monitor: Any?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window?.isKeyWindow == true,
                  let direction = VimArrowShortcut.direction(modifiers: event.modifierFlags, keyCode: event.keyCode)
            else { return event }
            let chars = direction.character
            return NSEvent.keyEvent(
                with: event.type,
                location: event.locationInWindow,
                modifierFlags: VimArrowShortcut.translatedModifiers(from: event.modifierFlags),
                timestamp: event.timestamp,
                windowNumber: event.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: event.isARepeat,
                keyCode: direction.arrowKeyCode
            ) ?? event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
