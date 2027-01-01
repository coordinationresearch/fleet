import Foundation

/// How fast the Claude subs are being used over each picked TimeRange window (2h to 90d), plus the
/// 4 hours Pace band reads, against the rate they can keep up: n subs give n × 100 points a week,
/// so 7 subs sustain about 4.17 points an hour. A point is one percentage point
/// of one sub's weekly limit.
struct Burn: Equatable, Sendable, Codable {
    /// The windows the burn row shows, in minutes.
    static let windows = TimeRange.picks.map(\.minutes)
    /// The window an account row's current rate covers, in minutes.
    static let current = 20
    /// The window Pace band reads, whichever is picked: its floor is what the next hours need, and spend-down holds the
    /// same 4 hours against it. A month's average beside that floor can read as far short when the last hours aren't.
    static let recent = 240

    /// Points an hour over each window, keyed by its minutes, at what a point costs now: hours before an offer began count
    /// as the points the same work takes today (Offer), so they compare with today's band and capacity.
    var perHour: [Int: Double]
    /// Points an hour the subs sustain.
    var capacity: Double

    /// When cswap's log starts; a window reaching further back is averaged over the part the log holds.
    var since: Date? = nil
    var now: Date = .now
    /// The log's last rise.
    var until: Date? = nil
    /// When cswap's usage reads started failing for every account, while they still fail. On 2026-12-09 they
    /// failed with "network" from 19:44 to 23:09 and the 2h tile read 0.0×. Also when this Mac went to sleep, from its
    /// wake until cswap logs a reading.
    var dark: Date? = nil

    /// When the log stopped, if it has had no rise for 12 hours. Atlas's ended on 2026-12-05 and read 0.0× for days;
    /// Laptop's longest quiet stretch is about 2.5 hours.
    var stopped: Date? { until.flatMap { now.timeIntervalSince($0) > 12 * 3600 ? $0 : nil } }

    func ratio(_ minutes: Int) -> Double { capacity > 0 ? (perHour[minutes] ?? 0) / capacity : 0 }
    /// Whether the window's ratio is known: there are subs to divide by, the log is still being written, it
    /// reaches back over all of the window, within an hour, and cswap's reads have failed for at most half of it.
    func covers(_ minutes: Int) -> Bool {
        guard capacity > 0, stopped == nil, !darkens(minutes) else { return false }
        return since.map { $0 <= now.addingTimeInterval(3600 - Double(minutes) * 60) } ?? true
    }

    /// Since when reads fail, once that's most of the last hour: Pace band then says so in place of a verdict.
    var paceUnread: Date? { darkens(60) ? dark : nil }

    /// Whether failed reads cover more than half of the window.
    func darkens(_ minutes: Int) -> Bool { dark.map { now.timeIntervalSince($0) > Double(minutes) * 30 } ?? false }

    /// The window a forecast at the `minutes` window's rate reads: that one, or while failed reads cover more
    /// than half of it, the next longer one they don't.
    func rateWindow(_ minutes: Int) -> Int {
        darkens(minutes) ? Self.windows.first { $0 > minutes && !darkens($0) } ?? Self.windows.max()! : minutes
    }

    /// The picked window's rate, which the runway and the menu bar both read. Nil while it's unknown.
    func rate(picked minutes: Int) -> (minutes: Int, perHour: Double)? {
        let m = rateWindow(minutes)
        guard capacity > 0, stopped == nil, !darkens(m), let r = perHour[m] else { return nil }
        return (m, r)
    }

    /// One step: points an account used between two of cswap's readings.
    struct Step: Equatable, Sendable, Codable { var at: Date; var points: Double }

