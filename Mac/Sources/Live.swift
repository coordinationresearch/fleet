import Foundation
import Observation

/// One Mac's reading from the bundled `live.py`: per minute over the last 120, how many
/// transcripts were written to in that minute or the one before, by kind, and the API-price
/// dollars of the replies that finished in it, Claude's and Codex's apart.
struct LiveReading: Decodable, Equatable, Sendable {
    var host: String
    var now: Double
    var start: Double
    var top: [Int]
    var headless: [Int]
    var sub: [Int]
    var codex: [Int]
    var usd: [Double]
    /// Spend over each window up to 7 days, keyed by its minutes.
    var usd_min: [String: Double]
    /// Each window's spend buckets, oldest first, keyed by its minutes.
    var usd_buckets_min: [String: [Double]]? = nil
    /// Minutes of spend this Mac's ledger holds, up to 7 days and an hour.
    var covered_min: Int
    /// Fable's part of `usd_min` and `usd_buckets_min`, and the minutes its ledger holds, which started later.
    var fable_min: [String: Double]? = nil
    var fable_buckets_min: [String: [Double]]? = nil
    var fable_covered_min: Int? = nil
    /// Codex's dollars, cut as Claude's `usd`, `usd_min` and `usd_buckets_min` are. Nil when no rollout could be read.
    var codex_usd: [Double]? = nil
    var codex_usd_min: [String: Double]? = nil
    var codex_usd_buckets_min: [String: [Double]]? = nil
    /// The minutes back over which every rollout is read.
    var codex_covered_min: Int? = nil
    /// The models of each window with no price: their dollars are in no sum.
    var codex_unpriced_min: [String: [String]]? = nil
    /// Rollouts written in the minutes shown that are in no count, and what couldn't be read.
    var codex_unsorted: Int? = nil
    var codex_error: String? = nil
    /// This Mac's default model in ~/.claude/settings.json, which live.py puts back on Opus when a `/model` pick moved it.
    var default_model: DefaultModel? = nil

    struct DefaultModel: Decodable, Equatable, Sendable {
        /// The default after the check; nil when settings.json names none.
        var model: String?
        /// The value live.py just replaced with Opus.
        var reset_from: String? = nil
        /// Why live.py couldn't read the default or put it back.
        var error: String? = nil
    }
}

/// Every Mac's readings merged minute by minute, with the cloud sessions building from fleet.py.
/// Sessions are the top-level terminal sessions (Claude and Codex) the user started; subagents are the ones
/// sessions spawn, and headless the `claude -p`, Agent SDK and `codex exec` runs agents and scripts start.
struct LiveSeries: Equatable, Sendable, Codable {
    static let minutes = 120

    /// The first minute shown; the last is `start + 119 minutes`, the minute in progress.
    var start: Date
    var sessions: [Int]
    var subagents: [Int]
    var headless: [Int]
    var cloud: [Int]
    var usd: [Double]
    /// The Macs that answered, by hostname.
    var hosts: [String]
    /// Dollars over each window, keyed by its minutes, summed over the Macs.
    var usdMinutes: [Int: Double]
    /// Hours every Mac's ledger covers, up to 169.
    var coveredHours: Double
    /// Dollars in each window's buckets, oldest first, summed over the Macs; see `bucketMinutes`.
    var usdBuckets: [Int: [Double]] = [:]
    /// When the reading's last minute ends, which every bucket counts back from.
    var end: Date { start.addingTimeInterval(Double(sessions.count) * 60) }
    /// Minutes in one bucket of each window (keyed by its minutes), as live.py's BUCKETS cuts them.
    static let bucketMinutes = [30: 2, 120: 5, 720: 30, 1440: 60, 10080: 420]
    /// Each Mac's sessions and spawned runs in the minute in progress, by hostname.
    var macs: [MacNow] = []
    /// Each Mac's sessions and spawned runs minute by minute, lined up with `sessions`, for the chart's hover.
    var perMac: [MacRow] = []
    /// Fable's part of `usdMinutes` and `usdBuckets`. Empty when a Mac's live.py doesn't split it.
    var fableMinutes: [Int: Double] = [:]
    var fableBuckets: [Int: [Double]] = [:]
    /// Hours every Mac's Fable ledger covers; nil when a Mac doesn't report one.
    var fableCoveredHours: Double? = nil
    /// Macs whose default model is off Opus and live.py couldn't put it back, or whose settings.json didn't read.
    /// Optional so a phone app older than this field still decodes the feed.
    var modelDrift: [ModelDrift]? = nil

