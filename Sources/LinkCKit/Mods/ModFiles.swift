import Foundation

/// Where a mod may read: its own folder, and nothing a link leads out of it to.
///
/// One check for every file linkC opens on a mod's behalf: its `mod.json`, its `index.ts`, the files it
/// imports, and (in a later phase) the files `$.fs` reads.
enum ModFiles {
    /// `file` with every symlink followed, when that is a file inside `folder`; nil when it is the folder
    /// itself or lies outside it, whether by `..` or by a link. `folder` itself may be a link: it is the
    /// base, and is followed too.
    static func contained(_ file: URL, in folder: URL) -> URL? {
        let base = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let real = file.resolvingSymlinksInPath().standardizedFileURL
        return real.path.hasPrefix(base + "/") ? real : nil
    }
}