    static func from(_ steps: [Step], subs: Int, now: Date, since first: Date? = nil, dark: Date? = nil) -> Burn {
        // The log's times have no zone: flying west puts its newest lines hours ahead of now.
        let steps = steps.filter { $0.at <= now }
        var perHour: [Int: Double] = [:]
        // The failing stretch holds no readings, so each window averages the part before it.
        let darkMinutes = dark.map { max(0, now.timeIntervalSince($0) / 60) } ?? 0
        for m in windows + [recent] {
            let since = now.addingTimeInterval(-Double(m) * 60)
            // Over the hours the log holds, so a 90-day window on 40 days of log isn't cut by half.
            let span = min(Double(m), first.map { max(60, now.timeIntervalSince($0) / 60) } ?? Double(m))
            perHour[m] = steps.reduce(0) { $0 + ($1.at > since ? $1.points / Offer.cost($1.at) : 0) } * Offer.cost(now) * 60 / max(1, span - darkMinutes)
        }
        return Burn(perHour: perHour, capacity: Double(subs) * 100 / 168, since: first, now: now,
                    until: steps.map(\.at).max(), dark: dark)
    }

    /// What reading cswap's log carries from one piece to the next.
    struct LogState {
        /// Each account's last weekly percent, and when cswap logged it.
        var last: [String: Double] = [:]
        var seen: [String: Date] = [:]
        /// Accounts whose usage read failed since the last usage line, and when the first and last failed.
        var failing: Set<String> = []
        var failSince: Date?
        var lastFail: Date?
        /// When each stretch of failed reads began, once three accounts failed in it.
        var outages: [Date] = []
        /// Each account's steps over the two hours before its last rise, for the account rows' numbers.
        var recent: [String: [Step]] = [:]
        /// The stretches this Mac slept through (`Burn.asleep`), oldest first, and the newest usage line's own time.
        var asleep: [DateInterval] = []
        var lastUsage: Date?

        /// When an account last read at `seen` stopped being read, for a rise logged at `at`: the sleep that ended
        /// between them, within the hour before `at`. A later rise is use since the wake.
        func slept(seen: Date, at: Date) -> Date? {
            asleep.last { $0.end > seen && $0.end <= at && at < $0.end.addingTimeInterval(3600) }.map { max($0.start, seen) }
        }

        /// Points each account used in the last `minutes`, two hours at most, for the accounts that used any.
        func used(minutes: Int, now: Date) -> [String: Double] {
            let since = now.addingTimeInterval(-Double(minutes) * 60)
            return recent.compactMapValues { steps in
                let points = steps.reduce(0) { $0 + ($1.at > since && $1.at <= now ? $1.points : 0) }
                return points > 0 ? points : nil
            }
        }

        /// Three accounts failing with no usage line between is cswap's reads failing, not one account's
        /// rate limit (account 9 alone draws http-429s most days).
        var outage: Date? { failing.count >= 3 ? failSince : nil }

        /// The start of a stretch of failed reads still going on at `now`: one failed within the hour, or the Mac woke
        /// within it and cswap has logged no usage since. After a battery ran out overnight,
        /// the last 4 hours read 0 points until the next reading, so every account's bar said all of it would expire.
        func dark(now: Date) -> Date? {
            let failing = lastFail.flatMap { now.timeIntervalSince($0) < 3600 ? outage : nil }
            let slept = asleep.last.flatMap { sleep -> Date? in
                let last = lastUsage ?? sleep.start
                return last < sleep.end && now < sleep.end.addingTimeInterval(3600) ? max(sleep.start, last) : nil
            }
            return [failing, slept].compactMap { $0 }.min()
        }
    }

    /// The stretches over an hour with none of `beats`, the times something here ran: Fleet's own samples, one every 10
    /// minutes while it's open, and every line of cswap's log. The log alone can go quiet for over 2 hours on an awake
    /// Mac, and the samples stop when Fleet is closed, so a stretch counts only if the Mac last woke or started (`woke`)
    /// after it began.
    static func asleep(_ beats: [Date], woke: Date? = nil) -> [DateInterval] {
        let beats = beats.sorted(), woke = woke ?? .distantFuture
        return zip(beats, beats.dropFirst()).compactMap { $1.timeIntervalSince($0) > 3600 && $0 < woke ? DateInterval(start: $0, end: $1) : nil }
    }

