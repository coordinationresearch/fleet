import Foundation
import Observation

/// Everything the menu bar and popover show, refreshed in the
/// background. Usage refreshes every 5 minutes and when the popover opens
/// on stale data; spend every 30 minutes.
@MainActor
@Observable
final class QuotasStore {
    private(set) var claude: [Sub] = []
    private(set) var others: [Sub] = []
    private(set) var days: [Day] = []
    /// Every day's spend Fleet has: the archive's, then the last 30 days' from CodexBar, oldest first.
    private(set) var spendHistory: [Day] = []
    /// Claude's spend each day from every Mac's transcripts, which the app hands in: CodexBar reads only this Mac's,
    /// and on 2026-12-14 the 30-day Spend said less than half the transcripts' total. A day takes the larger.
    private(set) var fleetClaude: [String: Double] = [:]
    /// Codex's spend each day from every Mac and login, which the app hands in too: CodexBar reads one Mac's `~/.codex`.
    private(set) var fleetCodex: [String: Double] = [:]
    /// What the ledger read of the days it doesn't hold whole, and why a day in either is less than it cost.
    private var fleetCodexLeast: [String: Double] = [:]
    private var fleetCodexShort: [String: String] = [:]
    /// CodexBar's own days and history, before `fleetClaude` and `fleetCodex`: `days` and `spendHistory` are always these merged with
    /// them afresh, so a lower transcript reading replaces a higher one, and the spend cache keeps CodexBar's figures.
    private var codexbarDays: [Day] = []
    private var codexbarHistory: [Day] = []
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

    let history: HistoryStore
    private var timer: Timer?

    private(set) var fleet = Fleet(subs: [])
    /// The last 4 weeks of Claude use counted in subs, newest first.
    private(set) var weeks: [WeekNeed] = []
    /// This Mac's oldest Claude usage sample: before it, `weeks` reads no use, not none known.
    private(set) var weeksSince: Date?
    var advice: Advice { Need.advice(weeks, have: claude.count) }
    private let alerts = Alerts()
    private let burnLog = BurnLog()
    private var remote: [RemoteLogins.Reading] = []
    /// Other Macs' samples since the free resets began, by the Mac's key, read only while this Mac's leave an account's
    /// reset unknown. A Mac that doesn't answer keeps its last ones.
    private var farReadings: [String: [HistoryStore.Reading]] = [:]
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
    /// Pace band's range at each of the last 24 hours, oldest first (Band.past). Nil from a Mac before 2026-12-28.
    private(set) var pastBand: [Band.Edges?]?
    /// Points left across today's Claude subs at each hour of the last week, from Fleet's own samples.
    private(set) var pastLeft: [Runway.Point] = []
    /// Every hour of the limits Fleet has kept, which the Runway scrolls back through and the history window draws.
    /// Worked out off the main thread after each refresh. Views watch it directly, so it moves no `version`.
    private(set) var hourly: QuotasHistory?
    private var hourlyWork: Task<Void, Never>?
    /// Each sub's weekly curve, worked out once per refresh instead of on every redraw.
    private(set) var curves: [String: [UsagePoint]] = [:]
    /// Counts refreshes, so views can skip redrawing when nothing new arrived.
    private(set) var version = 0
    var all: [Sub] { claude + others }

    /// The window picked in the Burn row, which the runway, Pace and the menu bar read.
    var pickedMinutes: Int { UserDefaults.standard.object(forKey: "runwayMinutes") as? Int ?? TimeRange.d1.minutes }
    /// Points an hour over that window, and the window it read: the next longer one while failed reads darken it.
    var pickedRate: (minutes: Int, perHour: Double)? { burn?.rate(picked: pickedMinutes) }
    /// Pace band's rate (Burn.recent), or the picked window's from a Mac whose feed has no such window yet.
    var recentRate: (minutes: Int, perHour: Double)? { burn?.rate(picked: Burn.recent) ?? pickedRate }
    /// What each account loses if the week goes on as the last 24 hours did, at each hour's offer cost. A whole day, since
    /// the last 4 hours held for a week turned the bars orange every quiet night and cleared them by day.
    /// Nil while it's unknown.
    var expiring: (now: [String: Double], later: Double)? {
        guard let band, let burn, burn.paceUnread == nil, let day = burn.rate(picked: TimeRange.d1.minutes) else { return nil }
        return band.expiring(spending: Offer.spread(day.perHour, now: burn.now))
    }
    /// What Pace band draws. After 12 hours unread there's no rate left, and the section stays to say it's unread.
    var paceRate: (minutes: Int, perHour: Double)? { recentRate ?? (burn?.paceUnread == nil ? nil : (Burn.recent, 0)) }


