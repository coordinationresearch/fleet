import Foundation
import Observation

/// Everything the menu bar and popover show, refreshed in the
/// background. Usage refreshes every 5 minutes and when the popover opens
/// on stale data; spend every 30 minutes.
@MainActor
@Observable
final class UsageStore {
    private(set) var claude: [Sub] = []
    private(set) var others: [Sub] = []
    private(set) var days: [Day] = []
    /// Every day's spend Fleet has: the archive's, then the last 30 days' from CodexBar, oldest first.
    private(set) var spendHistory: [Day] = []
    /// Sessions started per hour for the last 7 days: [day][hour].
    private(set) var updatedAt: Date?
    /// Each provider's last good read. `updatedAt` moves when any of them answers, and a provider that failed keeps its
    /// last reading, so this says how old each one's numbers are.
    private(set) var readAt: [Sub.Kind: Date] = [:]
    private(set) var spendUpdatedAt: Date?
    /// The last spend read got nothing from CodexBar: `days` and `spendHistory` are the read before, from `spendUpdatedAt`.
    private(set) var spendFailed = false
    private(set) var refreshing = false
    private(set) var problem: String?

    /// Bars to hold in the menu bar until the first read, from the last samples: none for a service not in use.
    private(set) var expected: (claude: Int, others: Int) = (0, 0)

    let history = HistoryStore()
    private var timer: Timer?

    private(set) var fleet = Fleet(subs: [])
    /// The last 4 weeks of Claude use counted in subs, newest first.
    private(set) var weeks: [WeekNeed] = []
    var advice: Advice { Need.advice(weeks, have: claude.count) }
    private let alerts = Alerts()
    private let burnLog = BurnLog()
    private var remote: [RemoteLogins.Reading] = []
    private var remoteReadAt = Date.distantPast
    /// Points left at each weekly reset, by the reset's local day, for Claude and Codex.
    private(set) var unused: [String: UnusedDay] = [:]
    /// Points each provider used over the last 14 days, which against the same days' spend
    /// turns unused points into API-price dollars.
    private(set) var pointsUsed14d: (claude: Double, codex: Double) = (0, 0)
    /// Dollars at API prices per weekly point over the last 14 days, nil until both sides have something.
    var dollarsPerPoint: (claude: Double?, codex: Double?) {
        let span = days.suffix(14)
        func rate(_ dollars: Double, _ points: Double) -> Double? { points >= 1 && dollars >= 1 ? dollars / points : nil }
        return (rate(span.reduce(0) { $0 + $1.claude }, pointsUsed14d.claude), rate(span.reduce(0) { $0 + $1.codex }, pointsUsed14d.codex))
    }
    /// Use over each burn window (30m to 7d) against what the Claude subs sustain, from cswap's log.
    private(set) var burn: Burn?
    /// cswap's steps over the last week, which shape the runway's forecast hour by hour.
    private(set) var burnSteps: [Burn.Step] = []
    /// The pace that wastes nothing and the pace that doesn't run dry, with the forecast against them.
    private(set) var band: Band?
    /// Points left across today's Claude subs at each hour of the last week, from Fleet's own samples.
    private(set) var pastLeft: [Runway.Point] = []
    /// Each sub's weekly curve, worked out once per refresh instead of on every redraw.
    private(set) var curves: [String: [UsagePoint]] = [:]
    /// Counts refreshes, so views can skip redrawing when nothing new arrived.
    private(set) var version = 0
    var all: [Sub] { claude + others }

    /// The window picked in the Burn row, which the runway, Pace and the menu bar read.
    var pickedMinutes: Int { UserDefaults.standard.object(forKey: "runwayMinutes") as? Int ?? TimeRange.d1.minutes }
    /// Points an hour over that window, and the window it read: the next longer one while failed reads darken it.
    var pickedRate: (minutes: Int, perHour: Double)? { burn?.rate(picked: pickedMinutes) }

