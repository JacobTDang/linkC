import LinkCKit
import SwiftUI

/// The Browser tab: the repository's Chrome. A terminal's tab dropped on its edge splits the project with it.
struct BrowserTabPane: View {
    let model: AppModel
    let project: String

    var body: some View {
        BrowserView(model: model, project: project)
            .terminalDropTarget(model: model, target: ProjectTabs.browserID(canonical: project), project: project)
    }
}

/// One project's browser, as the tab and a split pane draw it.
struct BrowserView: View {
    let model: AppModel
    let project: String

    var body: some View {
        let root = model.browsers.root(of: project)
        Group {
            switch root.flatMap({ model.browsers.status[$0] }) {
            case .running(let port)?:
                BrowserMessage(text: "Chrome is running on port \(port).", root: nil, model: model)
            case .failed(let reason)?:
                BrowserMessage(text: reason, root: root, model: model)
            case .starting?, nil:
                BrowserMessage(text: "Starting Chrome…", root: nil, model: model)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A line in place of the page: what is happening, or why there is no page, with `reconnect` when Chrome stopped.
struct BrowserMessage: View {
    let text: String
    /// The repository to start again; nil draws no `reconnect`.
    let root: String?
    let model: AppModel

    var body: some View {
        VStack(spacing: 8) {
            Text(text)
                .font(Theme.mono())
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            if let root {
                TUITextButton(label: "reconnect", help: "Start the browser again") {
                    Task { await model.browsers.reconnect(root) }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