    /// The runway's hourly use for the next week: the `minutes` window's rate, spread over the hours the way
    /// last week used it. Before cswap's log loads, Fleet's own last 24 hours, flat.
    /// Claude's part of it: with the pool read, Codex carries up to the movable share of each hour while it has build
    /// points, so the runway, "dry", "Buy N now" and their alerts are all after Codex's draw (one-builder-pool.md, decision 1).
    func runwayRates(minutes: Int, now: Date) -> [Double] {
        return burnRates(minutes: minutes, now: now)
    }

    /// The whole fleet's hourly use, before any of it moves to Codex.
    func burnRates(minutes: Int, now: Date) -> [Double] {
        guard let burn, let level = burn.perHour[burn.rateWindow(minutes)] else { return Offer.spread(Offer.rate(lastDay: fleet.lastDay, now: now), now: now) }
        // The level is at the reading's cost of a point, which an offer may have changed since.
        return Runway.rates(steps: burnSteps, level: level * Offer.cost(now) / Offer.cost(burn.now), now: now)
    }

    var today: Day? { days.last }

    /// The last spend reading, kept on disk so a restart shows it before CodexBar answers.
    private static let spendCache = Archive.aiUsage.appendingPathComponent("spend.json")

    init(history: HistoryStore = HistoryStore()) {
        self.history = history
        expected = expectedBars(on: Set(Sub.Kind.allCases), now: .now)
        if let data = try? Data(contentsOf: Self.spendCache), let saved = try? JSONDecoder().decode([Day].self, from: data) {
            codexbarDays = saved
            spendUpdatedAt = (try? Self.spendCache.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        // The 30d and 90d spend charts read spendHistory, and a read skipped within 15 minutes of the last one left it
        // empty: on 2026-12-14 the chart drew nothing after each install until the next read, up to 30 minutes on.
        codexbarHistory = Self.history(codexbarDays, archived: Self.archivedSpend())
        remerge()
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

    private func expectedBars(on: Set<Sub.Kind>, now: Date) -> (claude: Int, others: Int) {
        func count(_ kind: Sub.Kind) -> Int { on.contains(kind) ? history.known(kind, now: now) : 0 }
        return (count(.claude), count(.codex) + count(.devin))
    }

    /// What to report as unread: services that are on and in use here, and weren't read this time.
    nonisolated static func unread(read: Set<Sub.Kind>, on: Set<Sub.Kind>, inUse: Set<Sub.Kind>) -> [Sub.Kind] {
        Sub.Kind.allCases.filter { !read.contains($0) && on.contains($0) && inUse.contains($0) }
    }

    /// "Couldn't read Codex, Codex Inc": each service `unread` names, and after its service each sub read apart from
    /// it that didn't answer (the review Codex account), by its service and label. Nil when everything answered.
    nonisolated static func problem(unread: [Sub.Kind], subs: [Sub] = [], cswap: Bool) -> String? {
        let names = Sub.Kind.allCases.flatMap { kind -> [String] in
            let service: String = switch kind { case .claude: cswap ? "cswap" : "Claude"; case .codex: "Codex"; case .devin: "Devin" }
            return (unread.contains(kind) ? [service] : []) + subs.filter { $0.kind == kind }.map { "\(service) \($0.label)" }
        }
        return names.isEmpty ? nil : "Couldn't read " + names.joined(separator: ", ")
    }


    /// The Codex and Devin rows after a refresh, in `ids`' subs: each one's fresh reading, else its last good one, so a
    /// failed read of one account never hides or replaces another of the same kind.
    nonisolated static func others(_ ids: [String], fresh: [Sub], kept: [Sub]) -> [Sub] {
        Sub.ordered(ids.compactMap { id in fresh.first { $0.id == id } ?? kept.first { $0.id == id } })
    }

    /// The rows a refresh records in history: Claude's when cswap answered, and each other row read this time. A kept row
    /// still shows its last reading, but recorded at now it would archive an outage as reads that saw no change.
    nonisolated static func recorded(claude: [Sub], claudeRead: Bool, others: [Sub], fresh: Set<String>) -> [Sub] {
        (claudeRead ? claude : []) + others.filter { fresh.contains($0.id) }
    }

    /// `spendLine` on each sub read this refresh, whose ids are in `read`. A kept row already carries the line from the
    /// refresh that read it, so it stays exactly as kept: adding another each refresh its read failed stacked copies.
    static func spendLines(_ subs: [Sub], read: Set<String>, history: HistoryStore, now: Date) -> [Sub] {
        subs.map { read.contains($0.id) ? spendLine($0, history: history, now: now) : $0 }
    }

    /// Adds what Codex's credits or Devin's extra usage went down by in the last
    /// 24 hours and 7 days, or how far back the readings go when that's less. A balance at zero with nothing spent
    /// in 7 days shows no line at all.
    private static func spendLine(_ sub: Sub, history: HistoryStore, now: Date) -> Sub {
        guard sub.balance != nil, let day = history.balanceSpent(sub, since: now.addingTimeInterval(-86_400)),
              let week = history.balanceSpent(sub, since: now.addingTimeInterval(-Sub.week)) else { return sub }
        let money = sub.kind == .devin
        func fmt(_ v: Double) -> String { money ? Format.money(v) : Format.short(v) }
        var s = sub
        if sub.balance == 0, week.spent == 0 {
            s.extras.removeAll { $0 == sub.emptyBalanceLine }
            return s
        }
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
        // claude-swap reads Claude whatever CodexBar has on.
        let on = hasCswap ? turnedOn.union([.claude]) : turnedOn
        // Before the reads, which can take half a minute: a restart may have put back accounts turned off since.
        useServices(on, now: now)
        async let c = Readers.claude(now: now, on: turnedOn)
        async let x = Readers.provider(.codex, now: now, on: turnedOn)
        async let d = Readers.provider(.devin, now: now, on: turnedOn)
        let (claudeSubs, codex, devin) = await (c, x, d)
        // The Macs whose logins this refresh read, for the login alerts: a kept reading is shown, but never alerted on.
        var answered: Set<String> = []
        // With the keychain locked, whether this Mac's logins are out is unknown: they stay as they were.
        let ownLogins = claudeSubs.map { !$0.contains { $0.loginUnread == true } } ?? false
        if var claudeSubs {
            if !ownLogins {
                let out = Set(claude.filter(\.needsLogin).compactMap(\.email))
                for i in claudeSubs.indices where claudeSubs[i].email.map(out.contains) == true { claudeSubs[i].needsLogin = true }
            }
            // Other Macs' logins, read at most every 5 minutes; a Mac that doesn't answer keeps its last reading.
            if now.timeIntervalSince(remoteReadAt) > 300 {
                remoteReadAt = now
                let all = Host.all()
                let wanted = RemoteLogins.hosts(all)
                let asks = false
                let fresh = await RemoteLogins.read(wanted, asks: asks)
                // A Mac that stopped taking sessions loses its kept reading; an unreadable hosts.json keeps them all.
                remote = fresh + remote.filter { old in
                    !fresh.contains { $0.host == old.host } && (all.isEmpty || wanted.contains { $0.key == old.host.key })
                }
                answered = Set(fresh.map(\.host.name))
            }
            claude = markLogins(Sub.ordered(RemoteLogins.annotate(claudeSubs, with: remote)), own: ownLogins, answered: answered, now: now)
        }
        // Each service's own read, which `readAt` dates by kind.
        let services = [codex, devin].compactMap { $0 }
        let apart: (ids: [String], fresh: [Sub], unread: [Sub]) = ([], [], [])
        let fresh = (services + apart.fresh).map { history.hadBalance($0) ? $0.withEmptyBalance() : $0 }
        let ids = [Sub.Kind.codex, .devin].filter { on.contains($0) }.map { Sub(name: $0.rawValue, kind: $0, weekUsed: 0).id } + apart.ids
        // Keep the last good reading for a sub whose read failed this time.
        others = Self.others(ids, fresh: fresh, kept: others)
        var read = Set(services.map(\.kind))
        if claudeSubs != nil { read.insert(.claude) }
        for kind in read { readAt[kind] = now }
        // Codex and Devin are in use when their own read's sub has history: the review Codex account's samples say nothing
        // about the default account, which a Mac with only the review login never reads.
        var inUse = Set(Sub.Kind.allCases.filter { kind in
            kind == .claude ? history.known(kind, now: now) > 0 : history.holds(Sub(name: kind.rawValue, kind: kind, weekUsed: 0).id, now: now)
        })
        if hasCswap { inUse.insert(.claude) }
        problem = Self.problem(unread: Self.unread(read: read, on: on, inUse: inUse), subs: apart.unread, cswap: hasCswap)
        if claudeSubs != nil || !fresh.isEmpty {
            recordUsage(claudeRead: claudeSubs != nil, fresh: Set(fresh.map(\.id)), on: on, now: now)
            alerts.check(fleet: fleet, rates: runwayRates(minutes: TimeRange.d1.minutes, now: now),
                         devin: others.first { $0.kind == .devin }, claude: claude,
                         // When the readings came in, not when the refresh began: the login rule's clock starts here.
                         logins: Alerts.LoginReads(own: ownLogins, macs: answered), now: .now)
        }
    }

    /// Dates what's out and, on the daily Mac, starts relogin for what has stayed out (LoginWatch).
    private func markLogins(_ subs: [Sub], own ownRead: Bool, answered: Set<String>, now: Date) -> [Sub] {
        #if os(macOS)
        let hosts = Host.all(), here = Host.this(hosts), own = here?.name ?? "this Mac"
        var clock = UserDefaults.standard.dictionary(forKey: LoginWatch.clockKey) as? [String: Double] ?? [:]
        let before = clock, fresh = ownRead ? answered.union([own]) : answered
        let out = LoginWatch.mark(subs, own: own, fresh: fresh, tries: LoginTry.here() + LoginTry.started + remote.flatMap(\.tries), hosts: hosts,
                                  clock: &clock, now: now)
        if clock != before { UserDefaults.standard.set(clock, forKey: LoginWatch.clockKey) }
        return out
        #else
        return subs
        #endif
    }

    /// Drop disabled services before the reads, even if none answers. An enabled service keeps its bars while unread.
    func useServices(_ on: Set<Sub.Kind>, now: Date) {
        let bars = expectedBars(on: on, now: now)
        let kept = others.filter { on.contains($0.kind) }
        let dropClaude = !on.contains(.claude) && (!claude.isEmpty || !fleet.subs.isEmpty)
        guard dropClaude || kept.count != others.count || bars != expected else { return }
        expected = bars
        others = kept
        if dropClaude {
            claude = []
            settle(now: now)
        } else {
            // The glance caches the leading account by version.
            version += 1
        }
    }

    /// Record only fresh readings, then count bars for every enabled service with recent samples.
    func recordUsage(claudeRead: Bool, fresh: Set<String>, on: Set<Sub.Kind>, now: Date) {
        updatedAt = now
        let answered = Self.recorded(claude: claude, claudeRead: claudeRead, others: others, fresh: fresh)
        if !answered.isEmpty { history.record(answered, at: now) }
        expected = expectedBars(on: on, now: now)
        others = Self.spendLines(others, read: fresh, history: history, now: now)
        settle(now: now)
    }

    /// From a day before the free resets began, so the first reading after one has another to compare with.
    private static let freeResetsFrom = Offer.freeReset.start.addingTimeInterval(-86_400)

    /// Which of `subs` still have their free reset, by this Mac's samples, and the others' where it has a gap.
    private func freeResets(_ subs: [Sub], now: Date) -> [String: Bool] {
        now < Offer.freeReset.start || now >= Offer.freeReset.end ? [:]
            : Offer.freeResets(history.readings(since: Self.freeResetsFrom), others: Array(farReadings.values), ids: subs.map(\.id), now: now)
    }


    /// Points to a whole number, nil at 0: Codex's and Devin's readings are whole percents, so a fraction only says where
    /// between two of them the window started.
    static func whole(_ points: Double) -> Double? { points.rounded() > 0 ? points.rounded() : nil }

    /// Everything worked out from `claude`, `others` and the logs after a read.
    func settle(now: Date) {
        curves = Dictionary(all.map { ($0.id, history.curve(for: $0, now: now)) }, uniquingKeysWith: { a, _ in a })
        let steps = burnLog.read(now: now, beats: history.times, woke: Burn.woke)
        let used2h = burnLog.used(minutes: 120, now: now), lately = burnLog.used(minutes: Burn.current, now: now)
        let starts = NewSessions.defaultLogin
        let freeResets = freeResets(claude, now: now)
        let listed: Set<String> = []
        claude = claude.map { var s = $0
            s.takesNew = starts.takes(s)
            s.used2h = s.email.flatMap { used2h[$0] }
            s.rateNow = s.email.flatMap { lately[$0] }.map { $0 * 60 / Double(Burn.current) }
            s.freeReset = freeResets[s.id] ?? s.email.flatMap { listed.contains($0) ? true : nil }
            return s
        }
        // Codex and Devin aren't in cswap's log; Fleet's own readings of them, every 10 minutes, say the same.
        let at = { [readAt] (s: Sub) in s.readAt ?? readAt[s.kind] }
        let othersUsed = history.used(others, minutes: 120, now: now, readAt: at), othersLately = history.used(others, minutes: Burn.current, now: now, readAt: at)
        others = others.map { var s = $0
            s.used2h = othersUsed[s.id].flatMap(Self.whole)
            s.rateNow = othersLately[s.id].flatMap { Self.whole($0 * 60 / Double(Burn.current)) }
            return s
        }
        burn = steps.isEmpty ? nil : Burn.from(steps, subs: claude.count, now: now, since: burnLog.first, dark: burnLog.dark(now: now))
        burnSteps = steps
        // The same hours of the last two weeks; with under a week of log, the last 24 hours' rate, flat.
        let forecast = Band.forecast(steps: steps, since: burnLog.first, now: now)
        band = claude.isEmpty ? nil : Band.from(subs: claude, forecast: forecast.isEmpty ? Offer.spread(burn?.perHour[TimeRange.d1.minutes] ?? 0, now: now) : forecast, now: now)
        pastBand = claude.isEmpty ? nil : Band.past(history.readings(since: now.addingTimeInterval(-Double(PaceChart.hours + 4) * 3600)), hours: PaceChart.hours, now: now)
        // Today's reading closes the line at now, where the forecast starts. It reads a week more than it draws, for an
        // account that last read before the line starts.
        pastLeft = Runway.past(history.readings(since: now.addingTimeInterval(-2 * Sub.week - 3600)), ids: claude.map(\.id), now: now)
            .filter { $0.hour < 0 } + [Runway.Point(hour: 0, left: claude.reduce(0) { $0 + 100 - $1.weekUsed })]
        let next = Fleet(
            subs: claude,
            burnPerDay: claude.reduce(0) { $0 + history.consumed($1, since: now.addingTimeInterval(-Sub.week), now: now) } / 7,
            // cswap's log reads every few minutes and goes back weeks; Fleet's history is the fallback.
            lastDay: burn.map { ($0.perHour[TimeRange.d1.minutes] ?? 0) * 24 }
                ?? claude.reduce(0) { $0 + history.consumed($1, since: now.addingTimeInterval(-24 * 3600), now: now) })
        rolling { fleet = next }
        let claudeSamples = history.weeklySamples(.claude)
        let claudeWindows = Need.windows(claudeSamples)
        weeksSince = claudeSamples.map(\.point.at).min()
        let codexWindows = Need.windows(history.weeklySamples(.codex))
        weeks = Need.weeks(claudeWindows, now: now)
        // A free reset starts the week's use again, so what's unused and used counts each part; the weeks above don't, or
        // a gift would read as subs needed.
        let claudeParts = Need.windows(claudeSamples, freeResets: true)
        let c = Unused.byDay(claudeParts, now: now), x = Unused.byDay(codexWindows, now: now)
        unused = Dictionary(uniqueKeysWithValues: Set(c.keys).union(x.keys).map { ($0, UnusedDay(claude: c[$0] ?? 0, codex: x[$0] ?? 0)) })
        // The same 14 local days as the spend's last 14, today's part included.
        let since = Calendar.current.date(byAdding: .day, value: -13, to: Calendar.current.startOfDay(for: now))!
        // Claude's at a point's usual cost, so a day inside an offer weighs the work it did.
        pointsUsed14d = (Offer.pieces(from: since, to: now).reduce(0) { $0 + Unused.used(claudeParts, from: $1.start, to: $1.end) / $1.cost }, Unused.used(codexWindows, from: since, to: now))
        rebuildHourly(now: now)
        // Last, after everything the charts read: they redraw only when this moves. Bumped before `fleet` it let
        // SwiftUI draw the runway once for no subs and keep that until the next refresh, 5 minutes on.
        version += 1
    }

    /// Redraws the history from every reading kept: about 5,000 readings of 20 accounts, which is no work for the main thread.
    private func rebuildHourly(now: Date) {
        let own = history.readings(since: .distantPast), fill = history.filled, balances = history.codexBalances
        let names = Dictionary(others.filter { $0.kind == .codex }.map { ($0.id, $0.label) }, uniquingKeysWith: { a, _ in a })
        let api: [String: Double]? = nil
        hourlyWork?.cancel()
        hourlyWork = Task { [weak self] in
            let built = await Task.detached(priority: .utility) {
                QuotasHistory.build(own, fill: fill, balances: balances, codexNames: names, api: api, now: now)
            }.value
            guard !Task.isCancelled, let self, built != self.hourly else { return }
            self.hourly = built
        }
    }


    private(set) var spendLoading = false

    /// When any Fleet on this Mac last started a spend read: the installed one, Fleet Dev and snapshots share it.
    static let spendStarted = Readers.home.appendingPathComponent("Library/Caches/fleet/spend-read-started")
    nonisolated static let spendEvery: TimeInterval = 15 * 60

    /// Whether a spend read may start: none started on this Mac in the last 15 minutes. A read takes 40 to 70% of a
    /// core for minutes, and on 2026-12-10 each of a day's installs relaunched Fleet on every Mac and started two.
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
        // A made-up CodexBar (FLEET_CODEXBAR) scans nothing, so the README's pictures don't lose their spend to a real read.
        if ProcessInfo.processInfo.environment["FLEET_CODEXBAR"] == nil,
           await Readers.run("/usr/bin/pgrep", ["-f", "codexbar cost --json"], timeout: 10) != nil { return }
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
            if !spend.isEmpty, let data = try? JSONEncoder().encode(codexbarDays) {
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
            if let v = spend?[key] { day.claude = v.claude; day.codex = v.codex } else if let old = codexbarDays.first(where: { $0.date == key }) {
                day.claude = old.claude; day.codex = old.codex
            }
            out.append(day)
        }
        codexbarDays = out
        codexbarHistory = Self.history(out, archived: Self.archivedSpend())
        remerge()
        version += 1
    }

    private func remerge(now: Date = .now) {
        days = Self.overlay(Self.overlay(Self.window(codexbarDays, now: now), fleetClaude), codex: fleetCodex, least: fleetCodexLeast, short: fleetCodexShort, now: now)
        spendHistory = Self.overlay(Self.overlay(codexbarHistory, fleetClaude, adding: true), codex: fleetCodex, least: fleetCodexLeast,
                                    short: fleetCodexShort, adding: true, now: now)
    }

    /// The 30 calendar days ending today, each CodexBar's row or an empty one, so a cache a day old still ends on today
    /// and a transcript-only day in the window gets its row.
    nonisolated static func window(_ days: [Day], now: Date, calendar: Calendar = .current) -> [Day] {
        guard !days.isEmpty else { return days }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "yyyy-MM-dd"
        let today = calendar.startOfDay(for: now)
        let byDate = Dictionary(days.map { ($0.date, $0) }, uniquingKeysWith: { a, _ in a })
        return (0..<30).reversed().compactMap { back in
            calendar.date(byAdding: .day, value: -back, to: today).map { f.string(from: $0) }
        }.map { byDate[$0] ?? Day(date: $0) }
    }

    /// Takes every Mac's spend a day, keyed yyyy-MM-dd: Claude's for each day it's higher than CodexBar's, and Codex's
    /// for each day in `codex`. `least` holds a day read in part, and `short` why a day in either is less than it cost.
    func useFleetSpend(_ byDay: [String: Double], codex: [String: Double] = [:], least: [String: Double] = [:], short: [String: String] = [:]) {
        guard byDay != fleetClaude || codex != fleetCodex || least != fleetCodexLeast || short != fleetCodexShort else { return }
        fleetClaude = byDay
        fleetCodex = codex
        fleetCodexLeast = least
        fleetCodexShort = short
        remerge()
        version += 1
    }

    /// The days with Claude's spend raised to `fleet`'s where that's higher, and with `adding`, a row for each day
    /// only `fleet` has, oldest first, so the 90-day chart counts the days no CodexBar reading reached.
    nonisolated static func overlay(_ days: [Day], _ fleet: [String: Double], adding: Bool = false) -> [Day] {
        guard !fleet.isEmpty else { return days }
        var out = days.map { d in
            var d = d
            if let f = fleet[d.date], f > d.claude { d.claude = f }
            return d
        }
        guard adding else { return out }
        let have = Set(days.map(\.date))
        out += fleet.filter { !have.contains($0.key) }.map { var d = Day(date: $0.key); d.claude = $0.value; return d }
        return out.sorted { $0.date < $1.date }
    }

    /// The days with Codex's spend from `fleet`: exactly its number, a zero included. A day only `least` has takes the
    /// larger of the two, since neither holds all of it. A day neither knows keeps its own, this Mac's alone, marked once
    /// the ledger has begun. One that ended is marked even with no reason in `short`: it was today's total so far when the
    /// ledger was last read. With `adding`, a row for each day only the ledger has Codex on, oldest first.
    nonisolated static func overlay(_ days: [Day], codex fleet: [String: Double], least: [String: Double] = [:], short: [String: String] = [:],
                                    adding: Bool = false, now: Date = .now) -> [Day] {
        guard !fleet.isEmpty || !least.isEmpty else { return days }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let today = f.string(from: now)
        let first = Set(fleet.keys).union(least.keys).min() ?? today
        let short = least.keys.filter { fleet[$0] == nil && $0 < today }
            .reduce(into: short) { $0[$1] = $0[$1] ?? "not read whole" }
        let out = days.map { d in
            var d = d
            if let f = fleet[d.date] ?? least[d.date].map({ max($0, d.codex) }) {
                (d.codex, d.codexShort) = (f, short[d.date])
            } else if d.date > first, d.date < today {
                d.codexShort = "only this Mac read"
            }
            return d
        }
        guard adding else { return out }
        let have = Set(days.map(\.date))
        let added = least.merging(fleet, uniquingKeysWith: { _, whole in whole })
            .filter { ($0.value > 0 || short[$0.key] != nil) && !have.contains($0.key) }
            .map { Day(date: $0.key, codex: $0.value, codexShort: short[$0.key]) }
        return (out + added).sorted { $0.date < $1.date }
    }

    /// Every day's spend, oldest first: the last 30 days' read, with the archive's 30-day readings before it and
    /// for any of those days the read has at 0.
    nonisolated static func history(_ days: [Day], archived: [String: (claude: Double, codex: Double)]) -> [Day] {
        (Set(archived.keys).union(days.map(\.date))).sorted().map { key in
            if let d = days.first(where: { $0.date == key }), d.total > 0 || archived[key] == nil { return d }
            let v = archived[key]!
            return Day(date: key, claude: v.claude, codex: v.codex)
        }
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

extension QuotasStore {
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
        /// Nil in a feed from before 2026-12-16, which leaves the leaderboard's ceiling out.
        var weeksSince: Date? = nil
        var unused: [String: UnusedDay]
        var pointsUsed14d: Points
        var burn: Burn?
        var burnSteps: [Burn.Step]
        var band: Band?
        /// Nil in a feed from before 2026-12-28, and the chart colors its bars as it did.
        var pastBand: [Band.Edges?]? = nil
        var pastLeft: [Runway.Point]
        var curves: [String: [UsagePoint]]
        /// Nil in a feed from before 2026-12-28.
        var hourly: QuotasHistory? = nil
    }

    /// `expected` and `pointsUsed14d`, which the store keeps as tuples.
    struct Bars: Codable, Equatable { var claude: Int; var others: Int }
    struct Points: Codable, Equatable { var claude: Double; var codex: Double }

    /// What reads and writes on this Mac (the timer, the samples behind the curves, cswap's log, the other Macs'
    /// logins, the alerts), a read in progress, and `version`, which each copy counts for its own redraws. `fleetClaude`
    /// and `fleetCodex` are already in the days the state carries. `devLedger` is your private money and never leaves this Mac.
    static let localOnly: Set<String> = {
        var names: Set<String> = ["refreshing", "spendLoading", "history", "timer", "alerts", "burnLog", "remote", "remoteReadAt", "farReadings", "version", "hourlyWork", "fillTried",
                                  "fleetClaude", "fleetCodex", "fleetCodexLeast", "fleetCodexShort",
                                  "codexbarDays", "codexbarHistory"]
        return names
    }()

    var state: State {
        State(claude: claude, others: others, days: days, spendHistory: spendHistory, updatedAt: updatedAt, readAt: readAt,
              spendUpdatedAt: spendUpdatedAt, spendFailed: spendFailed, problem: problem,
              expected: Bars(claude: expected.claude, others: expected.others), fleet: fleet, weeks: weeks, weeksSince: weeksSince, unused: unused,
              pointsUsed14d: Points(claude: pointsUsed14d.claude, codex: pointsUsed14d.codex), burn: burn, burnSteps: burnSteps,
              band: band, pastBand: pastBand, pastLeft: pastLeft, curves: curves, hourly: hourly)
    }

    /// Shows a reading taken elsewhere. It reads, records and alerts nothing. `version` moves when anything changed, so
    /// the charts that skip redraws draw it.
    func apply(_ s: State) {
        guard s != state else { return }
        claude = s.claude
        others = s.others
        // Another Mac's days are already merged with the transcripts' reading: shown as sent, until this Mac's own
        // Leverage reading next hands its days in.
        codexbarDays = s.days
        codexbarHistory = s.spendHistory
        fleetClaude = [:]
        fleetCodex = [:]
        fleetCodexLeast = [:]
        fleetCodexShort = [:]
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
        weeksSince = s.weeksSince
        unused = s.unused
        pointsUsed14d = (s.pointsUsed14d.claude, s.pointsUsed14d.codex)
        burn = s.burn
        burnSteps = s.burnSteps
        band = s.band
        pastBand = s.pastBand
        pastLeft = s.pastLeft
        curves = s.curves
        // A build of this Mac's own must not land over the reading it was handed.
        hourlyWork?.cancel()
        if hourly != s.hourly { hourly = s.hourly }
        version += 1
    }

}
