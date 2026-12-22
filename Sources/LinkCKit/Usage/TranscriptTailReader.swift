import Foundation

/// Incremental line reader over growing transcript files. Remembers a byte offset per path
/// and returns only complete lines appended since the last read — the offset never advances
/// past a partial trailing line, so a JSONL record mid-write is never handed out half-parsed.
/// A shrunken file (rotation/truncation) resets to the beginning. Missing files read as [].
public final class TranscriptTailReader {
    private var offsets: [String: UInt64] = [:]

    public init() {}

    /// Forgets how far `path` was read: another file is there now.
    func startOver(at path: String) { offsets[path] = nil }

    /// Complete lines appended since the last read of `path`. On a path's *first* read,
    /// `firstReadTailCap` (bytes) optionally seeks to `size - cap` and drops the leading
    /// partial line — bounding the cost of scanning a large historical file.
    public func readNewLines(at path: String, firstReadTailCap: Int? = nil) -> [String] {
        (try? readNewLinesReportingErrors(at: path, firstReadTailCap: firstReadTailCap).lines) ?? []
    }

    struct Read: Equatable {
        static let nothing = Read(lines: [], skipped: 0)
        let lines: [String]
        /// How many bytes at the start of the file a capped first read left out, up to the start of a line.
        let skipped: UInt64
    }

    /// The same incremental read, exposing failures to a caller that can report them. The public
    /// convenience above keeps its historical "missing or unreadable is empty" contract; live usage
    /// uses this form so a failed read is never cached as though it succeeded.
    func readNewLinesReportingErrors(at path: String, firstReadTailCap: Int? = nil) throws -> Read {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        } catch CocoaError.fileReadNoSuchFile {
            return .nothing
        } catch CocoaError.fileNoSuchFile {
            return .nothing
        }
        defer { try? handle.close() }
        let size = try handle.seekToEnd()

        var start: UInt64
        var dropFirstLine = false
        let isFirst: Bool
        if let stored = offsets[path], stored <= size {
            start = stored
            isFirst = false
        } else {
            start = 0  // never read, or truncated → start over
            isFirst = true
        }
        if isFirst, let cap = firstReadTailCap, size > UInt64(cap) {
            start = size - UInt64(cap)
            dropFirstLine = true  // almost certainly lands mid-line
        }
        guard start < size else { return .nothing }

        try handle.seek(toOffset: start)
        var data = try handle.readToEnd() ?? Data()

        // A capped first read almost certainly landed mid-line — and possibly mid multi-byte
        // UTF-8 character. Skip through the first newline BYTE, in the raw Data, before ever
        // decoding: a newline byte (0x0A) can never occur inside a multi-byte UTF-8 sequence,
        // so everything after it is guaranteed to start on a character boundary. Decoding
        // first and searching for "\n" in the resulting String would fail the whole buffer
        // the moment the cut splits a character, discarding a real record along with the
        // partial line. Unless the cap landed exactly *on* a newline — then nothing to skip.
        if dropFirstLine, data.first != 0x0A {
            // All of it is inside one line still being written. That is no place to read on from, so the next
            // read is a first one too.
            guard let firstNewline = data.firstIndex(of: 0x0A) else { return .nothing }
            let consumed = data.distance(from: data.startIndex, to: firstNewline) + 1
            start += UInt64(consumed)
            data = data[data.index(after: firstNewline)...]
        }

        guard let text = String(data: data, encoding: .utf8) else {
            throw LinkCError.process("transcript at \(path) contains invalid UTF-8")
        }

        // Consume only through the last newline; a partial trailing line stays for next time.
        let skipped = isFirst ? start : 0
        guard let lastNewline = text.utf8.lastIndex(of: 0x0A) else {
            offsets[path] = start
            return Read(lines: [], skipped: skipped)
        }
        offsets[path] = start + UInt64(text.utf8[...lastNewline].count)
        let lines = text.utf8[..<lastNewline].split(separator: 0x0A, omittingEmptySubsequences: true)
        return Read(lines: lines.map { String(Substring($0)) }, skipped: skipped)
    }
}
