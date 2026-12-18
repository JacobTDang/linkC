import CryptoKit
import Foundation

/// A mod's code: `mod.json`, every `.ts` file, and all bundled files under `web/` when web is enabled, excluding
/// hidden paths and `node_modules`.
///
/// The one definition the rest of mods holds to. The code hash and its snapshot read these files, hot reload
/// notices a change in these files (`ModLoader.fingerprint`, `ModWatchFilter.mods`), and a mod can import
/// these files only (`ModRuntime.resolve`): so a file that is not code is never run, and a file that is
/// code is always hashed, watched and asked about.
enum ModCode {
    /// Whether `component` (one name in a path) leaves the files under it out of a mod's code.
    static func isExcluded(_ component: some StringProtocol) -> Bool {
        component.hasPrefix(".") || component == "node_modules"
    }

    /// Whether any name in `path` (relative to a mod folder, or to a folder of mods) does.
    static func isExcluded(path: some StringProtocol) -> Bool {
        path.split(separator: "/").contains { isExcluded($0) }
    }

    /// The path, relative to `folder`, of each code file, in byte order: `mod.json` always (a folder without
    /// one is for the reader of it to report) and each `.ts` file that is not excluded. A link is looked at,
    /// not followed: it is a file of its own, and reading it refuses one that leads out of the folder. A
    /// folder that cannot be listed is an error: code that cannot be found is not code that does not exist.
    static func paths(in folder: URL, manifest: Data? = nil) throws -> [String] {
        let fileManager = FileManager.default
        var found: Set<String> = [ModManifest.fileName]
        // Decide from the manifest itself; non-web mods retain their original code boundary.
        let manifestBytes = try manifest ?? ModCodeSnapshot.read(ModManifest.fileName, in: folder.resolvingSymlinksInPath(), limit: ModCodeSnapshot.fileLimit)
        let manifestObject = (try? JSONSerialization.jsonObject(with: manifestBytes)) as? [String: Any]
        let hasWeb = (manifestObject?["permissions"] as? [String])?.contains("web") == true
        func list(_ relative: String) throws {
            let directory = relative.isEmpty ? folder.path : folder.path + "/" + relative
            let names: [String]
            do {
                names = try fileManager.contentsOfDirectory(atPath: directory)
            } catch {
                throw ModFailure(message: "the mod folder could not be listed: \(error.localizedDescription)", file: relative.isEmpty ? nil : relative)
            }
            for name in names where !isExcluded(name) {
                let path = relative.isEmpty ? name : relative + "/" + name
                let type = (try? fileManager.attributesOfItem(atPath: folder.path + "/" + path))?[.type] as? FileAttributeType
                let inWeb = hasWeb && (path == "web" || path.hasPrefix("web/"))
                if inWeb && type == .typeSymbolicLink {
                    throw ModFailure(message: "web assets must not be symbolic links", file: path)
                }
                if type == .typeDirectory {
                    try list(path)
                } else if (inWeb && path != "web") || name.lowercased().hasSuffix(".ts") {
                    found.insert(path)
                }
            }
        }
        try list("")
        return found.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
}

/// A mod's code, read once: the bytes of each code file (`ModCode`) by path relative to the mod folder, and
/// the SHA-256 of them, which a repo mod's trust is kept against (a mod whose code changed is a mod the owner
/// has not seen).
///
/// The snapshot is what the owner is asked about and what runs: the runtime serves every module from it and
/// never from the disk, so a file that changes (or appears) after the snapshot was taken is not run, and the
/// code that runs is exactly the code that was hashed. A reload takes a new snapshot.
struct ModCodeSnapshot: Equatable, Sendable {
    /// The biggest file read. Reading is bounded so a huge file in a repo cannot stall linkC.
    static let fileLimit = 16 * 1024 * 1024
    /// The most all the files may hold: the snapshot is kept in memory.
    static let totalLimit = 64 * 1024 * 1024

    /// The bytes of each code file, by path relative to the mod folder.
    let files: [String: Data]
    /// SHA-256 over the files in sorted order of their paths, each fed as `<path>\0<bytes>\0`, in hex.
    let hash: String

    init(files: [String: Data]) {
        self.files = files
        var hasher = SHA256()
        for (path, bytes) in files.sorted(by: { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }) {
            hasher.update(data: Data(path.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: bytes)
            hasher.update(data: Data([0]))
        }
        hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Reads the code of the mod in `folder`. Each file is read by the rules every file a mod runs is held to
    /// (`ModFiles`): a regular file, and no link that leads out of the folder. A file that cannot be read,
    /// or more code than the limits allow, is an error, never a snapshot of the rest.
    static func take(of folder: URL, fileLimit: Int = fileLimit, totalLimit: Int = totalLimit) throws -> ModCodeSnapshot {
        let base = folder.resolvingSymlinksInPath()
        var files: [String: Data] = [:]
        var total = 0
        let manifest = try read(ModManifest.fileName, in: base, limit: fileLimit)
        for relative in try ModCode.paths(in: base, manifest: manifest) {
            let bytes = relative == ModManifest.fileName ? manifest : try read(relative, in: base, limit: fileLimit)
            total += bytes.count
            guard total <= totalLimit else {
                throw ModFailure(message: "the mod's code is over \(totalLimit / 1_048_576) MB in all", file: relative)
            }
            files[relative] = bytes
        }
        let object = (try? JSONSerialization.jsonObject(with: manifest)) as? [String: Any]
        if (object?["permissions"] as? [String])?.contains("web") == true, files["web/index.html"] == nil {
            throw ModFailure(message: "a web mod needs web/index.html", file: "web/index.html")
        }
        return ModCodeSnapshot(files: files)
    }

    fileprivate static func read(_ relative: String, in base: URL, limit: Int) throws -> Data {
        func refuse(_ message: String) -> ModFailure { ModFailure(message: message, file: relative) }
        guard let real = ModFiles.contained(base.appendingPathComponent(relative), in: base) else {
            throw refuse("\(relative) is outside the mod folder (it is a link to somewhere else)")
        }
        do {
            return try ModFiles.readRegularFile(real, in: base, limit: limit)
        } catch let error as ModFiles.ReadError {
            switch error {
            case .missing: throw refuse("\(relative) not found")
            case .outside: throw refuse("\(relative) is outside the mod folder (it is a link to somewhere else)")
            case .notRegular: throw refuse("\(relative) is not a regular file")
            case .tooLarge(let size): throw refuse("\(relative) is \((size + 1_048_575) / 1_048_576) MB, over the \(limit / 1_048_576) MB limit")
            case .unreadable(let why): throw refuse("\(relative) could not be read: \(why)")
            }
        }
    }
}
