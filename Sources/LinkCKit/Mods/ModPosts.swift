import CryptoKit
import Foundation

// What agents send to mods, as both processes see it. `linkc-mcp` writes posts and reads the list of mods
// linkC publishes; linkC reads posts and writes the list. The paths, the shape of a post and the pruning
// live here once, so the two cannot disagree.

/// Where posts and the list of mods live: `~/Library/Application Support/linkC/mod-posts`.
public struct ModPostLocation: Equatable, Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public static var applicationSupport: ModPostLocation {
        ModPostLocation(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("linkC/mod-posts", isDirectory: true))
    }

    /// The list of the mods linkC runs, which the MCP side reads.
    public var modsFile: URL { root.appendingPathComponent("mods.json") }

    /// The first 16 hex characters of the SHA-256 of the project's canonical path.
    public static func projectKey(_ project: String) -> String {
        let digest = SHA256.hash(data: Data(ProjectPath.canonical(project).utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    /// Where a mod's posts go: `<project key>/<mod>` for a repo mod, `user/<mod>` for a user mod.
    public func folder(for mod: ModID) -> URL {
        switch mod.scope {
        case .user:
            return root.appendingPathComponent("user").appendingPathComponent(mod.name)
        case .repo(let project):
            return root.appendingPathComponent(Self.projectKey(project)).appendingPathComponent(mod.name)
        }
    }
}

/// One post, as its file holds it and as `$.data.on` hands it to a mod.
public struct ModPost: Codable, Equatable, Sendable {
    public struct Sender: Codable, Equatable, Sendable {
        public let agent: String
        public let sessionId: String?

        public init(agent: String, sessionId: String?) {
            self.agent = agent
            self.sessionId = sessionId
        }
    }

    public let data: JSONValue
    /// The absolute path of the copy of the posted image, inside the mod's post folder.
    public let image: String?
    /// The absolute path of the copy of the posted video, inside the mod's post folder.
    public let video: String?
    /// The absolute path of the copy of the posted audio, inside the mod's post folder.
    public let audio: String?
    public let from: Sender
    /// ISO 8601 in UTC, like the times in a mod's events.
    public let at: String

    public init(data: JSONValue, image: String?, video: String? = nil, audio: String? = nil, from: Sender, at: String) {
        self.data = data
        self.image = image
        self.video = video
        self.audio = audio
        self.from = from
        self.at = at
    }

    /// The plain value a mod receives.
    public var json: JSONValue {
        var from: [String: JSONValue] = ["agent": .string(self.from.agent)]
        if let sessionId = self.from.sessionId { from["sessionId"] = .string(sessionId) }
        var object: [String: JSONValue] = ["data": data, "from": .object(from), "at": .string(at)]
        if let image { object["image"] = .string(image) }
        if let video { object["video"] = .string(video) }
        if let audio { object["audio"] = .string(audio) }
        return .object(object)
    }
}

/// Why a post, or the list of mods, could not be written or read. Each message is what the agent or the
/// owner is told.
public enum ModPostError: Error, LocalizedError, Equatable {
    case dataTooLarge(bytes: Int)
    case imageMissing(String)
    case imageNotAFile(String)
    case imageNotAPicture(String)
    case imageTooLarge(String, bytes: Int)
    case videoMissing(String)
    case videoNotAFile(String)
    case videoNotAVideo(String)
    case videoTooLarge(String, bytes: Int)
    case audioMissing(String)
    case audioNotAFile(String)
    case audioNotAudio(String)
    case audioTooLarge(String, bytes: Int)
    /// linkC has not written its list of mods: it is not running, or is older than this tool.
    case modsNotPublished
    case modsUnreadable(String)
    case unreadablePost(name: String, why: String)
    /// A file could not be written, moved or removed.
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .dataTooLarge(let bytes):
            return "data is \((bytes + 1023) / 1024) KB as JSON, over the \(ModPosts.maxData / 1024) KB limit"
        case .imageMissing(let path):
            return #"the image "\#(path)" does not exist"#
        case .imageNotAFile(let path):
            return #"the image "\#(path)" is not a regular file"#
        case .imageNotAPicture(let path):
            return #"the image "\#(path)" is not a PNG or JPEG (its first bytes say what a file is, not its name)"#
        case .imageTooLarge(let path, let bytes):
            return #"the image "\#(path)" is \#((bytes + 1_048_575) / 1_048_576) MB, over the \#(ModPosts.maxImage / 1_048_576) MB limit"#
        case .videoMissing(let path):
            return #"the video "\#(path)" does not exist"#
        case .videoNotAFile(let path):
            return #"the video "\#(path)" is not a regular file"#
        case .videoNotAVideo(let path):
            return #"the video "\#(path)" is not an MP4, MOV or M4V (its first bytes say what a file is, not its name)"#
        case .videoTooLarge(let path, let bytes):
            return #"the video "\#(path)" is \#((bytes + 1_048_575) / 1_048_576) MB, over the \#(ModPosts.maxVideo / 1_048_576) MB limit"#
        case .audioMissing(let path):
            return #"the audio "\#(path)" does not exist"#
        case .audioNotAFile(let path):
            return #"the audio "\#(path)" is not a regular file"#
        case .audioNotAudio(let path):
            return #"the audio "\#(path)" is not an MP3, WAV, M4A, AAC or FLAC file (its first bytes say what a file is, not its name)"#
        case .audioTooLarge(let path, let bytes):
            return #"the audio "\#(path)" is \#((bytes + 1_048_575) / 1_048_576) MB, over the \#(ModPosts.maxAudio / 1_048_576) MB limit"#
        case .modsNotPublished:
            return "linkC has not published its list of mods: linkC may be not running, or older than this tool"
        case .modsUnreadable(let why):
            return "linkC's list of mods cannot be read (\(why))"
        case .unreadablePost(let name, let why):
            return "the post \(name) \(why)"
        case .failed(let why):
            return why
        }
    }
}

