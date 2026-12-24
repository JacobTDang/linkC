import Foundation

/// What a transcript holds before the end that `UsageTracker` reads first: the usage of its messages, the last title
/// and the messages the user sent. A long conversation's transcript runs past 400 MB, nearly all of it tool results, so only the lines that
/// can hold one of them are looked at, and never on the main thread.
struct TranscriptHistory: Sendable {
    private(set) var usages: [MessageUsage] = []
    private(set) var title: String?
    private(set) var prompts = PromptTimeline()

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
            // Messages and answers in their order, so each line is looked at once.
            TranscriptBytes.forEachLine(holding: #""type":""#, in: bytes) { line in
                let isUsers = TranscriptBytes.contain(#""type":"user""#, in: line) && !TranscriptBytes.contain(#""tool_use_id""#, in: line)
                    || TranscriptBytes.contain(#""queued_command""#, in: line)
                let isAnswer = !isUsers && TranscriptBytes.contain(#""type":"assistant""#, in: line)
                    && TranscriptBytes.contain(#""type":"text""#, in: line)
                guard isUsers || isAnswer, let decoded = TranscriptLine.decode(String(decoding: line, as: UTF8.self)) else { return }
                prompts.add(decoded)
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
