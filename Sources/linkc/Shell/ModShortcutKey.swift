import AppKit
import LinkCKit

/// A mod command's shortcut through a local key monitor, installed once at start-up. A local monitor sees
/// only the keys sent to linkC's own windows, so a shortcut works while linkC is key and is never taken
/// from another app, and no Accessibility permission is needed. Which command a key press is, and which
/// commands are on offer in the project on screen, are `ModHost`'s; this holds none of it.
@MainActor
final class ModShortcutKey {
    private var monitor: Any?

    func start(for model: AppModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            // An alert or sheet being modal keeps every key for itself.
            guard let model, let host = model.modHost, NSApp.modalWindow == nil,
                  let command = host.command(
                      forKeyCode: event.keyCode, modifiers: event.modifierFlags, project: model.currentProject)
            else { return event }
            // A held key repeats: it is swallowed, but runs the command once.
            if !event.isARepeat { host.run(command) }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