/// The post files of one mod's folder: which they are, what is in them, and which to keep.
public enum ModPosts {
    /// The most `data` of a post: as encoded JSON.
    public static let maxData = 64 * 1024
    /// The biggest image of a post: the cap of an `Image` element.
    public static let maxImage = 8 * 1024 * 1024
    /// The biggest video of a post. A `Video` element shows bigger files of the project, but a post's video is
    /// copied, and fifty of them are kept.
    public static let maxVideo = 64 * 1024 * 1024
    /// The biggest audio file of a post.
    public static let maxAudio = 64 * 1024 * 1024
    /// How many posts of one mod are kept.
    public static let keep = 50
    /// The biggest post file read, by `read` and by `prune`: the writer's biggest, which is 64 KB of data and
    /// the envelope around it (who sent it, when, the path of the image), which has room to spare in 16 KB.
    static let maxFile = maxData + 16 * 1024

    /// The names of the posts in `folder`, oldest first. A temporary file being written, a hidden file and
    /// anything that is not `.json` are not posts. A folder that is not there has none.
    public static func names(in folder: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        let all: [String]
        do { all = try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch {
            throw ModPostError.failed("the post folder \(folder.path) could not be listed: \(error.localizedDescription)")
        }
        return all.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// The post in `folder` called `name`. A file that is not a post, one with more data than a post may
    /// hold, and one whose image is not a file of the folder's own `images` folder are errors.
    public static func read(_ name: String, in folder: URL) throws -> ModPost {
        func refuse(_ why: String) -> ModPostError { .unreadablePost(name: name, why: why) }
        let bytes = try bytes(of: name, in: folder)
        let post: ModPost
        do { post = try JSONDecoder().decode(ModPost.self, from: bytes) } catch {
            throw refuse("is not a post: \(error.localizedDescription)")
        }
        if let encoded = try? JSONEncoder().encode(post.data), encoded.count > maxData {
            throw refuse("has \((encoded.count + 1023) / 1024) KB of data, over the \(maxData / 1024) KB limit")
        }
        if let image = post.image, !isImage(image, of: folder) {
            throw refuse("names an image outside its own images folder")
        }
        if let video = post.video, !isVideo(video, of: folder) {
            throw refuse("names a video outside its own videos folder")
        }
        if let audio = post.audio, !isAudio(audio, of: folder) {
            throw refuse("names audio outside its own audio folder")
        }
        return post
    }

    /// The bytes of the post file `name`: a regular file of `folder` (a link is not followed, a pipe is never
    /// read) of at most `maxFile` bytes, the biggest file the writer makes.
    private static func bytes(of name: String, in folder: URL) throws -> Data {
        func refuse(_ why: String) -> ModPostError { .unreadablePost(name: name, why: why) }
        do {
            return try ModFiles.readRegularFile(folder.appendingPathComponent(name), in: folder, limit: maxFile)
        } catch let error as ModFiles.ReadError {
            switch error {
            case .missing: throw refuse("is not there")
            case .outside: throw refuse("is outside its folder")
            case .notRegular: throw refuse("is not a regular file")
            case .tooLarge(let size): throw refuse("is \((size + 1023) / 1024) KB, over the \(maxFile / 1024) KB a post may be")
            case .unreadable(let why): throw refuse("could not be read: \(why)")
            }
        }
    }

    /// Whether `path` is a file of `folder`'s `images` folder, spelled out in full: no `..`, no link of its own.
    static func isImage(_ path: String, of folder: URL) -> Bool {
        isFile(path, of: folder, in: "images")
    }

    /// Whether `path` is a file of `folder`'s `videos` folder, spelled out in full.
    static func isVideo(_ path: String, of folder: URL) -> Bool {
        isFile(path, of: folder, in: "videos")
    }

    /// Whether `path` is a file of `folder`'s `audio` folder, spelled out in full.
    static func isAudio(_ path: String, of folder: URL) -> Bool {
        isFile(path, of: folder, in: "audio")
    }

    private static func isFile(_ path: String, of folder: URL, in subfolder: String) -> Bool {
        let parent = folder.standardizedFileURL.path + "/\(subfolder)/"
        return path.hasPrefix(parent) && path.count > parent.count && (path as NSString).standardizingPath == path
    }

    /// Deletes the oldest posts but the newest `keep`, and the images, videos and audio only they name: a file a kept
    /// post still names stays. Returns how many posts went. Every deletion is tried; the first thing that goes
    /// wrong is the error, and that includes a post that cannot be read (so the files it names cannot be
    /// found): it is deleted if it is old, and said.
    @discardableResult
    public static func prune(in folder: URL, keep: Int = ModPosts.keep) throws -> Int {
        let all = try names(in: folder)
        guard all.count > keep else { return 0 }
        var problem: String?
        func files(of name: String) -> [String] {
            let bytes: Data
            do { bytes = try Self.bytes(of: name, in: folder) } catch {
                problem = problem ?? "\((error as? ModPostError)?.errorDescription ?? "\(error)"), so a file it names was not looked for"
                return []
            }
            guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                problem = problem ?? "the post \(name) is not a post, so a file it names was not looked for"
                return []
            }
            var found: [String] = []
            if let path = object["image"] as? String, isImage(path, of: folder) { found.append(path) }
            if let path = object["video"] as? String, isVideo(path, of: folder) { found.append(path) }
            if let path = object["audio"] as? String, isAudio(path, of: folder) { found.append(path) }
            return found
        }
        let kept = Set(all.suffix(keep).flatMap(files(of:)))
        var removed = 0
        for name in all.dropLast(keep) {
            let own = files(of: name)
            do { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) } catch {
                problem = problem ?? "the old post \(name) could not be removed: \(error.localizedDescription)"
                continue
            }
            removed += 1
            for file in own where !kept.contains(file) && FileManager.default.fileExists(atPath: file) {
                do { try FileManager.default.removeItem(atPath: file) } catch {
                    let kind = isVideo(file, of: folder) ? "video" : isAudio(file, of: folder) ? "audio" : "image"
                    problem = problem ?? "the old \(kind) \(file) could not be removed: \(error.localizedDescription)"
                }
            }
        }
        if let problem { throw ModPostError.failed(problem) }
        return removed
    }

