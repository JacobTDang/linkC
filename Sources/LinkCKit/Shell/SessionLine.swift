import Foundation

/// The words on the tab row's right for the selected session or shell.
public enum SessionLine {
    /// `folder · model`, without the folder when it is the project's own, which the project list already shows
    /// selected. Nil when that leaves nothing to say.
    public static func words(project: String?, folder: String, model: String?) -> String? {
        let elsewhere = project.map(ProjectTabs.standardized) != ProjectTabs.standardized(folder)
        let words = [elsewhere ? URL(fileURLWithPath: folder).lastPathComponent : nil, model].compactMap { $0 }
        return words.isEmpty ? nil : words.joined(separator: " · ")
    }
}
