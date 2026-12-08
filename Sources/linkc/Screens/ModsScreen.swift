import AppKit
import LinkCKit
import SwiftUI

/// Every linkC mod found, with its state, last error and permissions, a toggle for each, and a "trust"
/// button for a repo mod that was declined. What each word says is `ModStatus`'s; this lays them out.
struct ModsScreen: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if let host = model.modHost {
                content(host)
            } else {
                EmptyHint(
                    title: "Mods are off",
                    message: model.modsError ?? "linkC has not started its mods yet.")
            }
        }
    }

    @ViewBuilder private func content(_ host: ModHost) -> some View {
        ScreenHeader(title: "Mods") {
            ChromeButton(systemName: "arrow.clockwise", help: "Look at every mod folder again") {
                Task { await host.rescan() }
            }
        }

        if let problem = host.trustProblem {
            TrustProblemBar(problem: problem, host: host)
        }

        if host.mods.isEmpty {
            EmptyHint(
                title: "No mods",
                message: "A mod is a folder with a mod.json and an index.ts, in linkC's mods folder or in a "
                    + "project's .linkc/mods.",
                actionLabel: "Reveal mods folder", action: revealMods)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 6) {
                    ForEach(groups(host.mods), id: \.title) { group in
                        SectionHeader(title: group.title).padding(.top, 6)
                        ForEach(group.mods) { status in
                            ModRow(status: status, host: host)
                        }
                    }
                    HStack {
                        QuietLink("Reveal mods folder in Finder", action: revealMods)
                        Spacer()
                    }
                    .padding(.top, 8)
                    .padding(.horizontal, 4)
                }
                .readingColumn()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
    }

    /// User mods, then each project's, in the host's order.
    private func groups(_ mods: [ModStatus]) -> [(title: String, mods: [ModStatus])] {
        var groups: [(title: String, mods: [ModStatus])] = []
        for status in mods {
            let title = status.scope.project.map { ($0 as NSString).abbreviatingWithTildeInPath.uppercased() } ?? "USER"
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
                QuietLink("Set the old answers aside and start fresh") {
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
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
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
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(status.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                if let version = status.version {
                    Text(version)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                }
                Text(status.scopeLabel)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Circle().fill(stateColor).frame(width: 6, height: 6)
                    Text(status.stateLabel)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary)
                }
                .fixedSize()
                if status.canTrust {
                    QuietLink("Trust", size: 11) { Task { await host.trust(status.id) } }
                        .help("Trust the code as it is now. linkC asks again if it changes.")
                        .disabled(!host.controlsWork)
                }
                if status.canToggle {
                    Toggle("", isOn: Binding(
                        get: { status.isOn },
                        set: { on in Task { await host.setEnabled(status.id, on) } }))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                        .disabled(!host.controlsWork)
                }
            }
            if let description = status.description {
                Text(description)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(2)
            }
            Text(status.permissionsLabel)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
            if let note = status.note {
                Text(note)
                    .font(.system(size: 11))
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
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous)
                .fill(hovering ? Theme.hover : Color.clear)
        )
        .animation(Theme.hoverEase, value: hovering)
        .onHover { hovering = $0 }
    }
}
