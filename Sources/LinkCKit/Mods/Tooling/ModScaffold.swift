import Foundation

/// `linkc mod new <name> [--repo]`: the folder a new mod starts as. It shows one tab, and passes
/// `linkc mod check`.
public enum ModScaffold {
    /// Why no mod was made. The words are for the person who typed the command.
    public struct Refusal: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    /// Makes the mod `name` and returns its folder: in `userMods` (`~/Library/Application Support/linkC/mods`),
    /// or with `repo` in `.linkc/mods` of the git repository `currentDirectory` is in (of `currentDirectory`
    /// itself outside one). A name `mod.json` would refuse, and a folder that is there, are refused.
    @discardableResult
    public static func create(
        name: String, repo: Bool, currentDirectory: String, userMods: URL = ModLoader.defaultUserModsDirectory
    ) throws -> URL {
        try create(name: name, repo: repo, currentDirectory: currentDirectory, userMods: userMods, beforeFolder: {}, afterFolder: { _ in })
    }

    /// `beforeFolder` runs after the check that the folder is not there and before it is made; `afterFolder`
    /// runs with the folder once it is made and before any file is written. Tests use them to be the
    /// something else that makes the folder first, and the something that fails a write.
    @discardableResult
    static func create(
        name: String, repo: Bool, currentDirectory: String, userMods: URL,
        beforeFolder: () -> Void, afterFolder: (URL) -> Void
    ) throws -> URL {
        guard ModManifest.isValidName(name) else { throw Refusal(description: ModManifest.invalidNameMessage(name)) }
        let mods: URL
        if repo {
            let top = GitClient.repositoryTop(of: URL(fileURLWithPath: currentDirectory)) ?? URL(fileURLWithPath: currentDirectory)
            mods = ModLoader.repoModsDirectory(of: top.path)
        } else {
            mods = userMods
        }
        let folder = mods.appendingPathComponent(name, isDirectory: true)
        // A link that leads nowhere is still in the way.
        guard (try? FileManager.default.attributesOfItem(atPath: folder.path)) == nil else {
            throw Refusal(description: "\(folder.path) already exists")
        }

        let files: [(name: String, text: String)] = [
            ("mod.json", manifest(name: name)),
            ("index.ts", index(name: name)),
            ("linkc.d.ts", try types()),
            ("tsconfig.json", tsconfig),
        ]
        // The folder is made on its own, without intermediates, so one that is there by now (made since the
        // check above) fails the call, and is not removed with the half-made mod below.
        beforeFolder()
        do {
            try FileManager.default.createDirectory(at: mods, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
            throw Refusal(description: "\(folder.path) already exists")
        } catch {
            throw Refusal(description: "could not make \(folder.path): \(error.localizedDescription)")
        }
        afterFolder(folder)
        do {
            for file in files {
                try Data(file.text.utf8).write(to: folder.appendingPathComponent(file.name), options: .withoutOverwriting)
            }
        } catch {
            // Not a half-made mod: a folder with some of its files would fail the next `mod new` and the next check.
            // It is the folder this call made, and the only one removed.
            do { try FileManager.default.removeItem(at: folder) } catch CocoaError.fileNoSuchFile {
            } catch {
                NSLog("[linkC] mod new: could not remove %@: %@", folder.path, error.localizedDescription)
            }
            throw Refusal(description: "could not make \(folder.path): \(error.localizedDescription)")
        }
        return folder
    }

    private static func types() throws -> String {
        do { return try ModResources.linkcTypes() } catch let failure as ModFailure {
            throw Refusal(description: failure.message)
        }
    }

    private static func manifest(name: String) -> String {
        """
        {
          "name": "\(name)",
          "version": "0.1.0",
          "description": "A tab with a heading and a line of text",
          "permissions": ["tab"]
        }

        """
    }

    private static func index(name: String) -> String {
        """
        // linkC calls register($) when it loads this mod, and again each time you save a file here.
        // Check it without opening linkC: linkc mod check

        export function register($: LinkC): void {
          $.tab.add("main", "\(name)", () => [
            $.ui.Text({ text: "\(name)", bold: true }),
            $.ui.Text({ text: "Edit index.ts and save: this tab changes.", tone: "secondary" }),
          ])
        }

        """
    }

    private static let tsconfig = """
        {
          "compilerOptions": {
            "strict": true,
            "noEmit": true,
            "target": "ES2020",
            "module": "ES2020",
            "lib": ["ES2020"]
          },
          "include": ["*.ts"]
        }

        """
}