    /// The bytes of the PNG or JPEG at `url`, and the extension that fits. The file is opened once and
    /// checked as it is open, so what is checked is what is read: a regular file (a pipe is never read), at
    /// most `maxImage` bytes, and a PNG or JPEG by its first bytes.
    static func readPicture(_ url: URL) throws -> (bytes: Data, fileExtension: String) {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ENOTDIR { throw ModPostError.imageMissing(url.path) }
            throw ModPostError.failed(#"the image "\#(url.path)" could not be read: \#(String(cString: strerror(errno)))"#)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw ModPostError.failed(#"the image "\#(url.path)" could not be read: \#(String(cString: strerror(errno)))"#)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw ModPostError.imageNotAFile(url.path) }
        guard info.st_size <= maxImage else { throw ModPostError.imageTooLarge(url.path, bytes: Int(info.st_size)) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 { throw ModPostError.failed(#"the image "\#(url.path)" could not be read: \#(String(cString: strerror(errno)))"#) }
            if count == 0 { break }
            data.append(buffer, count: count)
            if data.count > maxImage { throw ModPostError.imageTooLarge(url.path, bytes: data.count) }
        }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return (data, "png") }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return (data, "jpg") }
        throw ModPostError.imageNotAPicture(url.path)
    }
}

extension ModPosts {
    /// What a post's video or audio file must be, and how each refusal is worded.
    struct MediaKind: Sendable {
        let noun: String
        let limit: Int
        let folder: String
        let sniff: @Sendable (Data) -> String?
        let missing: @Sendable (String) -> ModPostError
        let notAFile: @Sendable (String) -> ModPostError
        let wrongKind: @Sendable (String) -> ModPostError
        let tooLarge: @Sendable (String, Int) -> ModPostError

