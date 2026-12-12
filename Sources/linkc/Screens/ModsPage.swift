import AppKit
import LinkCKit
import SwiftUI

/// Settings > Mods: every linkC mod found, with its state, last error and permissions, a switch for each, and a
/// "trust" button for a repo mod that was declined. What each word says is `ModStatus`'s; this lays them out.
struct ModsPage: View {
    let model: AppModel

    var body: some View {
        if let host = model.modHost {
            content(host)
        } else {
            if let modsError = model.modsError {
                SettingsNote("× " + modsError, tone: Theme.error)
            } else {
                SettingsNote("linkC has not started its mods yet.")
            }
        }
    }

    @ViewBuilder private func content(_ host: ModHost) -> some View {
        if let problem = host.trustProblem {
            TrustProblemBar(problem: problem, host: host)
        }
        if host.mods.isEmpty {
            SettingsNote("No mods. A mod is a folder with a mod.json and an index.ts, in linkC's mods folder or in a "
                         + "project's .linkc/mods.")
        }
        ForEach(groups(host.mods), id: \.title) { group in
            TUISectionHeader(title: group.title, qualifier: "\(group.mods.count)")
            ForEach(group.mods) { status in
                ModRow(status: status, host: host)
            }
        }
        SettingsActions {
            TUITextButton(label: "reveal folder", help: "Show linkC's mods folder in Finder", action: revealMods)
            TUITextButton(label: "rescan", help: "Look at every mod folder again") {
                Task { await host.rescan() }
            }
        }
    }

    /// User mods, then each project's, in the host's order.
    private func groups(_ mods: [ModStatus]) -> [(title: String, mods: [ModStatus])] {
        var groups: [(title: String, mods: [ModStatus])] = []
        for status in mods {
            let title = status.scope.project.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "user"
            if let index = groups.firstIndex(where: { $0.title == title }) {
                groups[index].mods.append(status)
            } else {
                groups.append((title, [status]))
            }
        }
        return groups
    }

    private func revealMods() {
        NSWorkspace.shared.activateFileViewerSelecting([ModLoader.defaultUserModsDirectory])
    }
}

/// Shown while no mod can run because the saved answers about mods cannot be read: why, and the one way
/// out. The old data is kept under a new name, not deleted.
private struct TrustProblemBar: View {
    let problem: String
    let host: ModHost

    @State private var resetFailure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("× mods are off: " + problem)
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.error)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TUITextButton(label: "set the old answers aside and start fresh",
                              help: "The old answers are kept under a new name, not deleted") {
                    Task {
                        do { try await host.resetTrustData() } catch { resetFailure = error.localizedDescription }
                    }
                }
                Spacer()
            }
            if let resetFailure {
                Text("× " + resetFailure)
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(Theme.error)
            }
        }
        .padding(.horizontal, SettingsLayout.inset)
        .padding(.vertical, 4)
    }
}

/// One mod: name, version, scope, state, its permissions, and its last error when it has one.
private struct ModRow: View {
    let status: ModStatus
    let host: ModHost

    @State private var hovering = false

    private var stateColor: Color {
        switch status.state {
        case .on: return Theme.statusRunning
        case .off: return Theme.textTertiary
        case .declined: return Theme.contextWarn
        case .error: return Theme.statusError
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                Text(status.name)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                if let version = status.version {
                    Text(version)
                        .font(Theme.mono(Theme.smallSize))
                        .foregroundStyle(Theme.textTertiary)
                }
                Spacer(minLength: 8)
                Text("● ").foregroundStyle(stateColor) + Text(status.stateLabel).foregroundStyle(Theme.textSecondary)
                if status.canTrust {
                    TUITextButton(label: "trust", tone: Theme.accent,
                                  help: "Trust the code as it is now. linkC asks again if it changes.") {
                        Task { await host.trust(status.id) }
                    }
                    .disabled(!host.controlsWork)
                }
                if status.canToggle {
                    Toggle("", isOn: Binding(
                        get: { status.isOn },
                        set: { on in Task { await host.setEnabled(status.id, on) } }))
                        .settingsSwitch()
                        .disabled(!host.controlsWork)
                }
            }
            .font(Theme.mono())
            .help(status.scopeLabel)
            Text(([status.description].compactMap { $0 } + [status.permissionsLabel]).joined(separator: " · "))
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(([status.description].compactMap { $0 } + ["Permissions: " + status.permissionsLabel])
                    .joined(separator: "\n"))
            if let note = status.note {
                Text(note)
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(Theme.contextWarn)
                    .lineLimit(2)
            }
            if let error = status.lastError {
                Text("× " + error)
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(Theme.error)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, SettingsLayout.inset)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tuiRow(selected: false, hovering: hovering)
        .onHover { hovering = $0 }
    }
}