    /// When this Mac last woke from sleep, or started if it hasn't slept since. Nil when macOS doesn't say.
    static var woke: Date? {
        ["kern.waketime", "kern.boottime"].compactMap { name in
            var t = timeval(), size = MemoryLayout<timeval>.size
            guard sysctlbyname(name, &t, &size, nil, 0) == 0, t.tv_sec > 0 else { return nil }
            return Date(timeIntervalSince1970: Double(t.tv_sec))
        }.max()
    }

    /// One usage reading or failed read, from cswap's log or the usage series.
    struct Reading: Equatable, Sendable {
        /// When it was read: a log line's own stamp, or a series row's fetch time.
        var at: Date
        /// What orders it against the other file, in whole milliseconds since 1970, as spend-down keys it too, so
        /// a log line and a row on one millisecond tie exactly. A log line's stamp, or the previous log reading's
        /// key when that is later, so the log keeps its own order: its stamps carry no zone, and Laptop's went
        /// from 12:28 back to 9:34 on 2026-12-08. A series row's fetch time.
        var key: Int64
        /// The account's email, or for a failed read cswap's account number.
        var account: String
        /// The weekly percent; nil for a failed read.
        var pct: Double?
    }

    /// Reads cswap's log lines `… - INFO - usage <email>: … 7d 67% …` and `… - WARNING - Usage fetch failed
    /// for account N: …` into readings, keyed after `previous` (the last key of what came before in the log).
    static func readings(_ text: Substring, after previous: Int64? = nil) -> [Reading] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var out: [Reading] = []
        var last = previous
        for line in text.split(separator: "\n") {
            guard line.count > 19, let at = f.date(from: String(line.prefix(19))) else { continue }
            var reading: Reading
            if let tag = line.range(of: " - WARNING - Usage fetch failed for account ") {
                let account = line[tag.upperBound...].prefix { $0 != ":" }
                reading = Reading(at: at, key: 0, account: String(account), pct: nil)
            } else {
                guard let tag = line.range(of: " - INFO - usage ") else { continue }
                let rest = line[tag.upperBound...]
                guard let colon = rest.firstIndex(of: ":"), let week = rest.range(of: "7d ") else { continue }
                let digits = rest[week.upperBound...].prefix { $0.isNumber || $0 == "." }
                guard let pct = Double(digits) else { continue }
                reading = Reading(at: at, key: 0, account: String(rest[..<colon]), pct: pct)
            }
            // The stamp's milliseconds: "2026-12-08 12:28:23,000".
            let tail = line.dropFirst(19)
            let digits = tail.first == "," ? tail.dropFirst().prefix { $0.isASCII && $0.isNumber } : ""
            reading.key = Int64(at.timeIntervalSince1970) * 1000 + (Int64(String((digits + "00").prefix(3))) ?? 0)
            if let last, last > reading.key { reading.key = last }
            last = reading.key
            out.append(reading)
        }
        return out
    }

    /// Reads the usage series' rows, `<epoch>\t<email>\t<percent>\t<source>`, one reading each, keyed by its
    /// epoch. The text holds whole lines only; a row that doesn't parse is skipped, as is spend-down's cut row,
    /// `<epoch>\t-\t-\tcut`, which has no percent.
    static func seriesReadings(_ text: Substring) -> [Reading] {
        let number = { (s: Substring) -> Double? in
            let parts = s.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } })
            else { return nil }
            return Double(s)
        }
        return text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 4, let epoch = number(fields[0]), let pct = number(fields[2]),
                  !fields[1].isEmpty, !fields[1].contains(where: \.isWhitespace),
                  !fields[3].isEmpty, fields[3].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
            else { return nil }
            // Rounded as spend-down rounds it (series_key).
            return Reading(at: Date(timeIntervalSince1970: epoch), key: Int64((epoch * 1000 + 0.5).rounded(.down)),
                           account: String(fields[1]), pct: pct)
        }
    }

    /// cswap's log readings in their file order and the series' by time, as one list by key, the log's first
    /// on a tie. An explicit merge, since Swift doesn't promise a stable sort.
    static func merge(_ log: [Reading], _ series: [Reading]) -> [Reading] {
        let series = series.enumerated().sorted { ($0.element.key, $0.offset) < ($1.element.key, $1.offset) }.map(\.element)
        var out: [Reading] = []
        out.reserveCapacity(log.count + series.count)
        var i = 0, j = 0
        while i < log.count || j < series.count {
            if j == series.count || (i < log.count && log[i].key <= series[j].key) {
                out.append(log[i]); i += 1
            } else {
                out.append(series[j]); j += 1
            }
        }
        return out
    }

    /// Reads cswap's log text into steps: `readings`, then `steps(_:state:)` on them.
    static func steps(_ text: Substring, state: inout LogState) -> [Step] {
        steps(readings(text), state: &state)
    }

    /// The minutes cswap's log has any line in.
    static func minutes(_ text: Substring) -> [Date] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return Set(text.split(separator: "\n").map { $0.prefix(16) }).compactMap { f.date(from: String($0)) }
    }

    /// Turns readings into steps: each rise in an account's weekly percent since its last reading. A drop of more
    /// than 5 points is a reset, and the reading after it was all used since. `state` carries each account's last reading
    /// across calls, so the log can be read a piece at a time. A rise that ends a
    /// stretch of failed reads, or of this Mac's sleep, is spread over that stretch in
    /// 5-minute steps, since its points were used through it.
    static func steps(_ readings: [Reading], state: inout LogState) -> [Step] {
        var out: [Step] = []
        for r in readings {
            let at = r.at
            guard let pct = r.pct else {
                if state.failing.isEmpty { state.failSince = at }
                state.failing.insert(r.account)
                state.lastFail = at
                continue
            }
            if let start = state.outage { state.outages.append(start) }
            state.failing = []; state.failSince = nil; state.lastFail = nil
            state.lastUsage = max(state.lastUsage ?? at, at)
            let account = r.account
            if let prev = state.last[account] {
                let reset = prev - pct > 5
                // A dip of a few points is a stale reading from another cswap process, not a reset;
                // following it would count the climb back twice.
                if pct < prev, !reset { continue }
                let points = reset ? pct : pct - prev
                if points > 0 {
                    let gap = state.seen[account].flatMap { p in
                        [state.outages.first { $0 > p && $0 < at }, state.slept(seen: p, at: at)].compactMap { $0 }.min()
                    }
                    let rise = spread(points, from: gap ?? at, to: at)
                    out += rise
                    state.recent[account, default: []] += rise
                    state.recent[account]?.removeAll { $0.at < at.addingTimeInterval(-7200) }
                }
            }
            state.last[account] = pct
            state.seen[account] = at
        }
        if let oldest = state.seen.values.min() { state.outages.removeAll { $0 < oldest } }
        return out
    }

    /// `points` used between `from` and `to`, as equal steps every 5 minutes, ending at `to`.
    static func spread(_ points: Double, from: Date, to: Date) -> [Step] {
        let n = max(1, Int((to.timeIntervalSince(from) / 300).rounded(.up)))
        let each = to.timeIntervalSince(from) / Double(n)
        return (1...n).map { Step(at: from.addingTimeInterval(each * Double($0)), points: points / Double(n)) }
    }
}