        static let video = MediaKind(
            noun: "video", limit: maxVideo, folder: "videos", sniff: { ModVideoFormat.fileExtension(forHeader: $0) },
            missing: { .videoMissing($0) }, notAFile: { .videoNotAFile($0) }, wrongKind: { .videoNotAVideo($0) },
            tooLarge: { .videoTooLarge($0, bytes: $1) })
        static let audio = MediaKind(
            noun: "audio", limit: maxAudio, folder: "audio", sniff: { ModAudioFormat.fileExtension(forHeader: $0) },
            missing: { .audioMissing($0) }, notAFile: { .audioNotAFile($0) }, wrongKind: { .audioNotAudio($0) },
            tooLarge: { .audioTooLarge($0, bytes: $1) })
    }

    /// The bytes of the video or audio file at `url`, and the extension that fits. Like `readPicture`: opened
    /// once and checked as it is open, a regular file of at most the kind's limit, of the kind by its first
    /// bytes (refused as soon as they are read, so a big file of the wrong kind is not read through).
    static func readMedia(_ url: URL, as kind: MediaKind) throws -> (bytes: Data, fileExtension: String) {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        func unreadable() -> ModPostError {
            .failed(#"the \#(kind.noun) "\#(url.path)" could not be read: \#(String(cString: strerror(errno)))"#)
        }
        guard fd >= 0 else {
            if errno == ENOENT || errno == ENOTDIR { throw kind.missing(url.path) }
            throw unreadable()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw unreadable() }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw kind.notAFile(url.path) }
        guard info.st_size <= kind.limit else { throw kind.tooLarge(url.path, Int(info.st_size)) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 { throw unreadable() }
            if count == 0 { break }
            data.append(buffer, count: count)
            if data.count > kind.limit { throw kind.tooLarge(url.path, data.count) }
            if data.count >= ModVideoFormat.headerLength, kind.sniff(data) == nil { throw kind.wrongKind(url.path) }
        }
        guard let fileExtension = kind.sniff(data) else { throw kind.wrongKind(url.path) }
        return (data, fileExtension)
    }
}

/// Writes posts: what `linkc_mod_post` does once it has found the mod.
public struct ModPostWriter: Sendable {
    public struct Receipt: Sendable {
        public let file: URL
        /// The copy of the posted image.
        public let image: URL?
        /// The copy of the posted video.
        public let video: URL?
        /// The copy of the posted audio.
        public let audio: URL?
        /// Why the oldest posts could not all be removed, when they could not. The post itself is written.
        public let pruneProblem: String?
    }