    /// Codex's dollars; `usd`, `usdMinutes` and `usdBuckets` are Claude's alone. Optional so an older feed still decodes.
    var codex: CodexSpend? = nil

    struct ModelDrift: Equatable, Sendable, Codable {
        var host: String
        var model: String?
        var error: String
    }
    /// Fable's dollars over a window, or nil when a Mac's Fable ledger doesn't reach back over it.
    func fable(minutes: Int) -> Double? {
        guard let h = fableCoveredHours, h * 60 >= Double(min(minutes, Int(coveredHours * 60))) else { return nil }
        return fableMinutes[minutes]
    }

    struct MacNow: Equatable, Sendable, Codable {
        var host: String
        var sessions: Int
        var spawned: Int
    }

    struct MacRow: Equatable, Sendable, Codable {
        var host: String
        var sessions: [Int]
        var spawned: [Int]
    }

    /// Subagents and headless runs together, as each Mac's row shows them.
    var spawned: [Int] { zip(subagents, headless).map(+) }

    /// Each kind at minute `i`.
    func count(_ kind: SessionKind, at i: Int) -> Int {
        let row = switch kind { case .yours: sessions; case .subagent: subagents; case .headless: headless; case .cloud: cloud }
        return row.indices.contains(i) ? row[i] : 0
    }

    var now: (sessions: Int, local: Int, total: Int) {
        let s = sessions.last ?? 0, l = s + (spawned.last ?? 0)
        return (s, l, l + (cloud.last ?? 0))
    }

    /// The most agents at work at once (sessions, spawned runs and cloud together) in any of the last `minutes`,
    /// the minute in progress included.
    func peak(minutes: Int = 60) -> Int {
        let spawned = spawned
        return sessions.indices.suffix(minutes).map { i in
            sessions[i] + (spawned[safe: i] ?? 0) + (cloud[safe: i] ?? 0)
        }.max() ?? 0
    }

    /// Sessions now on this Mac and on the others, for the header. A reading's host is a hostname,
    /// matched to hosts.json as Fleet matches this Mac.
    func split(hosts: [Host], here: Host?) -> (here: Int, workers: Int) {
        let mine = macs.filter { m in here != nil && Host.this(hosts, names: [m.host])?.key == here?.key }
        let n = mine.reduce(0) { $0 + $1.sessions }
        return (n, (sessions.last ?? 0) - n)
    }

    /// Dollars in each 5-minute bucket, oldest first; the last bucket ends with the minute in progress.
    var fiveMinute: [Double] {
        stride(from: usd.count % 5, to: usd.count, by: 5).map { usd[$0..<min($0 + 5, usd.count)].reduce(0, +) }
    }

    /// The last 5 whole minutes plus the one in progress would overweight a fresh minute; the last
    /// five minutes are the five before the one in progress.
    var lastFive: Double { usd.dropLast().suffix(5).reduce(0, +) }

