import CryptoKit
import Foundation

/// The fingerprint of what a repo mod runs, which its trust is kept against: a mod whose code changed is a
/// mod the owner has not seen.
///
/// SHA-256 over `mod.json` and every `.ts` file under the mod folder (hidden ones and `node_modules`
/// included: a mod may import any of them), in sorted order of their paths relative to the folder, each fed
/// as `<relative path>\0<bytes>\0`. Files are read by the rules every file a mod runs is held to
/// (`ModFiles`): regular files, and no link that leads out of the folder. A file that cannot be read is an
/// error, never a hash of the rest.
public enum ModCodeHash {
    /// The biggest file hashed. Reading is bounded so a huge file in a repo cannot stall linkC.
    static let fileLimit = 16 * 1024 * 1024

    public static func compute(of folder: URL) throws -> String {
        let base = folder.resolvingSymlinksInPath()
        var hasher = SHA256()
        for relative in try codePaths(in: base) {
            let bytes = try read(relative, in: base)
            hasher.update(data: Data(relative.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: bytes)
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// `mod.json` and each `.ts` file's path below `base`, in byte order.
    private static func codePaths(in base: URL) throws -> [String] {
        let fileManager = FileManager.default
        var paths: Set<String> = [ModManifest.fileName]
        let below: [String]
        do {
            below = try fileManager.subpathsOfDirectory(atPath: base.path)
        } catch {
            throw ModFailure(message: "the mod folder could not be listed: \(error.localizedDescription)")
        }
        for relative in below where relative.lowercased().hasSuffix(".ts") {
            // A link is looked at, not followed: it is code, and `read` refuses one that leads out.
            let type = (try? fileManager.attributesOfItem(atPath: base.appendingPathComponent(relative).path))?[.type] as? FileAttributeType
            if type != .typeDirectory { paths.insert(relative) }
        }
        return paths.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    private static func read(_ relative: String, in base: URL) throws -> Data {
        func refuse(_ message: String) -> ModFailure { ModFailure(message: message, file: relative) }
        guard let real = ModFiles.contained(base.appendingPathComponent(relative), in: base) else {
            throw refuse("\(relative) is outside the mod folder (it is a link to somewhere else)")
        }
        do {
            return try ModFiles.readRegularFile(real, in: base, limit: fileLimit)
        } catch let error as ModFiles.ReadError {
            switch error {
            case .missing: throw refuse("\(relative) not found")
            case .outside: throw refuse("\(relative) is outside the mod folder (it is a link to somewhere else)")
            case .notRegular: throw refuse("\(relative) is not a regular file")
            case .tooLarge(let size): throw refuse("\(relative) is \((size + 1_048_575) / 1_048_576) MB, over the \(fileLimit / 1_048_576) MB limit")
            case .unreadable(let why): throw refuse("\(relative) could not be read: \(why)")
            }
        }
    }
}
