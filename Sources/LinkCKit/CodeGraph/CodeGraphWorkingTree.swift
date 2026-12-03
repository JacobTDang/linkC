import Foundation
import os

/// Which changes in the working tree can change the graph, and the stamps that tell them apart. The graph is
/// built from the files Graphify reads, so a change to any other file, or to one in a folder that holds no project
/// code but that tools rewrite all day (`.omc`, `.build`, ...), must not make the graph look behind. Git lists the
/// changes and leaves out what the repository ignores.
enum CodeGraphWorkingTree {
    /// The extensions of the files Graphify reads for a code graph: `CODE_EXTENSIONS` in
    /// `graphify/detect.py` of Graphify 0.9.125, lowercased (Graphify matches a file's lowercased suffix).
    static let codeExtensions: Set<String> = [
        ".asd", ".astro", ".bash", ".c", ".cbl", ".cc", ".cjs", ".cl", ".cls", ".cob", ".cobol", ".cpp", ".cpy",
        ".cs", ".cshtml", ".csproj", ".css", ".cts", ".cu", ".cuh", ".cxx", ".dart", ".dfm", ".dm", ".dme", ".dmf",
        ".dmi", ".dmm", ".dpk", ".dpr", ".ejs", ".erl", ".escript", ".ets", ".ex", ".exs", ".f", ".f03", ".f08",
        ".f90", ".f95", ".fsproj", ".go", ".gradle", ".groovy", ".h", ".hcl", ".hpp", ".hrl", ".inc", ".java", ".jl",
        ".js", ".json", ".jsx", ".kt", ".kts", ".lfm", ".liquid", ".lisp", ".lpk", ".lpr", ".lsp", ".lua", ".luau",
        ".m", ".metal", ".mjs", ".ml", ".mli", ".mm", ".mts", ".pas", ".php", ".pp", ".ps1", ".psd1", ".psm1", ".py",
        ".r", ".rake", ".razor", ".rb", ".resource", ".robot", ".rs", ".scala", ".sh", ".sln", ".slnx", ".sol",
        ".sql", ".sv", ".svelte", ".svh", ".swift", ".tf", ".tfvars", ".toc", ".trigger", ".ts", ".tsx", ".v", ".vb",
        ".vbproj", ".vh", ".vue", ".xaml", ".yaml", ".yml", ".zig"
    ]

    /// Package manifests Graphify reads by name, whatever their extension: `PACKAGE_MANIFEST_NAMES` in
    /// `graphify/manifest_ingest.py` (Graphify 0.9.125), lowercased. The ones with a code extension are covered
    /// by `codeExtensions` as well.
    static let packageManifests: Set<String> = ["apm.yml", "apm.yaml", "pyproject.toml", "cargo.toml", "go.mod", "pom.xml"]

    /// Folders Graphify never reads, whatever they hold: the plain names in `_SKIP_DIRS` of `graphify/detect.py`
    /// (Graphify 0.9.125).
    static let skippedFolders: Set<String> = [
        "venv", "node_modules", "__pycache__", "dist", "build", "target", "site-packages", "lib64", "graphify-out",
        "lcov-report", "visual-tests", "visual-test", "__snapshots__", "storybook-static", "dist-protected"
    ]

    /// Dot-folders that hold no project code: the dot-folders in Graphify's `_SKIP_DIRS` (caches, editor and tool
    /// state, `.git`, `.worktrees`), and `.build`, `.omc` and `.superpowers`, which tools here rewrite constantly.
    /// Every other dot-folder, `.github` and `.claude` among them, is read by Graphify and so counts.
    static let skippedDotFolders: Set<String> = [
        ".git", ".build", ".omc", ".superpowers", ".worktrees", ".venv", ".pytest_cache", ".mypy_cache", ".ruff_cache",
        ".tox", ".nox", ".eggs", ".next", ".nuxt", ".turbo", ".angular", ".idea", ".cache", ".parcel-cache", ".svelte-kit",
        ".terraform", ".serverless", ".graphify", ".obsidian", ".smart-env"
    ]

    /// The names of the folders that are skipped wherever they are, to leave out of git's list of changes.
    static var skippedFolderNames: [String] { (skippedFolders.union(skippedDotFolders)).sorted() }

    /// Files Graphify never reads: `_SKIP_FILES` of `graphify/detect.py` (Graphify 0.9.125).
    static let skippedFiles: Set<String> = [
        "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "Cargo.lock", "poetry.lock", "Gemfile.lock",
        "composer.lock", "go.sum", "go.work.sum"
    ]

    /// Whether Graphify reads `path`, relative to the repository's top, going by its name alone: a package manifest,
    /// or a file with a code extension, outside every folder it skips. An extensionless script is `isScript`'s to say.
    static func isIndexed(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last, !isSkipped(folders: parts.dropLast()), !skippedFiles.contains(name) else { return false }
        return packageManifests.contains(name.lowercased()) || codeExtensions.contains("." + (name as NSString).pathExtension.lowercased())
    }

    /// A folder is skipped when it is one of those above, or a `worktrees` folder inside a dot-folder
    /// (`.claude/worktrees`), as Graphify does.
    private static func isSkipped(folders: ArraySlice<String>) -> Bool {
        var parent = ""
        for folder in folders {
            if skippedFolders.contains(folder) || skippedDotFolders.contains(folder) { return true }
            if folder == "worktrees", parent.hasPrefix(".") { return true }
            parent = folder
        }
        return false
    }

    /// The stamps of the files `git status --porcelain` names that Graphify reads. An extensionless file counts when
    /// it starts with a shebang (Graphify reads it as a script), or when it is gone and cannot be told.
    static func stamps(ofModified paths: [String], in repositoryTop: URL) throws -> [String] {
        try paths.compactMap { path in
            isIndexed(path) || isScript(path, in: repositoryTop) ? try stamp(of: path, in: repositoryTop) : nil
        }
    }

    /// Whether the extensionless file `path` starts with `#!`. A file that is gone counts, as it may have been a script;
    /// one that cannot be read does not, and is logged the first time it is met, not at every call.
    private static func isScript(_ path: String, in repositoryTop: URL) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last, (name as NSString).pathExtension.isEmpty,
              !isSkipped(folders: parts.dropLast()), !skippedFiles.contains(name) else { return false }
        let file = repositoryTop.appendingPathComponent(path)
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular, ((attributes[.size] as? NSNumber)?.intValue ?? 0) >= 2 else { return false }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            return try handle.read(upToCount: 2) == Data("#!".utf8)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return true
        } catch {
            if unreadable.withLock({ $0.insert(file.path).inserted }) {
                NSLog("[linkC code graph] %@ cannot be read, so it is not counted as a script: %@", file.path, String(describing: error))
            }
            return false
        }
    }

    /// The files already logged as unreadable, so a file that stays unreadable is logged once, not at every call.
    private static let unreadable = OSAllocatedUnfairLock(initialState: Set<String>())

    /// `path` with its size and modification time, or "missing" when it was deleted.
    private static func stamp(of path: String, in repositoryTop: URL) throws -> String {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: repositoryTop.appendingPathComponent(path).path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(path) \(size) \(String(format: "%.6f", modified))"
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return "\(path) missing"
        }
    }
}
