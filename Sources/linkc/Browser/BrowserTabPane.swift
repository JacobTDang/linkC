import LinkCKit
import SwiftUI

/// The Browser tab: the repository's Chrome, or a note where it lives in a window. A terminal's tab dropped
/// on its edge splits the project with it.
struct BrowserTabPane: View {
    let model: AppModel
    let project: String

    var body: some View {
        let id = ProjectTabs.browserID(canonical: project)
        Group {
            if let host = model.host(of: id) {
                WindowedNote(model: model, item: host)
            } else {
                BrowserView(model: model, project: project)
            }
        }
        .terminalDropTarget(model: model, target: id, project: project)
    }
}

/// One project's browser, as the tab, a split pane and a window draw it.
struct BrowserView: View {
    let model: AppModel
    let project: String

    var body: some View {
        Group {
            switch model.browsers.shown(in: project) {
            case .running(let port):
                if let root = model.browsers.root(of: project) { BrowserScreen(model: model, root: root, port: port) }
            case .failed(let reason):
                BrowserMessage(text: reason, retry: {
                    Task { await model.browsers.reconnect(in: project) { model.surface(error: $0) } }
                })
            case .starting:
                BrowserMessage(text: "Starting Chrome…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A window restored at launch shows before its project is: its Chrome is started from here too.
        .task(id: project) { await model.browsers.projectShown(project) { model.surface(error: $0) } }
    }
}

/// A line in place of the page: what is happening, or why there is no page, with `reconnect` when it can
/// be tried again.
struct BrowserMessage: View {
    let text: String
    /// Draws `reconnect` when given.
    var retry: (() -> Void)?

    var body: some View {
        VStack(spacing: 8) {
            Text(text)
                .font(Theme.mono())
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            if let retry {
                TUITextButton(label: "reconnect", help: "Connect to the browser again", action: retry)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
