import LinkCKit
import SwiftUI

/// Settings > Servers: the user's own tool servers, one row each, with what runs of it now, a switch for the sessions
/// opened from now on, and a close for the copies that run. What each row says is `ToolServerMonitor`'s.
struct ServersPage: View {
    let model: AppModel

    /// Seconds between two readings while the page is on screen.
    private static let interval = 5.0

    @State private var monitor: ToolServerMonitor?

    var body: some View {
        SettingRow(title: "tool servers on first use",
                   detail: "A Claude session starts each of your MCP servers when it first calls it, not when it "
                       + "opens. Saves memory. Applies to sessions opened or restarted from now on.") {
            Toggle("", isOn: Binding(
                get: { model.preferences.startsToolServersOnFirstUse },
                set: { model.preferences.startsToolServersOnFirstUse = $0 }
            ))
            .settingsSwitch()
        }
        TUISectionHeader(title: "tool servers", qualifier: monitor.map { "\($0.servers.count)" })
        SettingsNote("Off: sessions opened or restarted from now on do not get the server. Close: stops the copies that "
                     + "run now. Your own config files are not changed.")
        if let monitor {
            if let problem = monitor.problem {
                SettingsNote(problem, tone: Theme.error)
            }
            ForEach(monitor.servers) { server in
                ServerRow(server: server, monitor: monitor, preferences: model.preferences)
            }
        }
        SettingsNote("Copies are counted and closed in Claude sessions only. Not listed: linkC's own servers, and those "
                     + "of a project, a plugin or your claude.ai account.")
            // Read only while the page is on screen: closing the panel or leaving the page ends the task.
            .task(id: model.panelVisible) {
                guard model.panelVisible, let coordinator = model.coordinator else { return }
                let monitor = monitor ?? coordinator.makeToolServerMonitor()
                self.monitor = monitor
                while !Task.isCancelled {
                    await monitor.refresh()
                    do { try await Task.sleep(for: .seconds(Self.interval)) } catch { return }
                }
            }
    }
}

private struct ServerRow: View {
    let server: UserToolServer
    let monitor: ToolServerMonitor
    let preferences: AppPreferences

    private var isOn: Bool { !preferences.switchedOffToolServers.contains(server.name) }
    private var isClosing: Bool { monitor.closing.contains(server.name) }

    var body: some View {
        SettingRow(title: server.name, detail: monitor.detail(of: server, isOn: isOn)) {
            HStack(spacing: 10) {
                if isClosing {
                    Text("closing…")
                        .font(Theme.mono())
                        .foregroundStyle(Theme.textTertiary)
                } else if monitor.canClose(server.name) {
                    TUITextButton(label: "close", tone: Theme.accent, help: "Stop the running copies of \(server.name) now") {
                        Task { await monitor.close(server.name) }
                    }
                }
                Toggle(server.name, isOn: Binding(
                    get: { isOn },
                    set: { isOn in
                        if isOn {
                            preferences.switchedOffToolServers.remove(server.name)
                        } else {
                            preferences.switchedOffToolServers.insert(server.name)
                        }
                    }
                ))
                .settingsSwitch()
            }
        }
        switch monitor.outcome[server.name] {
        case .closed(let count):
            SettingsNote("Closed \(count) \(count == 1 ? "copy" : "copies").")
        case .failed(let problem):
            SettingsNote("× " + problem, tone: Theme.error)
        case .asks(let question):
            SettingsNote(question, tone: Theme.contextWarn)
            SettingsActions {
                TUITextButton(label: "close anyway", tone: Theme.contextWarn, help: "Stop the copies; the calls fail") {
                    Task { await monitor.close(server.name, confirmed: true) }
                }
                TUITextButton(label: "keep", help: "Leave the copies running") { monitor.keep(server.name) }
            }
        case nil:
            EmptyView()
        }
    }
}
