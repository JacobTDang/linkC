import Foundation

/// The video files linkC plays: MP4, MOV and M4V, told apart by the `ftyp` box at the start of the file, never
/// by the name. Whether the codec inside (H.264, HEVC) plays is AVFoundation's to say when it opens it.
public enum ModVideoFormat {
    /// How many bytes of a file `fileExtension(forHeader:)` needs.
    public static let headerLength = 12

    /// The major brands of the ISO media files that hold video, and the extension each is written with.
    /// Audio (`M4A `), pictures (`heic`, `avif`) and anything else in the same box format are not videos.
    private static let brands: [String: String] = [
        "isom": "mp4", "iso2": "mp4", "iso3": "mp4", "iso4": "mp4", "iso5": "mp4", "iso6": "mp4",
        "mp41": "mp4", "mp42": "mp4", "mp71": "mp4", "avc1": "mp4", "hvc1": "mp4", "dash": "mp4", "MSNV": "mp4",
        "XAVC": "mp4", "qt  ": "mov", "M4V ": "m4v", "M4VH": "m4v", "M4VP": "m4v",
    ]

    /// The extension of the video whose first bytes are `header`, or nil when they are not a video linkC plays.
    public static func fileExtension(forHeader header: Data) -> String? {
        guard header.count >= headerLength else { return nil }
        let bytes = [UInt8](header.prefix(headerLength))
        guard String(decoding: bytes[4..<8], as: UTF8.self) == "ftyp" else { return nil }
        return brands[String(decoding: bytes[8..<12], as: UTF8.self)]
    }
}

/// A video or audio file as the host found it: where it is, and what makes it this version of the file. Two
/// stamps are equal while the file is the same, so a redraw keeps it playing where it was, and differ once it is
/// rewritten or replaced, so the new one starts from the beginning.
public struct ModMediaFile: Hashable, Sendable {
    public let path: String
    public let size: Int
    public let inode: UInt64
    /// The last change of its contents, in nanoseconds since 1970.
    public let modified: Int64

    public init(path: String, size: Int, inode: UInt64, modified: Int64) {
        self.path = path
        self.size = size
        self.inode = inode
        self.modified = modified
    }

    init(path: String, info: stat) {
        self.init(
            path: path, size: Int(info.st_size), inode: UInt64(info.st_ino),
            modified: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))
    }

    /// What the file at `path` is now, without following a link; nil when nothing is there.
    public static func stamp(of path: String) -> ModMediaFile? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return ModMediaFile(path: path, info: info)
    }
}

/// Where a `Video` or `Audio` element's file is, once the host has looked at it.
public enum ModMediaSource: Equatable, Sendable {
    /// Not looked at yet: what the decoder makes.
    case unloaded
    /// A video or audio file, checked by its first bytes. It is played from the file and never read into memory.
    case file(ModMediaFile)
    /// Why there is nothing to play; shown in its place.
    case problem(String)
}

/// The audio files linkC plays: MP3, WAV, M4A, AAC (ADTS) and FLAC, told apart by their first bytes, never by
/// the name.
public enum ModAudioFormat {
    /// How many bytes of a file `fileExtension(forHeader:)` needs.
    public static let headerLength = 12

    /// The `ftyp` brands of MPEG-4 audio.
    private static let brands: [String: String] = ["M4A ": "m4a", "M4B ": "m4a", "M4P ": "m4a"]

    /// The extension of the audio whose first bytes are `header`, or nil when they are not audio linkC plays.
    public static func fileExtension(forHeader header: Data) -> String? {
        let bytes = [UInt8](header.prefix(headerLength))
        func text(_ range: Range<Int>) -> String? {
            bytes.count >= range.upperBound ? String(decoding: bytes[range], as: UTF8.self) : nil
        }
        if text(0..<3) == "ID3" { return "mp3" }
        if text(0..<4) == "fLaC" { return "flac" }
        if text(0..<4) == "RIFF", text(8..<12) == "WAVE" { return "wav" }
        if text(4..<8) == "ftyp", let brand = text(8..<12) { return brands[brand] }
        // An MPEG frame: eleven set bits of sync. ADTS (AAC) is the one whose layer bits are 00.
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0 {
            if bytes[1] & 0xF6 == 0xF0 { return "aac" }
            if bytes[1] & 0x06 != 0 { return "mp3" }
        }
        return nil
    }
}

/// The arithmetic of an `Audio` element's player line: its clock, its bar, and where a click on the bar seeks.
public enum ModAudioClock {
    /// `elapsed/length` as `m:ss` (or `h:mm:ss`); a length not read yet is `-:--`.
    public static func text(elapsed: Double, length: Double?) -> String {
        let total = length.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let heard = elapsed.isFinite ? max(0, min(elapsed, total ?? elapsed)) : 0
        return format(heard) + "/" + (total.map(format) ?? "-:--")
    }

    /// The share heard, 0 to 100, for the bar.
    public static func percent(elapsed: Double, length: Double?) -> Int {
        guard let length, length.isFinite, length > 0, elapsed.isFinite else { return 0 }
        return Int((max(0, min(1, elapsed / length)) * 100).rounded())
    }

    /// The time a click `x` points along a bar `width` wide falls on, or nil when there is nothing to seek in.
    public static func seek(x: Double, width: Double, length: Double?) -> Double? {
        guard let length, length.isFinite, length > 0, width > 0 else { return nil }
        return max(0, min(1, x / width)) * length
    }

    private static func format(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded(.down))
        let (hours, minutes, rest) = (whole / 3600, whole / 60 % 60, whole % 60)
        return hours > 0
            ? "\(hours):" + String(format: "%02d:%02d", minutes, rest)
            : "\(minutes):" + String(format: "%02d", rest)
    }
}

/// A sound linkC can play: an `Audio` element's, or a `Video`'s once the user turned its sound on.
public enum ModSound<File: Hashable>: Hashable {
    case audio(File)
    case video(File)
}

/// Which sound is playing: at most one at a time across linkC, so starting one stops the one before. A stopped
/// `Audio` pauses; a stopped `Video` is muted and goes on playing. A video's sound is held by its file, so a
/// redraw of the same file keeps it, and a rewritten file starts silent.
public struct ModSoundSolo<File: Hashable> {
    public private(set) var playing: ModSound<File>?

    public init() {}

    /// Marks `sound` playing and returns the sounds that must stop for it.
    public mutating func start(_ sound: ModSound<File>) -> [ModSound<File>] {
        defer { playing = sound }
        guard let before = playing, before != sound else { return [] }
        return [before]
    }

    /// `sound` stopped: paused, ended, muted or gone.
    public mutating func stopped(_ sound: ModSound<File>) {
        if playing == sound { playing = nil }
    }

    /// Whether the video of `file` has its sound on.
    public func soundOn(video file: File) -> Bool {
        playing == .video(file)
    }
}
