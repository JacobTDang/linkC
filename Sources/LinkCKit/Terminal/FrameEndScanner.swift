import Foundation

/// Finds where frames of synchronized output end in a terminal byte stream: the last byte of each
/// `ESC [ ? 2026 l`, the byte on which SwiftTerm ends the frame. It carries a match over from one chunk to the
/// next, so a toggle cut in two is found too, and it holds no bytes back.
struct FrameEndScanner {
    private static let toggle = Array("\u{1b}[?2026l".utf8)
    /// How many bytes of the toggle the stream has just matched.
    private var matched = 0

    /// The index in `chunk` of the last byte of every end toggle that completes there. Between toggles it looks
    /// only for ESC bytes, so text costs a `memchr`, not a comparison per byte.
    mutating func ends(in chunk: ArraySlice<UInt8>) -> [Int] {
        chunk.withUnsafeBufferPointer { bytes in
            guard let base = bytes.baseAddress else { return [] }
            let toggle = Self.toggle
            var ends: [Int] = []
            var index = 0
            while index < bytes.count {
                if matched == 0 {
                    guard let found = memchr(base + index, Int32(toggle[0]), bytes.count - index) else { break }
                    index = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found)) + 1
                    matched = 1
                    continue
                }
                guard bytes[index] == toggle[matched] else {
                    // Read again as the possible start of a toggle: only its first byte is an ESC.
                    matched = 0
                    continue
                }
                matched += 1
                if matched == toggle.count {
                    ends.append(chunk.startIndex + index)
                    matched = 0
                }
                index += 1
            }
            return ends
        }
    }
}