    public let location: ModPostLocation
    let now: @Sendable () -> Date
    let suffix: @Sendable () -> String

    public init(
        location: ModPostLocation,
        now: @escaping @Sendable () -> Date = { Date() },
        suffix: @escaping @Sendable () -> String = { String(format: "%04x", UInt16.random(in: .min ... .max)) }
    ) {
        self.location = location
        self.now = now
        self.suffix = suffix
    }

    public static var applicationSupport: ModPostWriter { ModPostWriter(location: .applicationSupport) }

    /// How many names are tried before the writer gives up: a name is taken only by a post (or a copy of an
    /// image) of the same millisecond, so one more try is nearly always the last.
    static let attempts = 16

    /// Writes one post of `data` (and a copy of `image`) for `mod`, then keeps the newest `ModPosts.keep`.
    /// Everything is checked before anything is written, so a refused post leaves nothing behind. Each file
    /// is written under a temporary name and put in place with a name that must be free (`publish`), so the
    /// app never reads half of a post and two writers that chose the same name never replace each other's:
    /// the one that finds the name taken tries another.
    public func post(
        to mod: ModID, data: JSONValue, image: URL?, video: URL? = nil, audio: URL? = nil, from sender: ModPost.Sender
    ) throws -> Receipt {
        let encoded = try JSONEncoder().encode(data)
        guard encoded.count <= ModPosts.maxData else { throw ModPostError.dataTooLarge(bytes: encoded.count) }
        let picture = try image.map(ModPosts.readPicture)
        // Each file is read and checked before anything is written.
        let media: [(kind: ModPosts.MediaKind, bytes: Data, fileExtension: String)] = try [
            (ModPosts.MediaKind.video, video), (ModPosts.MediaKind.audio, audio),
        ].compactMap { kind, url in
            try url.map { let read = try ModPosts.readMedia($0, as: kind); return (kind, read.bytes, read.fileExtension) }
        }

        let moment = now()
        let folder = location.folder(for: mod)
        let fileManager = FileManager.default
        func create(_ directory: URL) throws {
            do { try fileManager.createDirectory(at: directory, withIntermediateDirectories: true) } catch {
                throw ModPostError.failed("the post folder \(directory.path) could not be made: \(error.localizedDescription)")
            }
        }
        try create(folder)
        let images = folder.appendingPathComponent("images")
        if picture != nil { try create(images) }
        for medium in media { try create(folder.appendingPathComponent(medium.kind.folder)) }

        let milliseconds = Int64((moment.timeIntervalSince1970 * 1000).rounded())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for _ in 0..<Self.attempts {
            let stem = String(format: "%015lld-%@", milliseconds, suffix())
            var copy: URL?
            var mediaCopies: [String: URL] = [:]
            func removeCopies() {
                for made in [copy].compactMap({ $0 }) + mediaCopies.values { try? fileManager.removeItem(at: made) }
            }
            if let picture {
                let target = images.appendingPathComponent("\(stem).\(picture.fileExtension)")
                guard try Self.publish(picture.bytes, as: target, what: "the image") else { continue }
                copy = target
            }
            var taken = false
            for medium in media {
                let target = folder.appendingPathComponent(medium.kind.folder).appendingPathComponent("\(stem).\(medium.fileExtension)")
                let placed: Bool
                do { placed = try Self.publish(medium.bytes, as: target, what: "the \(medium.kind.noun)") } catch {
                    removeCopies()
                    throw error
                }
                guard placed else {
                    taken = true
                    break
                }
                mediaCopies[medium.kind.noun] = target
            }
            if taken {
                removeCopies()
                continue
            }
            let final = folder.appendingPathComponent("\(stem).json")
            do {
                let post = ModPost(
                    data: data, image: copy?.path, video: mediaCopies["video"]?.path, audio: mediaCopies["audio"]?.path,
                    from: sender, at: ModEvents.iso(moment))
                if try Self.publish(try encoder.encode(post), as: final, what: "the post") {
                    var problem: String?
                    do { try ModPosts.prune(in: folder) } catch { problem = (error as? ModPostError)?.errorDescription ?? "\(error)" }
                    return Receipt(file: final, image: copy, video: mediaCopies["video"], audio: mediaCopies["audio"], pruneProblem: problem)
                }
            } catch {
                removeCopies()
                throw error
            }
            // The name was taken after the copies were made under it: they go, and the next name is tried.
            removeCopies()
        }
        throw ModPostError.failed("no free name for the post was found in \(Self.attempts) tries in \(folder.path)")
    }

