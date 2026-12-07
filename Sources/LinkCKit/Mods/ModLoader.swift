import CryptoKit
import Foundation

/// A mod folder found on disk: whose it is, where it is, whether its `mod.json` is good, and a fingerprint
/// of its files, which changes when any of them does.
public struct ModCandidate: Equatable, Sendable {
    public let id: ModID
    public let folder: URL
    public let manifest: Result<ModManifest, ModFailure>
    public let fingerprint: String
}

/// Finds mod folders: the user's own, and each project's `.linkc/mods`.
public enum ModLoader {
    /// `~/Library/Application Support/linkC/mods`.
    public static var defaultUserModsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("linkC/mods", isDirectory: true)
    }

    /// `<project>/.linkc/mods`.
    public static func repoModsDirectory(of project: String) -> URL {
        URL(fileURLWithPath: project).appendingPathComponent(".linkc/mods", isDirectory: true)
    }

    /// Every mod folder: the user's, then each project's (canonical paths, each once).
    public static func discover(userMods: URL, projects: [String]) -> [ModCandidate] {
        var found = scan(userMods, scope: .user)
        for project in projects {
            found += scan(repoModsDirectory(of: project), scope: .repo(project: project))
        }
        return found
    }

    /// The folders in `directory`, each one a candidate. Hidden folders and loose files are skipped. So
    /// is a folder holding a Claude Code mod (`.claude-plugin/`): linkC installs those in the same place,
    /// and they are not linkC mods.
    static func scan(_ directory: URL, scope: ModScope) -> [ModCandidate] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var candidates: [ModCandidate] = []
        for folder in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".claude-plugin").path) { continue }
            let name = folder.lastPathComponent
            let manifest: Result<ModManifest, ModFailure>
            do {
                let file = folder.appendingPathComponent(ModManifest.fileName)
                if FileManager.default.fileExists(atPath: file.path), ModFiles.contained(file, in: folder) == nil {
                    throw ModFailure(
                        message: "mod.json is outside the mod folder (it is a link to somewhere else)", file: ModManifest.fileName)
                }
                let data = try Data(contentsOf: file)
                manifest = .success(try ModManifest.parse(data, folderName: name))
            } catch let failure as ModFailure {
                manifest = .failure(failure)
            } catch {
                manifest = .failure(ModFailure(
                    message: FileManager.default.fileExists(atPath: folder.appendingPathComponent(ModManifest.fileName).path)
                        ? "mod.json is unreadable: \(error.localizedDescription)" : "mod.json not found",
                    file: ModManifest.fileName))
            }
            candidates.append(ModCandidate(
                id: ModID(scope: scope, name: name), folder: folder, manifest: manifest, fingerprint: fingerprint(of: folder)))
        }
        return candidates
    }

    /// A digest of every file's path, size and modification time. A folder is the same mod while it is the same.
    static func fingerprint(of folder: URL) -> String {
        var lines: [String] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        if let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
            for case let url as URL in walker {
                if url.lastPathComponent == "node_modules" {
                    walker.skipDescendants()
                    continue
                }
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
                let relative = String(url.path.dropFirst(folder.path.count))
                lines.append("\(relative)|\(values.fileSize ?? -1)|\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            }
        }
        return SHA256.hash(data: Data(lines.sorted().joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
