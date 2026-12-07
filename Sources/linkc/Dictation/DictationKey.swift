import AppKit
import LinkCKit

/// ⌥Q and Esc for dictation through a local key monitor. A local monitor sees only keys sent to linkC's own
/// windows, so ⌥Q in another app is never taken and no Accessibility permission is needed. The rules are
/// `DictationShortcut`'s and the controller's; this holds none.
///
/// Those keys are also the only way to stop, so a dictation ends when linkC is left with no key window (the panel
/// closing, another app coming forward): a microphone nobody can switch off is never left running.
@MainActor
final class DictationKey {
    private var monitor: Any?
    private var resignObserver: (any NSObjectProtocol)?

    func start(for controller: DictationController) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak controller] event in
            guard let controller else { return event }
            if DictationShortcut.matches(modifiers: event.modifierFlags, keyCode: event.keyCode) {
                guard DictationShortcut.takes(state: controller.state, focus: KeyFocus.of(event.window?.firstResponder)) else {
                    return event
                }
                // Swallowed, so the terminal never gets the "œ"; a held key repeats, and toggles once.
                if !event.isARepeat { controller.toggle() }
                return nil
            }
            if DictationShortcut.isEscape(modifiers: event.modifierFlags, keyCode: event.keyCode), controller.escape() {
                return nil
            }
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { [weak controller] _ in
            // The key passes to another linkC window within the same turn; if no window has it by the next
            // turn, linkC has none.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if NSApp.keyWindow == nil { controller?.stopIfListening() }
                }
            }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
    }
}
