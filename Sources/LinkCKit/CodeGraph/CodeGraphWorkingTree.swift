import Foundation

/// Which changes in the working tree can change the graph, and the stamps that tell them apart. The graph is
/// built from the files Graphify reads, so a change to any other file, or to one under a dot-folder (`.omc`,
/// `.claude`, `.build`, ...) that tools rewrite all day, must not make the graph look behind.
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

    /// Folders Graphify never reads, whatever they hold: the plain names in `_SKIP_DIRS` of
    /// `graphify/detect.py` (Graphify 0.9.125). Dot-folders are skipped by their dot, not listed.
    static let skippedFolders: Set<String> = [
        "venv", "node_modules", "__pycache__", "dist", "build", "target", "site-packages", "lib64", "graphify-out",
        "lcov-report", "visual-tests", "visual-test", "__snapshots__", "storybook-static", "dist-protected"
    ]

    /// Files Graphify never reads: `_SKIP_FILES` of `graphify/detect.py` (Graphify 0.9.125).
    static let skippedFiles: Set<String> = [
        "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "Cargo.lock", "poetry.lock", "Gemfile.lock",
        "composer.lock", "go.sum", "go.work.sum"
    ]

    /// Whether Graphify reads `path`, relative to the repository's top: a code file outside every dot-folder
    /// and every folder it skips.
    static func isIndexed(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last, !isSkipped(folders: parts.dropLast()), !skippedFiles.contains(name) else { return false }
        return codeExtensions.contains("." + (name as NSString).pathExtension.lowercased())
    }

    private static func isSkipped(folders: ArraySlice<String>) -> Bool {
        folders.contains { $0.hasPrefix(".") || skippedFolders.contains($0) }
    }

    /// The stamps of the files `git status --porcelain` names that Graphify reads. A new folder shows there as one
    /// `folder/` line, so the stamps of the files inside it come instead, as far as Graphify would read them.
    static func stamps(ofModified paths: [String], in repositoryTop: URL) throws -> [String] {
        try paths.flatMap { try stamps(of: $0, in: repositoryTop) }
    }

    private static func stamps(of path: String, in repositoryTop: URL) throws -> [String] {
        var isDirectory: ObjCBool = false
        let absolute = repositoryTop.appendingPathComponent(path).path
        guard FileManager.default.fileExists(atPath: absolute, isDirectory: &isDirectory), isDirectory.boolValue else {
            return isIndexed(path) ? [try stamp(of: path, in: repositoryTop)] : []
        }
        guard !isSkipped(folders: path.split(separator: "/").map(String.init)[...]),
              let enumerator = FileManager.default.enumerator(atPath: absolute) else { return [] }
        var files: [String] = []
        while let entry = enumerator.nextObject() as? String {
            let name = (entry as NSString).lastPathComponent
            if enumerator.fileAttributes?[.type] as? FileAttributeType == .typeDirectory {
                if isSkipped(folders: [name]) { enumerator.skipDescendants() }
            } else if isIndexed((path as NSString).appendingPathComponent(entry)) {
                files.append((path as NSString).appendingPathComponent(entry))
            }
        }
        return try files.sorted().map { try stamp(of: $0, in: repositoryTop) }
    }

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