    /// The runway's hourly use for the next week: the `minutes` window's rate, spread over the hours the way
    /// last week used it. Before cswap's log loads, Fleet's own last 24 hours, flat.
    func runwayRates(minutes: Int, now: Date) -> [Double] {
        guard let burn, let level = burn.perHour[burn.rateWindow(minutes)] else { return [fleet.lastDay / 24] }
        return Runway.rates(steps: burnSteps, level: level, now: now)
    }
    var today: Day? { days.last }

    /// The last spend reading, kept on disk so a restart shows it before CodexBar answers.
    private static let spendCache = Archive.aiUsage.appendingPathComponent("spend.json")

    init() {
        expected = expectedBars(now: .now)
        if let data = try? Data(contentsOf: Self.spendCache), let saved = try? JSONDecoder().decode([Day].self, from: data) {
            days = saved
            spendUpdatedAt = (try? Self.spendCache.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
    }

    func start() {
        Task { await refreshUsage() }
        Task { await refreshSpend() }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.refreshUsage()
                if (self.spendUpdatedAt.map { Date.now.timeIntervalSince($0) } ?? .infinity) > 1700 { await self.refreshSpend() }
            }
        }
    }

    private func expectedBars(now: Date) -> (claude: Int, others: Int) {
        (history.known(.claude, now: now), history.known(.codex, now: now) + history.known(.devin, now: now))
    }

    /// What to report as unread: services that are on and in use here, and weren't read this time.
    nonisolated static func unread(read: Set<Sub.Kind>, on: Set<Sub.Kind>, inUse: Set<Sub.Kind>) -> [Sub.Kind] {
        Sub.Kind.allCases.filter { !read.contains($0) && on.contains($0) && inUse.contains($0) }
    }

    /// Adds what Codex's credits or Devin's extra usage went down by in the last
    /// 24 hours and 7 days, or how far back the readings go when that's less.
    private func spendLine(_ sub: Sub, now: Date) -> Sub {
        guard sub.balance != nil, let day = history.balanceSpent(sub, since: now.addingTimeInterval(-86_400)),
              let week = history.balanceSpent(sub, since: now.addingTimeInterval(-Sub.week)) else { return sub }
        let money = sub.kind == .devin
        func fmt(_ v: Double) -> String { money ? Format.money(v) : Format.count(v) }
        var s = sub
        let span = now.timeIntervalSince(day.from)
        if span < 3600 {
            s.extras.append("spend shows from \(Format.time(day.from.addingTimeInterval(3600)))")
        } else if span < 86_400 {
            s.extras.append("\(fmt(day.spent)) spent in \(Int(span / 3600))h")
        } else {
            s.extras.append("\(fmt(day.spent)) spent 24h · \(fmt(week.spent)) " + (span < Sub.week ? "\(Int(span / 86_400))d" : "7d"))
        }
        return s
    }

    func refreshIfStale() {
        if (updatedAt.map { Date.now.timeIntervalSince($0) } ?? .infinity) > 120 { Task { await refreshUsage() } }
    }