    /// Claude's spend since local midnight from the 24-hour buckets (the bucket midnight falls in counted by its
    /// share after it), and that plus the last 24 hours' hourly rate over the hours left: Spend by day's today bar,
    /// since CodexBar's day totals lag hours behind.
    func today(now: Date = .now) -> (soFar: Double, projected: Double)? {
        guard let b = usdBuckets[1440], !b.isEmpty else { return nil }
        let cal = Calendar.current, midnight = cal.startOfDay(for: now)
        var soFar = 0.0
        for (i, v) in b.enumerated() {
            let end = now.addingTimeInterval(-Double(b.count - 1 - i) * 3600), start = end.addingTimeInterval(-3600)
            guard end > midnight else { continue }
            soFar += start >= midnight ? v : v * end.timeIntervalSince(midnight) / 3600
        }
        let left = max(0, cal.date(byAdding: .day, value: 1, to: midnight)!.timeIntervalSince(now) / 3600)
        let perHour = (usdMinutes[1440] ?? b.reduce(0, +)) / max(1, min(24, coveredHours))
        return (soFar, soFar + perHour * left)
    }

    /// `silent` are the Macs that gave no reading: Codex's dollars are unknown without them.
    static func merge(_ readings: [LiveReading], cloud: [(at: Date, n: Int)], silent: [String] = []) -> LiveSeries? {
        guard let ref = readings.max(by: { $0.now < $1.now }) else { return nil }
        let n = minutes
        var sessions = Array(repeating: 0, count: n), subagents = sessions, headless = sessions, usd = Array(repeating: 0.0, count: n)
        var hours: [Int: Double] = [:]
        var buckets: [Int: [Double]] = [:]
        var fableHours: [Int: Double] = [:], fableBuckets: [Int: [Double]] = [:]
        var codex = CodexSpend(usd: usd, coveredHours: Double(readings.map { $0.codex_covered_min ?? 0 }.min() ?? 0) / 60)
        if !silent.isEmpty { (codex.coveredHours, codex.unread) = (0, silent) }
        var macs: [MacNow] = []
        var perMac: [MacRow] = []
        for r in readings {
            var row = MacRow(host: r.host, sessions: Array(repeating: 0, count: n), spawned: Array(repeating: 0, count: n))
            let last = { (a: [Int]) in a.last ?? 0 }
            macs.append(MacNow(host: r.host, sessions: last(r.top) + last(r.codex), spawned: last(r.sub) + last(r.headless)))
            // Each Mac's last minute is the minute in progress: the reads run together, and a minute
            // turning over between them shouldn't leave one Mac out of "now".
            let shift = n - r.top.count
            for i in 0..<r.top.count {
                let j = i + shift
                guard j >= 0, j < n else { continue }
                let s = r.top[i] + (r.codex.indices.contains(i) ? r.codex[i] : 0)
                let h = r.headless.indices.contains(i) ? r.headless[i] : 0
                let p = r.sub[i] + h
                sessions[j] += s
                subagents[j] += r.sub[i]
                headless[j] += h
                row.sessions[j] = s
                row.spawned[j] = p
                if r.usd.indices.contains(i) { usd[j] += r.usd[i] }
                if let v = r.codex_usd?[safe: i] { codex.usd[j] += v }
            }
            codex.add(r)
            perMac.append(row)
            for (k, v) in r.usd_min { if let m = Int(k) { hours[m, default: 0] += v } }
            for (k, row) in r.usd_buckets_min ?? [:] {
                guard let h = Int(k) else { continue }
                var sum = buckets[h] ?? Array(repeating: 0, count: row.count)
                for (i, v) in row.enumerated() where sum.indices.contains(i) { sum[i] += v }
                buckets[h] = sum
            }
            for (k, v) in r.fable_min ?? [:] { if let m = Int(k) { fableHours[m, default: 0] += v } }
            for (k, row) in r.fable_buckets_min ?? [:] {
                guard let h = Int(k) else { continue }
                var sum = fableBuckets[h] ?? Array(repeating: 0, count: row.count)
                for (i, v) in row.enumerated() where sum.indices.contains(i) { sum[i] += v }
                fableBuckets[h] = sum
            }
        }
        let fableCovered = readings.contains { $0.fable_covered_min == nil } ? nil : readings.compactMap(\.fable_covered_min).min()
        let drift = readings.compactMap { r in
            r.default_model.flatMap { d in d.error.map { ModelDrift(host: r.host, model: d.model, error: $0) } }
        }
        let start = Date(timeIntervalSince1970: ref.start)
        let samples = cloud.sorted { $0.at < $1.at }
        let cloudRow = (0..<n).map { i -> Int in
            let end = start.addingTimeInterval(Double(i + 1) * 60)
            return samples.last { $0.at < end }?.n ?? 0
        }
        return LiveSeries(start: start, sessions: sessions, subagents: subagents, headless: headless, cloud: cloudRow, usd: usd,
                          hosts: readings.map(\.host).sorted(), usdMinutes: hours,
                          coveredHours: Double(readings.map(\.covered_min).min() ?? 0) / 60,
                          usdBuckets: buckets, macs: macs.sorted { $0.host < $1.host },
                          perMac: perMac.sorted { $0.host < $1.host },
                          fableMinutes: fableHours, fableBuckets: fableBuckets,
                          fableCoveredHours: fableCovered.map { Double($0) / 60 }, modelDrift: drift.sorted { $0.host < $1.host }, codex: codex)
    }
}

