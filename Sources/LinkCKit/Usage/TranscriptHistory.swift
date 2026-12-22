import Foundation

/// What a transcript holds before the end that `UsageTracker` reads first: the usage of its messages and the last
/// title. A long conversation's transcript runs past 400 MB, nearly all of it tool results, so only the lines that
/// can hold one of the two are looked at, and never on the main thread.
struct TranscriptHistory: Sendable {
    private(set) var usages: [MessageUsage] = []
    private(set) var title: String?

    /// Reads the first `end` bytes of the file at `path`. Throws when it cannot be read or the task is cancelled.
    nonisolated static func read(path: String, upTo end: UInt64, chunkSize: Int = 4 << 20) async throws -> TranscriptHistory {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var found = TranscriptHistory()
        var pending = Data()
        var left = end
        while left > 0 {
            try Task.checkCancellation()
            // Reading and decoding leave autoreleased objects behind, which no run loop drains here.
            let more = try autoreleasepool {
                guard let chunk = try handle.read(upToCount: Int(min(UInt64(chunkSize), left))), !chunk.isEmpty else { return false }
                left -= UInt64(chunk.count)
                pending.append(chunk)
                if let newline = pending.lastIndex(of: 0x0A) {
                    found.add(pending[..<newline])
                    pending = Data(pending[(newline + 1)...])
                }
                return true
            }
            if !more { break }
        }
        found.add(pending)
        return found
    }

    /// Takes in a run of whole lines.
    private mutating func add(_ lines: Data) {
        lines.withUnsafeBytes { bytes in
            TranscriptBytes.forEachLine(holding: TranscriptUsage.marker, in: bytes) { line in
                if let usage = TranscriptUsage.parse(line) { usages.append(usage) }
            }
            TranscriptBytes.forEachLine(holding: ClaudeTitle.marker, in: bytes) { line in
                if let named = ClaudeTitle.parse(line) { title = named }
            }
        }
    }
}

/// Finds the few lines of a transcript that matter by their bytes, without decoding the others.
enum TranscriptBytes {
    /// Whether `bytes` hold `marker`.
    static func contain(_ marker: StaticString, in bytes: UnsafeRawBufferPointer) -> Bool {
        first(marker, in: bytes, from: 0) != nil
    }

    /// Calls `body` with each line of `bytes` that holds `marker`, once, in order.
    static func forEachLine(
        holding marker: StaticString, in bytes: UnsafeRawBufferPointer, _ body: (UnsafeRawBufferPointer) -> Void
    ) {
        var from = 0
        while let hit = first(marker, in: bytes, from: from) {
            let start = bytes[from..<hit].lastIndex(of: 0x0A).map { $0 + 1 } ?? from
            let end = bytes[hit...].firstIndex(of: 0x0A) ?? bytes.count
            body(UnsafeRawBufferPointer(rebasing: bytes[start..<end]))
            from = min(end + 1, bytes.count)
        }
    }

    private static func first(_ marker: StaticString, in bytes: UnsafeRawBufferPointer, from: Int) -> Int? {
        guard let base = bytes.baseAddress, from < bytes.count,
              let hit = memmem(base + from, bytes.count - from, marker.utf8Start, marker.utf8CodeUnitCount)
        else { return nil }
        return UnsafeRawPointer(hit) - base
    }
}