    func refreshUsage() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let now = Date.now
        let hasCswap = Readers.hasCswap
        let turnedOn = await Readers.servicesOn()
        async let c = Readers.claude(now: now, on: turnedOn)
        async let x = Readers.provider(.codex, now: now, on: turnedOn)
        async let d = Readers.provider(.devin, now: now, on: turnedOn)
        let (claudeSubs, codex, devin) = await (c, x, d)
        // claude-swap reads Claude whatever CodexBar has on.
        let on = hasCswap ? turnedOn.union([.claude]) : turnedOn
        if let claudeSubs {
            // Other Macs' logins, read at most every 5 minutes; a Mac that doesn't answer keeps its last reading.
            if now.timeIntervalSince(remoteReadAt) > 300 {
                remoteReadAt = now
                let fresh = await RemoteLogins.read(Host.others(Host.all()))
                remote = fresh + remote.filter { old in !fresh.contains { $0.host == old.host } }
            }
            claude = Sub.ordered(RemoteLogins.annotate(claudeSubs, with: remote))
        }
        let fresh = [codex, devin].compactMap { $0 }.map { history.hadBalance($0) ? $0.withEmptyBalance() : $0 }
        // Keep the last good reading for a provider that failed this time.
        others = Sub.ordered([Sub.Kind.codex, .devin].filter { on.contains($0) }.compactMap { k in fresh.first { $0.kind == k } ?? others.first { $0.kind == k } })
        if !on.contains(.claude) { claude = [] }
        var read = Set(fresh.map(\.kind))
        if claudeSubs != nil { read.insert(.claude) }
        for kind in read { readAt[kind] = now }
        var inUse = Set(Sub.Kind.allCases.filter { history.known($0, now: now) > 0 })
        if hasCswap { inUse.insert(.claude) }
        let missing = Self.unread(read: read, on: on, inUse: inUse).map { kind -> String in
            switch kind { case .claude: hasCswap ? "cswap" : "Claude"; case .codex: "Codex"; case .devin: "Devin" }
        }
        problem = missing.isEmpty ? nil : "Couldn't read " + missing.joined(separator: ", ")
        if claudeSubs != nil || !fresh.isEmpty {
            updatedAt = now
            history.record(all, at: now)
            expected = expectedBars(now: now)
            others = others.map { spendLine($0, now: now) }
            curves = Dictionary(all.map { ($0.id, history.curve(for: $0, now: now)) }, uniquingKeysWith: { a, _ in a })
            version += 1
            let steps = burnLog.read(now: now)
            let lastHour = burnLog.lastHour(now: now)
            claude = claude.map { var s = $0; s.lastHour = s.email.flatMap { lastHour[$0] }; return s }
            burn = steps.isEmpty ? nil : Burn.from(steps, subs: claude.count, now: now, since: burnLog.first, dark: burnLog.dark(now: now))
            burnSteps = steps
            // The same hours of the last two weeks; with under a week of log, the last 24 hours' rate, flat.
            let forecast = Band.forecast(steps: steps, since: burnLog.first, now: now)
            band = claude.isEmpty ? nil : Band.from(subs: claude, forecast: forecast.isEmpty ? [burn?.perHour[TimeRange.d1.minutes] ?? 0] : forecast, now: now)
            // Today's reading closes the line at now, where the forecast starts.
            pastLeft = Runway.past(history.readings(since: now.addingTimeInterval(-Sub.week - 3600)), ids: claude.map(\.id), now: now)
                .filter { $0.hour < 0 } + [Runway.Point(hour: 0, left: claude.reduce(0) { $0 + 100 - $1.weekUsed })]
            let next = Fleet(
                subs: claude,
                burnPerDay: claude.reduce(0) { $0 + history.consumed($1, since: now.addingTimeInterval(-Sub.week), now: now) } / 7,
                // cswap's log reads every few minutes and goes back weeks; Fleet's history is the fallback.
                lastDay: burn.map { ($0.perHour[TimeRange.d1.minutes] ?? 0) * 24 }
                    ?? claude.reduce(0) { $0 + history.consumed($1, since: now.addingTimeInterval(-24 * 3600), now: now) })
            rolling { fleet = next }
            let claudeWindows = Need.windows(history.weeklySamples(.claude))
            let codexWindows = Need.windows(history.weeklySamples(.codex))
            weeks = Need.weeks(claudeWindows, now: now)
            let c = Unused.byDay(claudeWindows, now: now), x = Unused.byDay(codexWindows, now: now)
            unused = Dictionary(uniqueKeysWithValues: Set(c.keys).union(x.keys).map { ($0, UnusedDay(claude: c[$0] ?? 0, codex: x[$0] ?? 0)) })
            // The same 14 local days as the spend's last 14, today's part included.
            let since = Calendar.current.date(byAdding: .day, value: -13, to: Calendar.current.startOfDay(for: now))!
            pointsUsed14d = (Unused.used(claudeWindows, from: since, to: now), Unused.used(codexWindows, from: since, to: now))
            alerts.check(fleet: fleet, rates: runwayRates(minutes: TimeRange.d1.minutes, now: now),
                         devin: others.first { $0.kind == .devin }, claude: claude, now: now)
        }
    }


    private(set) var spendLoading = false

    /// When any Fleet on this Mac last started a spend read: the installed one, Fleet Dev and snapshots share it.
    static let spendStarted = Readers.home.appendingPathComponent("Library/Caches/fleet/spend-read-started")
    nonisolated static let spendEvery: TimeInterval = 15 * 60

    /// Whether a spend read may start: none started on this Mac in the last 15 minutes. A read takes 40 to 70% of a
    /// core for minutes, and on 2026-12-10 each of 58 installs relaunched Fleet on all three Macs and started two.
    nonisolated static func spendDue(lastStart: Date?, now: Date) -> Bool {
        guard let lastStart else { return true }
        return now.timeIntervalSince(lastStart) >= spendEvery || lastStart > now
    }

    func refreshSpend() async {
        // One read at a time: a 30-day read can outlast the 5-minute timer.
        guard !spendLoading else { return }
        let last = (try? Self.spendStarted.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard Self.spendDue(lastStart: last, now: .now) else { return }
        // Never two at once on this Mac, whichever Fleet started the other. One a quit Fleet left running still
        // fills CodexBar's scan cache, so it finishes rather than being stopped and started again.
        if await Readers.run("/usr/bin/pgrep", ["-f", "codexbar cost --json"], timeout: 10) != nil { return }
        spendLoading = true
        defer { spendLoading = false }
        try? FileManager.default.createDirectory(at: Self.spendStarted.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data().write(to: Self.spendStarted)
        let cal = Calendar.current
        let start = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: .now))!
        let cached = days.contains { $0.claude > 0 || $0.codex > 0 }
        fill(start: start, spend: nil)
        var read = false
        defer { spendFailed = !read }
        // 14 days comes back in a few minutes; 30 days can take far longer, so with nothing cached 14 fills in first.
        for n in cached ? [30] : [14, 30] {
            guard let spend = await Readers.spend(days: n) else { continue }
            read = true
            fill(start: start, spend: spend)
            if !spend.isEmpty, let data = try? JSONEncoder().encode(days) {
                try? data.write(to: Self.spendCache)
                if n == 30, Archive.live { Self.archiveSpend(spend, at: .now) }
            }
            spendUpdatedAt = .now
        }
    }

    /// Every 30-day spend reading, one line each in Archive.aiUsage's fleet-spend.jsonl, since
    /// CodexBar recomputes past days from logs that get deleted.
    static func archiveSpend(_ spend: [String: (claude: Double, codex: Double)], at now: Date,
                             to url: URL = Archive.aiUsage.appendingPathComponent("fleet-spend.jsonl")) {
        struct Line: Encodable { var at: Date; var days: [String: [String: Double]] }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = .sortedKeys
        let line = Line(at: now, days: spend.mapValues { ["claude": $0.claude, "codex": $0.codex] })
        if let data = try? enc.encode(line) { Archive.append(data, to: url) }
    }

    private func fill(start: Date, spend: [String: (claude: Double, codex: Double)]?) {
        let cal = Calendar.current
        let keyFmt = DateFormatter(); keyFmt.dateFormat = "yyyy-MM-dd"
        var out: [Day] = []
        for i in 0..<30 {
            let date = cal.date(byAdding: .day, value: i, to: start)!
            let key = keyFmt.string(from: date)
            var day = Day(date: key)
            if let v = spend?[key] { day.claude = v.claude; day.codex = v.codex } else if let old = days.first(where: { $0.date == key }) {
                day.claude = old.claude; day.codex = old.codex
            }
            out.append(day)
        }
        days = out
        let archived = Self.archivedSpend()
        spendHistory = (Set(archived.keys).union(out.map(\.date))).sorted().map { key in
            if let d = out.first(where: { $0.date == key }), d.total > 0 || archived[key] == nil { return d }
            let v = archived[key]!
            return Day(date: key, claude: v.claude, codex: v.codex)
        }
        version += 1
    }

    /// Each day's spend from the 30-day readings in fleet-spend.jsonl, the latest reading of each day, for the
    /// spend card's 90-day and 6-month ranges, which reach past CodexBar's 30.
    static func archivedSpend(url: URL = Archive.aiUsage.appendingPathComponent("fleet-spend.jsonl")) -> [String: (claude: Double, codex: Double)] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: (claude: Double, codex: Double)] = [:]
        for line in text.split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let days = obj["days"] as? [String: [String: Double]] else { continue }
            for (k, v) in days { out[k] = (v["claude"] ?? 0, v["codex"] ?? 0) }
        }
        return out
    }
}