/// Codex's dollars at API prices, summed over the Macs. A sum is known only when every Mac has read every rollout of its
/// window: a Mac that couldn't, gave no reading, or is still reading makes it unknown, never less.
struct CodexSpend: Equatable, Sendable, Codable {
    /// Dollars a minute, lined up with LiveSeries.usd.
    var usd: [Double]
    /// Dollars over each window and in its buckets, keyed by its minutes.
    var minutes: [Int: Double] = [:]
    var buckets: [Int: [Double]] = [:]
    /// Hours back over which every Mac has read every rollout; 0 when one read none.
    var coveredHours: Double
    /// The models of each window with no price.
    var unpriced: [Int: [String]] = [:]
    /// The Macs that read no rollout, by hostname, and those that gave no reading, by name.
    var unread: [String] = []
    /// Sessions of the last two hours in no count, on every Mac together.
    var unsorted = 0
    /// What each Mac couldn't read, by hostname.
    var errors: [String: String] = [:]

    /// The dollars over a window, or nil when a Mac hasn't read all of it.
    func dollars(minutes m: Int) -> Double? { coveredHours * 60 >= Double(m) ? minutes[m] ?? 0 : nil }

    /// Whether the minute `i` of `usd` is whole on every Mac.
    func covers(_ i: Int) -> Bool { coveredHours * 60 >= Double(usd.count - i) }

    /// The models with no price a window's sums leave out.
    func unpriced(minutes m: Int) -> [String] { unpriced[m] ?? [] }

    /// Adds one Mac's windows; the minutes are added as the series lines them up.
    fileprivate mutating func add(_ r: LiveReading) {
        errors[r.host] = r.codex_error
        guard let sums = r.codex_usd_min else { return unread.append(r.host) }
        unsorted += r.codex_unsorted ?? 0
        for (k, v) in sums { if let m = Int(k) { minutes[m, default: 0] += v } }
        for (k, row) in r.codex_usd_buckets_min ?? [:] {
            guard let m = Int(k) else { continue }
            let sum = buckets[m] ?? Array(repeating: 0, count: row.count)
            buckets[m] = sum.indices.map { sum[$0] + (row[safe: $0] ?? 0) }
        }
        for (k, models) in r.codex_unpriced_min ?? [:] {
            if let m = Int(k), !models.isEmpty { unpriced[m] = Set(unpriced[m] ?? []).union(models).sorted() }
        }
    }
}

/// Weekly points against dollars: how many points of one sub's week a dollar at API prices
/// used over the window both cover, from cswap's log and the Macs' transcripts. Cloud sessions
/// draw points too but leave no transcript here, so the rate runs a little high while they work.
struct LivePace: Equatable, Sendable, Codable {
    var pointsPerDollar: Double
    var hours: Double
    /// Points an hour the subs sustain (n × 100 a week).
    var capacity: Double

