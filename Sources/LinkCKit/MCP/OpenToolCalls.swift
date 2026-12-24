import Foundation

/// The calls to a tool server that a conversation still waits for: a call in its transcript with no result after it.
enum OpenToolCalls {
    /// What starts the name of each of the server's tools. A character a tool's name cannot hold is an underscore there.
    private static func prefix(of server: String) -> String {
        "mcp__" + server.replacing(/[^A-Za-z0-9_-]/, with: "_") + "__"
    }

    /// Counts the open calls in the conversation at `transcript` and in its subagents'. A call from before `since` was made
    /// to an earlier copy of the server.
    static func count(of server: String, transcript: String, since: Date) throws -> Int {
        let main = URL(fileURLWithPath: transcript)
        let subagents = main.deletingPathExtension().appendingPathComponent("subagents")
        var files = [main]
        if FileManager.default.fileExists(atPath: subagents.path) {
            files += try FileManager.default.subpathsOfDirectory(atPath: subagents.path).filter { $0.hasSuffix(".jsonl") }
                .map(subagents.appendingPathComponent)
        }
        return try files.reduce(0) { total, file in
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            let calls = calls(to: server, in: lines(of: data, containing: [prefix(of: server)]), since: since)
            return total + (calls.isEmpty ? 0 : open(calls, in: lines(of: data, containing: Array(calls))))
        }
    }

    static func count(of server: String, in lines: [String], since: Date) -> Int {
        open(calls(to: server, in: lines, since: since), in: lines)
    }

    private static func calls(to server: String, in lines: [String], since: Date) -> Set<String> {
        let prefix = prefix(of: server)
        return Set(blocks(lines.filter { $0.contains(prefix) }).compactMap { line, block in
            guard block.type == "tool_use", block.name?.hasPrefix(prefix) == true, (line.timestamp ?? .distantFuture) >= since
            else { return nil }
            return block.id
        })
    }

    private static func open(_ calls: Set<String>, in lines: [String]) -> Int {
        calls.subtracting(blocks(lines).compactMap { $0.1.type == "tool_result" ? $0.1.toolUseId : nil }).count
    }

    private static func blocks(_ lines: [String]) -> [(TranscriptLine, TranscriptLine.Block)] {
        lines.compactMap(TranscriptLine.decode).flatMap { line -> [(TranscriptLine, TranscriptLine.Block)] in
            guard case .blocks(let blocks) = line.content else { return [] }
            return blocks.map { (line, $0) }
        }
    }

    /// The lines of `data` with any of `words` in them. A long conversation is over 100 MB, so only these are decoded.
    private static func lines(of data: Data, containing words: [String]) -> [String] {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return [] }
            var lines: [String] = []
            var start = 0
            while start < bytes.count {
                let end = memchr(base + start, 0x0A, bytes.count - start).map { base.distance(to: UnsafeRawPointer($0)) } ?? bytes.count
                if words.contains(where: { memmem(base + start, end - start, $0, $0.utf8.count) != nil }) {
                    lines.append(String(decoding: bytes[start..<end], as: UTF8.self))
                }
                start = end + 1
            }
            return lines
        }
    }
}
