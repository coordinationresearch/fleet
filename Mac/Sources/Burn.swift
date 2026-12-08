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
/// keeps the longest window's steps. cswap rotates the log at 1 MB into `.log.1`, `.log.2`, …;
/// the first read and each rotation read those backups too, oldest first. Reading the live
/// file alone left 3 hours of log after the 2026-12-06 19:51 rotation, so 24h to 90d showed dashes
/// and the Pace forecast fell to nothing.
@MainActor
final class BurnLog {
    private let url: URL
    private var offset: UInt64 = 0
    private var inode: UInt64?
    private var last: [String: Double] = [:]
    private var steps: [Burn.Step] = []
    /// The first line of the oldest log there is.
    private(set) var first: Date?
    /// Where each backup is copied, since cswap deletes its oldest at a later rotation. The installed
    /// Fleet keeps them in ai-usage/cswap-log/<Mac> for good.
    private let archive: URL?

    static var defaultArchive: URL? {
        guard Archive.installed else { return nil }
        return Archive.aiUsage.appendingPathComponent("cswap-log/" + (Host.this(Host.all())?.name ?? "this-mac"))
    }

    init(url: URL = Readers.home.appendingPathComponent(".claude-swap-backup/claude-swap.log"), archive: URL? = BurnLog.defaultArchive) {
        self.url = url
        self.archive = archive
    }

    /// Copies a backup as claude-swap-<its first time>.log, named by content so cswap's renumbering
    /// doesn't copy it twice. A copy as large as the backup is already whole.
    private func keep(_ text: String) {
        guard let archive, let stamp = text.split(separator: "\n").first?.prefix(19), stamp.count == 19 else { return }
        let name = "claude-swap-" + stamp.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: ":", with: "-") + ".log"
        let dest = archive.appendingPathComponent(name)
        let had = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.intValue ?? -1
        guard had < text.utf8.count else { return }
        try? FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: dest, options: .atomic)
    }

    /// The rotated backups, oldest (highest number) first.
    private var backups: [URL] {
        let dir = url.deletingLastPathComponent(), name = url.lastPathComponent
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return files.compactMap { f -> (Int, URL)? in
            guard f.hasPrefix(name + "."), let n = Int(f.dropFirst(name.count + 1)) else { return nil }
            return (n, dir.appendingPathComponent(f))
        }.sorted { $0.0 > $1.0 }.map(\.1)
    }

    private static func firstDate(_ text: Substring) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return text.split(separator: "\n").lazy.compactMap { f.date(from: String($0.prefix(19))) }.first
    }

    func read(now: Date) -> [Burn.Step] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return steps }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let node = (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        if size < offset || (inode != nil && node != inode) { offset = 0 }  // the log was rotated
        inode = node
        if offset == 0 {
            last = [:]; steps = []; first = nil
            for b in backups {
                guard let text = try? String(contentsOf: b, encoding: .utf8) else { continue }
                keep(text)
                first = first ?? Self.firstDate(text[...])
                steps += Burn.steps(text[...], last: &last)
            }
        }
        try? h.seek(toOffset: offset)
        guard let data = try? h.readToEnd(), let text = String(data: data, encoding: .utf8) else { return steps }
        // Only whole lines; the rest is read next time.
        guard let end = text.lastIndex(of: "\n") else { return steps }
        let whole = text[...end]
        if offset == 0 { first = first ?? Self.firstDate(whole) }
        offset += UInt64(whole.utf8.count)
        steps += Burn.steps(whole, last: &last)
        let keep = now.addingTimeInterval(-Double(Burn.windows.max()!) * 60)
        steps.removeAll { $0.at < keep }
        return steps
    }
}