/// Follows cswap's log, reading only what was added since the last call, and
/// keeps the longest window's steps. cswap rotates the log at 1 MB into `.log.1`, `.log.2`, …;
/// the first read and each rotation read those backups too, oldest first. Reading the live
/// file alone left 3 hours of log after the 2026-12-06 19:51 rotation, so 24h to 90d showed dashes
/// and the Pace forecast fell to nothing.
///
/// It reads a usage series beside the log when there is one: rows of readings another program keeps,
/// each stamped with an epoch, merged with the log's readings by time. Whenever either file gives new
/// readings, the steps are worked out again from all of them, so a row that arrives late still lands
/// before the failed reads logged after it. With no series file, as on Laptop, it reads as it did before
/// the series: each call's new lines add to the last call's steps.
@MainActor
final class BurnLog {
    private let url: URL
    private let series: URL?
    private var offset: UInt64 = 0
    private var inode: UInt64?
    private var seriesOffset: UInt64 = 0
    private var seriesInode: UInt64?
    /// Every reading of the log and its backups, and of the series, each in file order.
    private var logged: [Burn.Reading] = []
    private var rows: [Burn.Reading] = []
    private var logFirst: Date?
    private var state = Burn.LogState()
    /// When Fleet sampled, and the minutes of the log's lines read so far (Burn.asleep).
    private var beats: [Date] = []
    private var logMinutes: [Date] = []
    private var woke: Date?
    /// The sleeps the merged steps were last worked out with.
    private var steppedAsleep: [DateInterval] = []

