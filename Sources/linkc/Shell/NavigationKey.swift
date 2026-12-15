import AppKit
import LinkCKit

/// App-wide navigation shortcuts through a local monitor. Local monitors only see events delivered to
/// linkC, and the key-window check keeps alerts and a linkC window that is not key from taking the keys.
@MainActor
final class NavigationKey {
    private var monitor: Any?

    func start(for model: AppModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            guard let model, event.window?.isKeyWindow == true, NSApp.modalWindow == nil,
                  let action = NavigationShortcut.action(modifiers: event.modifierFlags, keyCode: event.keyCode)
            else { return event }
            if !event.isARepeat {
                switch action {
                case .back: model.navigateBack()
                case .attention: model.cycleAttention()
                case .forward: model.navigateForward()
                }
            }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