extension UsageStore {
    /// What the Quotas popover and item read, as one value: `state` takes it, `apply` shows it in another copy of the
    /// popover. A stored property in neither this nor `localOnly` fails a
    /// test, so nothing the popover shows can be left out of it. Each source is dated inside it: each provider's last
    /// good read in `readAt`, spend in `spendUpdatedAt`, and the leaderboard, GitHub Actions, OpenAI's review summary
    /// and spend-down's line in their own `at`.
    struct State: Codable, Equatable {
        var claude: [Sub]
        var others: [Sub]
        var days: [Day]
        var spendHistory: [Day]
        var updatedAt: Date?
        var readAt: [Sub.Kind: Date]
        var spendUpdatedAt: Date?
        var spendFailed: Bool
        var problem: String?
        var expected: Bars
        var fleet: Fleet
        var weeks: [WeekNeed]
        var unused: [String: UnusedDay]
        var pointsUsed14d: Points
        var burn: Burn?
        var burnSteps: [Burn.Step]
        var band: Band?
        var pastLeft: [Runway.Point]
        var curves: [String: [UsagePoint]]
    }

    /// `expected` and `pointsUsed14d`, which the store keeps as tuples.
    struct Bars: Codable, Equatable { var claude: Int; var others: Int }
    struct Points: Codable, Equatable { var claude: Double; var codex: Double }