    /// Notes that cswap ran at each of `text`'s lines, before its steps are worked out. No beats, no sleep: the log's
    /// own quiet proves nothing.
    private func hear(_ text: Substring = "") {
        guard !beats.isEmpty else { return }
        logMinutes += Burn.minutes(text)
        state.asleep = Burn.asleep(beats + logMinutes + rows.map(\.at), woke: woke)
    }
    private var steps: [Burn.Step] = []
    /// Whether the last call had a series file to merge.
    private var merging = false
    /// The first line of the oldest log there is, or the series' first row when that is earlier.
    private(set) var first: Date?
    /// Where each backup is copied, since cswap deletes its oldest at a later rotation. The installed
    /// Fleet keeps them in ai-usage/cswap-log/<Mac> for good.
    private let archive: URL?

    static var defaultArchive: URL? {
        guard Archive.installed else { return nil }
        return Archive.aiUsage.appendingPathComponent("cswap-log/" + (Host.this(Host.all())?.id ?? "this-mac"))
    }

    /// FLEET_CSWAP_LOG reads another log, such as a copy of Laptop's for a snapshot on a worker.
    static var defaultURL: URL {
        ProcessInfo.processInfo.environment["FLEET_CSWAP_LOG"].map { URL(fileURLWithPath: $0) }
            ?? Readers.home.appendingPathComponent(".claude-swap-backup/claude-swap.log")
    }

    /// The usage series the default log is read with, if any.
    static var defaultSeries: URL? {
        return nil
    }

    /// A reader of `url`, or of the default log with the default series. One given a log reads a series
    /// only when given one too, so tests never read this Mac's own.
    init(url: URL? = nil, archive: URL? = BurnLog.defaultArchive, series: URL? = nil) {
        self.url = url ?? BurnLog.defaultURL
        self.archive = archive
        self.series = series ?? (url == nil ? BurnLog.defaultSeries : nil)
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

    private static func inode(_ url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    /// The whole lines added to an open file since `offset`, which moves past them; the rest is read next time.
    private static func newLines(_ h: FileHandle, offset: inout UInt64) -> Substring? {
        try? h.seek(toOffset: offset)
        guard let data = try? h.readToEnd(), let text = String(data: data, encoding: .utf8),
              let end = text.lastIndex(of: "\n") else { return nil }
        let whole = text[...end]
        offset += UInt64(whole.utf8.count)
        return whole
    }

    /// When cswap's usage reads started failing for every account, while they still fail.
    func dark(now: Date) -> Date? { state.dark(now: now) }

    /// Points each account, by email, used in the last `minutes`, as of the last `read`.
    func used(minutes: Int, now: Date) -> [String: Double] { state.used(minutes: minutes, now: now) }

    /// `beats` are the times of Fleet's own samples and `woke` when the Mac last did, which show when it slept.
    func read(now: Date, beats: [Date] = [], woke: Date? = nil) -> [Burn.Step] {
        self.woke = woke
        self.beats = beats.isEmpty ? [] : beats + [now]
        hear()
        let merge = series.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        if merge != merging {  // the series came or went: read everything again
            merging = merge; offset = 0
            logged = []; logFirst = nil; rows = []; seriesOffset = 0; seriesInode = nil
        }
        return merge ? readMerged(now: now) : readLog(now: now)
    }

    /// With no series: reads only what the log added since the last call and adds its steps to the last call's,
    /// as before the series. Working all of it out again at each change moved a rise after a backdated reading, since
    /// an earlier call had let go of an outage that reading could reach.
    private func readLog(now: Date) -> [Burn.Step] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return steps }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let node = Self.inode(url)
        if size < offset || (inode != nil && node != inode) { offset = 0 }  // the log was rotated
        inode = node
        if offset == 0 {
            state = Burn.LogState(); steps = []; first = nil; logMinutes = []
            for b in backups {
                guard let text = try? String(contentsOf: b, encoding: .utf8) else { continue }
                keep(text)
                first = first ?? Self.firstDate(text[...])
                hear(text[...])
                steps += Burn.steps(text[...], state: &state)
            }
        }
        try? h.seek(toOffset: offset)
        guard let data = try? h.readToEnd(), let text = String(data: data, encoding: .utf8) else { return steps }
        // Only whole lines; the rest is read next time.
        guard let end = text.lastIndex(of: "\n") else { return steps }
        let whole = text[...end]
        if offset == 0 { first = first ?? Self.firstDate(whole) }
        offset += UInt64(whole.utf8.count)
        hear(whole)
        steps += Burn.steps(whole, state: &state)
        let keep = now.addingTimeInterval(-Double(Burn.windows.max()!) * 60)
        steps.removeAll { $0.at < keep }
        return steps
    }

