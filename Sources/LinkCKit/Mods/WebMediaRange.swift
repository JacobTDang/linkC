import Foundation

/// One HTTP byte range; endpoints are inclusive.
public enum WebMediaRange: Equatable, Sendable {
    case full
    case partial(start: Int, end: Int)
    case unsatisfiable

    public static func parse(header: String?, size: Int) -> WebMediaRange {
        guard let header else { return .full }
        guard size > 0, header.hasPrefix("bytes="), !header.contains(",") else { return .unsatisfiable }
        let value = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard value.count == 2 else { return .unsatisfiable }
        guard value.allSatisfy({ $0.allSatisfy({ $0 >= "0" && $0 <= "9" }) }) else { return .unsatisfiable }
        if value[0].isEmpty {
            guard let suffix = Int(value[1]), suffix > 0 else { return .unsatisfiable }
            return .partial(start: max(0, size - min(size, suffix)), end: size - 1)
        }
        guard let start = Int(value[0]), start >= 0, start < size else { return .unsatisfiable }
        if value[1].isEmpty { return .partial(start: start, end: size - 1) }
        guard let end = Int(value[1]), end >= start else { return .unsatisfiable }
        return .partial(start: start, end: min(size - 1, end))
    }
}
