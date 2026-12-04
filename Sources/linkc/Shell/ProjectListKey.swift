import AppKit
import LinkCKit

/// ⌥E through a local key monitor, installed while the panel's view is on screen and removed when it goes.
/// A local monitor sees only the keys sent to linkC's own windows, so ⌥E in another app is never taken and
/// no Accessibility permission is needed. The rules are `ProjectListShortcut`'s; this holds none.
@MainActor
final class ProjectListKey {
    /// Whether the panel is narrow enough that the tree fills it, from the layout `PanelView` is drawing.
    var stacked = false
    /// The window the project list lives in, from `WindowReader` — not just any key window, so a sheet,
    /// a torn-off window or a popover being key never folds a column it does not show.
    var window: NSWindow?
    private var monitor: Any?

    func start(for model: AppModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak model] event in
            guard let self, let model, let window = self.window, event.window === window,
                  ProjectListShortcut.matches(modifiers: event.modifierFlags, keyCode: event.keyCode),
                  let collapsed = ProjectListShortcut.collapsedAfter(
                      collapsed: model.preferences.leftColumnCollapsed, canFold: model.leftColumnCanFold,
                      stacked: self.stacked, focus: KeyFocus.of(window.firstResponder)) else { return event }
            // A held key repeats: it is swallowed, but folds the column once.
            if !event.isARepeat { model.preferences.leftColumnCollapsed = collapsed }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
