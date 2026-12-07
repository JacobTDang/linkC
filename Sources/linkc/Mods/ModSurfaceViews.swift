import LinkCKit
import SwiftUI

/// A tab a mod added: what its render drew, in a scrolling column. Clicks go to the mod through the host.
struct ModTabPane: View {
    let model: AppModel
    let tab: ModSurface

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            ModElementView(elements: tab.elements) { model.modHost?.perform($0, in: tab) }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
