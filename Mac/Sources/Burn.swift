import Foundation

/// How fast the Claude subs are being used over each picked TimeRange window (2h to 90d), plus the
/// 4 hours the menu bar colors by, against the rate they can keep up: n subs give n × 100 points a week,
/// so 7 subs sustain about 4.17 points an hour. A point is one percentage point
/// of one sub's weekly limit.
struct Burn: Equatable, Sendable {
    /// The windows the burn row shows, in minutes.
    static let windows = TimeRange.picks.map(\.minutes)
    /// The window the menu bar's burn color uses, in minutes.
    static let menuBar = 240

    /// Points an hour over each window, keyed by its minutes.
    var perHour: [Int: Double]
    /// Points an hour the subs sustain.
    var capacity: Double

    /// When cswap's log starts; a window reaching further back is averaged over the part the log holds.
    var since: Date? = nil
    var now: Date = .now

    func ratio(_ minutes: Int) -> Double { capacity > 0 ? (perHour[minutes] ?? 0) / capacity : 0 }
    /// Whether the log reaches back over all of the window, within an hour.
    func covers(_ minutes: Int) -> Bool { since.map { $0 <= now.addingTimeInterval(3600 - Double(minutes) * 60) } ?? true }

    /// One step: points an account used between two of cswap's readings.
    struct Step: Equatable, Sendable { var at: Date; var points: Double }

    static func from(_ steps: [Step], subs: Int, now: Date, since first: Date? = nil) -> Burn {
        var perHour: [Int: Double] = [:]
        for m in windows + [menuBar] {
            let since = now.addingTimeInterval(-Double(m) * 60)
            // Over the hours the log holds, so a 90-day window on 40 days of log isn't cut by half.
            let span = min(Double(m), first.map { max(60, now.timeIntervalSince($0) / 60) } ?? Double(m))
            perHour[m] = steps.reduce(0) { $0 + ($1.at > since ? $1.points : 0) } * 60 / span
        }
        return Burn(perHour: perHour, capacity: Double(subs) * 100 / 168, since: first, now: now)
    }

    /// Reads cswap's log lines `… - INFO - usage <email>: … 7d 67% …` into steps:
    /// each rise in an account's weekly percent since its last reading. A drop
    /// is a reset and counts nothing. `last` carries each account's last reading
    /// across calls, so the log can be read a piece at a time.
    static func steps(_ text: Substring, last: inout [String: Double]) -> [Step] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var out: [Step] = []
        for line in text.split(separator: "\n") {
            guard let tag = line.range(of: " - INFO - usage "), line.count > 19,
                  let at = f.date(from: String(line.prefix(19))) else { continue }
            let rest = line[tag.upperBound...]
            guard let colon = rest.firstIndex(of: ":"), let week = rest.range(of: "7d ") else { continue }
            let digits = rest[week.upperBound...].prefix { $0.isNumber || $0 == "." }
            guard let pct = Double(digits) else { continue }
            let account = String(rest[..<colon])
            if let prev = last[account] {
                if pct > prev { out.append(Step(at: at, points: pct - prev)) }
                // A dip of a few points is a stale reading from another cswap process, not a reset;
                // following it would count the climb back twice.
                else if pct < prev, prev - pct <= 5 { continue }
            }
            last[account] = pct
        }
        return out
    }
}

/// Follows cswap's log, reading only what was added since the last call, and
/// keeps the longest window's steps.
@MainActor
final class BurnLog {
    private let url = Readers.home.appendingPathComponent(".claude-swap-backup/claude-swap.log")
    private var offset: UInt64 = 0
    private var last: [String: Double] = [:]
    private var steps: [Burn.Step] = []
    /// The log's first reading, from its first line.
    private(set) var first: Date?

    func read(now: Date) -> [Burn.Step] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return steps }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        if size < offset { offset = 0; last = [:]; steps = []; first = nil }  // the log was rotated
        try? h.seek(toOffset: offset)
        guard let data = try? h.readToEnd(), let text = String(data: data, encoding: .utf8) else { return steps }
        // Only whole lines; the rest is read next time.
        guard let end = text.lastIndex(of: "\n") else { return steps }
        let whole = text[...end]
        if offset == 0 {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            first = f.date(from: String(whole.prefix(19)))
        }
        offset += UInt64(whole.utf8.count)
        steps += Burn.steps(whole, last: &last)
        let keep = now.addingTimeInterval(-Double(Burn.windows.max()!) * 60)
        steps.removeAll { $0.at < keep }
        return steps
    }
}