    static func from(series: LiveSeries, steps: [Burn.Step], subs: Int, now: Date) -> LivePace? {
        let hours = min(24, series.coveredHours)
        guard hours >= 1 else { return nil }
        let window = [120, 720, 1440].last { Double($0) <= hours * 60 } ?? 120
        let since = now.addingTimeInterval(-Double(window) * 60)
        let points = steps.reduce(0) { $0 + ($1.at > since && $1.at <= now ? $1.points : 0) }
        guard let dollars = series.usdMinutes[window], dollars > 1, points > 0 else { return nil }
        return LivePace(pointsPerDollar: points / dollars, hours: Double(window) / 60, capacity: Double(subs) * 100 / 168)
    }

    /// Points an hour at `dollars` spent over `minutes`.
    func pointsPerHour(_ dollars: Double, minutes: Double) -> Double { dollars * 60 / minutes * pointsPerDollar }
    /// Dollars in `minutes` that the subs sustain.
    func sustainable(minutes: Double) -> Double { pointsPerDollar > 0 ? capacity * minutes / 60 / pointsPerDollar : 0 }
}

/// Runs `live.py` on this Mac and, over SSH, on every other Mac in hosts.json, every 30 seconds.
/// Each finished minute goes once to Archive.history's live/.
@MainActor
@Observable
final class LiveStore {
    private(set) var series: LiveSeries?
    private(set) var pace: LivePace?
    /// The archive's last 24 hours, minute by minute, for the Sessions chart's 24h range; read every 5 minutes.
    private(set) var day: [LiveMinute] = []
    /// When `series` was last read; a read that fails keeps the last series and this.
    private(set) var readAt: Date?
    @ObservationIgnored private var dayReadAt: Date?
    /// Claude subs counted for the pace; the Quotas item knows how many.
    @ObservationIgnored var subs: () -> Int = { 7 }
    @ObservationIgnored private var cloud: [(at: Date, n: Int)] = []
    @ObservationIgnored private let burn = BurnLog()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var archived: Date?

    static let archive = Archive.history.appendingPathComponent("live")
    static var script: String? { Bundle.main.path(forResource: "live", ofType: "py") }
    /// rollout.py, which reads Codex's rollouts, as an argument for live.py and starts.py: sent over SSH, a script has no
    /// file beside it to import. Base64 needs no quotes. Without it Codex reads as unknown.
    nonisolated static let rollout: [String] = Bundle.main.url(forResource: "rollout", withExtension: "py")
        .flatMap { try? Data(contentsOf: $0) }.map { ["--rollout=" + $0.base64EncodedString()] } ?? []

