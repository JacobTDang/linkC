import LinkCKit
import SwiftUI

/// A tab a mod added: what its render drew, in a scrolling column. Clicks go to the mod through the host. A
/// terminal's tab dropped on its edge splits the project with it, as dropping on a terminal does.
struct ModTabPane: View {
    let model: AppModel
    let tab: ModSurface

    var body: some View {
        ModSurfaceScroll(surface: tab) { model.modHost?.perform($0, in: tab) }
            .terminalDropTarget(model: model, target: ProjectTabs.modTabID(surfaceID: tab.id), project: model.currentProject)
    }
}

/// A mod tab's elements in a scrolling column: the full tab and a split pane draw the same.
struct ModSurfaceScroll: View {
    let surface: ModSurface
    let onClick: (ModActionID) -> Void

    var body: some View {
        if let web = surface.web {
            ModWebView(content: web).id(web.generation)
        } else {
        ScrollView(.vertical, showsIndicators: false) {
            ModElementView(elements: surface.elements, onClick: onClick)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The blocks mods draw under the project's rows in the left column: a titled section each.
struct ModSidebarBlocks: View {
    let model: AppModel
    let project: String?

    var body: some View {
        ForEach(model.modHost?.surfaces(.sidebar, project: project) ?? []) { section in
            VStack(alignment: .leading, spacing: 0) {
                TUISectionHeader(title: section.title, qualifier: section.mod.name)
                ModElementView(elements: section.elements) { model.modHost?.perform($0, in: section) }
                    .padding(.horizontal, TUISectionHeader.horizontalInset)
            }
        }
    }
}
