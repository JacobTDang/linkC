import AppKit
import LinkCKit

/// ⌥H/⌥J/⌥K/⌥L panel & sidebar navigation through a local monitor in linkC's key window.
@MainActor
final class VimArrowKey {
    private var monitor: Any?

    func start(for model: AppModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            guard let model, event.window?.isKeyWindow == true, NSApp.modalWindow == nil,
                  let direction = VimArrowShortcut.direction(modifiers: event.modifierFlags, keyCode: event.keyCode)
            else { return event }
            if !event.isARepeat {
                model.navigatePanel(direction)
            }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