    /// What reads and writes on this Mac (the timer, the samples behind the curves, cswap's log, the other Macs'
    /// logins, the alerts), a read in progress, and `version`, which each copy counts for its own redraws.
    static let localOnly: Set<String> = {
        var names: Set<String> = ["refreshing", "spendLoading", "history", "timer", "alerts", "burnLog", "remote", "remoteReadAt", "version"]
        return names
    }()

    var state: State {
        State(claude: claude, others: others, days: days, spendHistory: spendHistory, updatedAt: updatedAt, readAt: readAt,
              spendUpdatedAt: spendUpdatedAt, spendFailed: spendFailed, problem: problem,
              expected: Bars(claude: expected.claude, others: expected.others), fleet: fleet, weeks: weeks, unused: unused,
              pointsUsed14d: Points(claude: pointsUsed14d.claude, codex: pointsUsed14d.codex), burn: burn, burnSteps: burnSteps,
              band: band, pastLeft: pastLeft, curves: curves)
    }

    /// Shows a reading taken elsewhere. It reads, records and alerts nothing. `version` moves when anything changed, so
    /// the charts that skip redraws draw it.
    func apply(_ s: State) {
        guard s != state else { return }
        claude = s.claude
        others = s.others
        days = s.days
        spendHistory = s.spendHistory
        updatedAt = s.updatedAt
        readAt = s.readAt
        spendUpdatedAt = s.spendUpdatedAt
        spendFailed = s.spendFailed
        problem = s.problem
        expected = (s.expected.claude, s.expected.others)
        if fleet != s.fleet { rolling { fleet = s.fleet } }
        weeks = s.weeks
        unused = s.unused
        pointsUsed14d = (s.pointsUsed14d.claude, s.pointsUsed14d.codex)
        burn = s.burn
        burnSteps = s.burnSteps
        band = s.band
        pastLeft = s.pastLeft
        curves = s.curves
        version += 1
    }
}