    func start() {
        archived = Archive.records ? Self.lastArchived() : nil
        Task { await read() }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.read() }
        }
    }

    /// Records how many cloud sessions were building at `at`, from each fleet.py reading.
    func noteCloud(_ n: Int, at: Date) {
        cloud.append((at, n))
        cloud.removeAll { $0.at < at.addingTimeInterval(-3 * 3600) }
    }

    /// Seeds the cloud line with the last two hours of fleet.py readings from the archive.
    func seedCloud(now: Date = .now) {
        for day in [now.addingTimeInterval(-7200), now] {
            let url = Archive.dayFile(in: Archive.pipeline, at: day)
            guard let h = try? FileHandle(forReadingFrom: url) else { continue }
            let size = (try? h.seekToEnd()) ?? 0
            try? h.seek(toOffset: size > 3_000_000 ? size - 3_000_000 : 0)
            let data = (try? h.readToEnd()) ?? Data()
            try? h.close()
            let iso = ISO8601DateFormatter()
            for line in data.split(separator: UInt8(ascii: "\n")) {
                guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let at = (obj["at"] as? String).flatMap(iso.date), at > now.addingTimeInterval(-7200),
                      let rows = obj["cloud"] as? [[String: Any]] else { continue }
                if !cloud.contains(where: { $0.at == at }) {
                    cloud.append((at, rows.filter { ($0["building"] as? Bool) ?? ($0["flag"] as? String == "working") }.count))
                }
            }
        }
    }

    func read() async {
        guard !reading, let script = Self.script else { return }
        reading = true
        defer { reading = false }
        // Each Fleet keeps its own offsets on every Mac, so the daily Mac's, a worker's and Fleet Dev's never take each other's lines.
        let name = Archive.live ? [] : [Archive.installed ? "peer" : "dev"]
        // live.py reads a week back after its prices change: 43 s on a loaded Mac. Cut off, it would start over.
        let readings = await Readers.onEveryMac(script, args: name + Self.rollout, timeout: 180)
            .compactMap { try? JSONDecoder().decode(LiveReading.self, from: $0) }
        let silent = Host.silent(Host.all(), answered: readings.map(\.host))
        guard let s = LiveSeries.merge(readings, cloud: cloud, silent: silent) else { return }
        readAt = .now
        let p = LivePace.from(series: s, steps: burn.read(now: .now), subs: subs(), now: .now)
        rolling {
            if s != series { series = s }
            if p != pace { pace = p }
        }
        if Archive.records { archive(s) }
        if dayReadAt.map({ Date.now.timeIntervalSince($0) > 300 }) ?? true {
            dayReadAt = .now
            let dir = Self.archive
            let d = await Task.detached { LiveMinute.read(in: dir, now: .now) }.value
            if d != day { day = d }
        }
    }

    /// One line per finished minute: the minute, sessions, subagents, headless runs, the two together as
    /// spawned (all lines before 2026-11-26 have only that), cloud, Claude's dollars, the Macs read, each Mac's
    /// sessions and spawned runs by hosts.json name (since 2026-11-30, for the chart's By Mac), and Codex's dollars
    /// (`codex_usd`, since 2026-12-24), left out of a minute some Mac hadn't read.
    private func archive(_ s: LiveSeries) {
        let iso = ISO8601DateFormatter()
        // The last two minutes are still filling in (a session counts for two minutes after it writes).
        for i in 0..<(s.sessions.count - 2) {
            let t = s.start.addingTimeInterval(Double(i) * 60)
            if let archived, t <= archived { continue }
            var macs: [String: [Int]] = [:]
            for m in s.perMac {
                let k = SessionBand.mac(m.host), was = macs[k] ?? [0, 0]
                macs[k] = [was[0] + m.sessions[i], was[1] + m.spawned[i]]
            }
            var line: [String: Any] = ["t": iso.string(from: t), "sessions": s.sessions[i], "spawned": s.subagents[i] + s.headless[i],
                                       "subagents": s.subagents[i], "headless": s.headless[i],
                                       "cloud": s.cloud[i], "usd": (s.usd[i] * 10000).rounded() / 10000, "hosts": s.hosts,
                                       "macs": macs]
            if let c = s.codex, c.covers(i) { line["codex_usd"] = (c.usd[i] * 10000).rounded() / 10000 }
            guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { continue }
            Archive.append(data, to: Archive.dayFile(in: Self.archive, at: t))
            archived = t
        }
    }

    /// The last minute already in the archive, so a restart doesn't write it twice.
    private static func lastArchived(now: Date = .now) -> Date? {
        for day in [now, now.addingTimeInterval(-86400)] {
            guard let text = try? String(contentsOf: Archive.dayFile(in: archive, at: day), encoding: .utf8),
                  let last = text.split(separator: "\n").last,
                  let obj = (try? JSONSerialization.jsonObject(with: Data(last.utf8))) as? [String: Any],
                  let t = (obj["t"] as? String).flatMap(ISO8601DateFormatter().date) else { continue }
            return t
        }
        return nil
    }
}