    /// With a series: keeps every reading of both files and works the steps out again from all of them whenever
    /// either gives new ones.
    private func readMerged(now: Date) -> [Burn.Step] {
        var changed = false
        if let h = try? FileHandle(forReadingFrom: url) {
            defer { try? h.close() }
            let size = (try? h.seekToEnd()) ?? 0
            let node = Self.inode(url)
            if size < offset || (inode != nil && node != inode) { offset = 0 }  // the log was rotated
            inode = node
            if offset == 0 {
                // The first read, or a rotation, which starts both files over.
                logged = []; logFirst = nil; rows = []; seriesOffset = 0; seriesInode = nil; logMinutes = []
                changed = true
                for b in backups {
                    guard let text = try? String(contentsOf: b, encoding: .utf8) else { continue }
                    keep(text)
                    logFirst = logFirst ?? Self.firstDate(text[...])
                    hear(text[...])
                    logged += Burn.readings(text[...], after: logged.last?.key)
                }
            }
            let start = offset
            if let whole = Self.newLines(h, offset: &offset) {
                if start == 0 { logFirst = logFirst ?? Self.firstDate(whole) }
                hear(whole)
                let new = Burn.readings(whole, after: logged.last?.key)
                if !new.isEmpty { logged += new; changed = true }
            }
        }
        if let series {
            if let h = try? FileHandle(forReadingFrom: series) {
                defer { try? h.close() }
                let size = (try? h.seekToEnd()) ?? 0
                let node = Self.inode(series)
                if size < seriesOffset || (seriesInode != nil && node != seriesInode) {  // replaced
                    rows = []; seriesOffset = 0; changed = true
                }
                seriesInode = node
                if let whole = Self.newLines(h, offset: &seriesOffset) {
                    let new = Burn.seriesReadings(whole)
                    if !new.isEmpty { rows += new; changed = true }
                }
            } else if seriesInode != nil {  // removed
                rows = []; seriesOffset = 0; seriesInode = nil; changed = true
            }
        }
        // A late line can show the Mac was awake after all, and the rises it spread go back to when they were read.
        hear()
        if changed || state.asleep != steppedAsleep {
            state = Burn.LogState()
            hear()
            steppedAsleep = state.asleep
            steps = Burn.steps(Burn.merge(logged, rows), state: &state)
            first = [logFirst, rows.map(\.at).min()].compactMap { $0 }.min()
        }
        let keep = now.addingTimeInterval(-Double(Burn.windows.max()!) * 60)
        steps.removeAll { $0.at < keep }
        return steps
    }
}