    /// Puts `bytes` at `final`, if nothing is there: they are written under a temporary name beside it and
    /// linked to `final`, which fails if the name is taken (a rename would replace what is there), then the
    /// temporary name is removed. False when the name was taken.
    private static func publish(_ bytes: Data, as final: URL, what: String) throws -> Bool {
        let temporary = final.deletingLastPathComponent().appendingPathComponent(".\(final.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do { try bytes.write(to: temporary) } catch {
            throw ModPostError.failed("\(what) could not be written to \(final.path): \(error.localizedDescription)")
        }
        if link(temporary.path, final.path) == 0 { return true }
        if errno == EEXIST { return false }
        throw ModPostError.failed("\(what) could not be put in place at \(final.path): \(String(cString: strerror(errno)))")
    }
}

/// One mod as linkC lists it for the MCP side, which cannot see the app's `ModHost`.
public struct PublishedMod: Codable, Equatable, Sendable {
    public let name: String
    /// "user" or "repo".
    public let scope: String
    /// A repo mod's project, canonical.
    public let project: String?
    /// "on", "off", "declined" or "error".
    public let state: String
    /// Whether it declares the `data` permission.
    public let data: Bool

    public init(name: String, scope: String, project: String?, state: String, data: Bool) {
        self.name = name
        self.scope = scope
        self.project = project
        self.state = state
        self.data = data
    }

    public var id: ModID {
        ModID(scope: project.map { ModScope.repo(project: $0) } ?? .user, name: name)
    }
}

/// The list of mods linkC publishes in `mods.json`, written by the app on every change and read by the tool
/// on every call.
public enum ModPublication {
    private struct File: Codable {
        var mods: [PublishedMod]
    }

    public static func entries(for mods: [ModStatus]) -> [PublishedMod] {
        mods.map {
            PublishedMod(name: $0.name, scope: $0.scope.project == nil ? "user" : "repo", project: $0.scope.project,
                         state: $0.stateLabel, data: $0.permissions.contains(.data))
        }
    }

    /// Writes the list atomically: a reader sees the old list or the new one.
    public static func write(_ entries: [PublishedMod], to location: ModPostLocation) throws {
        do {
            try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try encoder.encode(File(mods: entries)).write(to: location.modsFile, options: .atomic)
        } catch {
            throw ModPostError.failed("the list of mods could not be written to \(location.modsFile.path): \(error.localizedDescription)")
        }
    }

    public static func read(from location: ModPostLocation) throws -> [PublishedMod] {
        guard FileManager.default.fileExists(atPath: location.modsFile.path) else { throw ModPostError.modsNotPublished }
        do {
            return try JSONDecoder().decode(File.self, from: Data(contentsOf: location.modsFile)).mods
        } catch {
            throw ModPostError.modsUnreadable(error.localizedDescription)
        }
    }

    /// The mod `name` for a caller in `project`: the project's own repo mod first, then a user mod. Another
    /// project's repo mod is nobody's but its own project's.
    public static func resolve(_ name: String, project: String, in entries: [PublishedMod]) -> PublishedMod? {
        let canonical = ProjectPath.canonical(project)
        return entries.first { $0.scope == "repo" && $0.name == name && $0.project.map(ProjectPath.canonical) == canonical }
            ?? entries.first { $0.scope == "user" && $0.name == name }
    }
}
