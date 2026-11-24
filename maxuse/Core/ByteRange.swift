import Foundation

struct ByteRange: Hashable, Sendable {
    let lower: Int64
    let upper: Int64
    var count: Int64 { upper - lower + 1 }
    var header: String { "bytes=\(lower)-\(upper)" }

    init(lower: Int64, upper: Int64) throws {
        guard lower >= 0, upper >= lower, upper < Int64.max else { throw CinemaError.invalidRange }
        self.lower = lower
        self.upper = upper
    }

    static func parse(_ header: String?, length: Int64) throws -> ByteRange {
        guard length > 0 else { throw CinemaError.invalidRange }
        guard let header else { return try ByteRange(lower: 0, upper: length - 1) }
        guard header.hasPrefix("bytes="), !header.contains(",") else { throw CinemaError.invalidRange }
        let values = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard values.count == 2 else { throw CinemaError.invalidRange }
        if values[0].isEmpty {
            guard let suffix = Int64(values[1]), suffix > 0 else { throw CinemaError.invalidRange }
            return try ByteRange(lower: max(0, length - suffix), upper: length - 1)
        }
        guard let start = Int64(values[0]), start < length else { throw CinemaError.invalidRange }
        let end: Int64
        if values[1].isEmpty { end = length - 1 }
        else {
            guard let parsed = Int64(values[1]), parsed >= start else { throw CinemaError.invalidRange }
            end = min(parsed, length - 1)
        }
        return try ByteRange(lower: start, upper: end)
    }

    func matches(contentRange: String?, total: Int64) -> Bool {
        contentRange == "bytes \(lower)-\(upper)/\(total)"
    }
}