extension LiveStore {
    /// What Live's views read, as one value: `state` takes it, `apply` shows it in another copy of the views. A stored
    /// property in neither this nor `localOnly` fails a test. The Macs that answered the last read are `series.hosts`
    /// and `series.macs`, all read at `readAt`; a Mac that didn't is in neither.
    struct State: Codable, Equatable {
        var series: LiveSeries?
        var pace: LivePace?
        var day: [LiveMinute]
        var readAt: Date?
    }

    /// What reads on this Mac (the timer, cswap's log, the cloud samples behind the series, the archive's place) and
    /// the hooks the app sets.
    static let localOnly: Set<String> = ["dayReadAt", "subs", "cloud", "burn", "timer", "reading", "archived"]

    var state: State { State(series: series, pace: pace, day: day, readAt: readAt) }

    /// Shows a reading taken elsewhere. It runs nothing and archives nothing.
    func apply(_ s: State) {
        if s.series != series || s.pace != pace {
            rolling {
                if s.series != series { series = s.series }
                if s.pace != pace { pace = s.pace }
            }
        }
        if s.day != day { day = s.day }
        readAt = s.readAt
    }
}

/// One finished minute from the live archive.
struct LiveMinute: Equatable, Sendable, Codable {
    var t: Date
    var sessions: Int
    var subagents: Int
    var headless: Int
    var cloud: Int
    /// Each Mac's sessions and spawned runs, by hosts.json name; empty on lines from before 2026-11-30.
    var macs: [String: [Int]] = [:]

    var spawned: Int { subagents + headless }

    /// One Mac's sessions, with its spawned runs when `all`; a line with no Macs counts everything as Other.
    func mac(_ name: String, all: Bool) -> Int {
        if macs.isEmpty { return name == SessionBand.other.label ? sessions + (all ? spawned : 0) : 0 }
        guard let m = macs[name], m.count == 2 else { return 0 }
        return m[0] + (all ? m[1] : 0)
    }

    func count(_ kind: SessionKind) -> Int {
        switch kind { case .yours: sessions; case .subagent: subagents; case .headless: headless; case .cloud: cloud }
    }

    /// The counts under the names the Macs go by now: a line from before a Mac's `shown` name has its label.
    static func renamed(_ counts: [String: [Int]], hosts: [Host]) -> [String: [Int]] {
        Dictionary(counts.map { word, n in (hosts.first { $0.name == word || $0.id == word }?.name ?? word, n) }) { a, b in
            zip(a, b).map(+)
        }
    }

    /// The minutes of the last `hours` in the archive's day files, oldest first.
    static func read(in dir: URL, now: Date, hours: Double = 24) -> [LiveMinute] {
        let since = now.addingTimeInterval(-hours * 3600)
        let iso = ISO8601DateFormatter()
        let hosts = Host.all()
        var out: [LiveMinute] = []
        for day in [since, now] where day == since || Archive.dayName(day) != Archive.dayName(since) {
            guard let data = try? Data(contentsOf: Archive.dayFile(in: dir, at: day)) else { continue }
            for line in data.split(separator: UInt8(ascii: "\n")) {
                guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let t = (o["t"] as? String).flatMap(iso.date), t > since else { continue }
                // A line from before the split has only spawned: it reads as subagents.
                let headless = o["headless"] as? Int ?? 0
                out.append(LiveMinute(t: t, sessions: o["sessions"] as? Int ?? 0,
                                      subagents: o["subagents"] as? Int ?? (o["spawned"] as? Int ?? 0) - headless,
                                      headless: headless, cloud: o["cloud"] as? Int ?? 0,
                                      macs: renamed(o["macs"] as? [String: [Int]] ?? [:], hosts: hosts)))
            }
        }
        return out.sorted { $0.t < $1.t }
    }
}
