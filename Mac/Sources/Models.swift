import Foundation

/// One paid usage pool: a Claude account, Codex, or Devin.
struct Sub: Identifiable, Equatable, Sendable, Codable {
    enum Kind: String, Sendable, CaseIterable, Codable, CodingKeyRepresentable { case claude, codex, devin }

    var id: String { "\(kind.rawValue):\(name)" }
    var name: String
    var kind: Kind
    var active = false
    /// Whether this Mac's next new sessions start here (NewSessions); nil while that's unknown.
    var takesNew: Bool?
    /// Weekly points used in the last 2 hours, from cswap's log, or Fleet's own readings for Codex and Devin
    /// (`HistoryStore.used`); nil when none. Sessions keep the account they
    /// started on after cswap switches, and cloud lanes and `cswap run` pick their own, so several burn at once.
    var used2h: Double?
    /// Points an hour over the last 20 minutes. cswap reads whole percents, so it moves in steps of 3. Nil when none.
    var rateNow: Double?
    /// Whether an offer's free weekly reset is still unused here, nil when none is on (Offer).
    var freeReset: Bool?
    /// Percent of the weekly limit used, 0...100.
    var weekUsed: Double
    var weekReset: Date?
    /// Percent the weekly limit would be at if usage were spread evenly over the window.
    var pace: Double?
    var sessionUsed: Double?
    var sessionReset: Date?
    /// Percent of the account's Fable limit used, a limit inside the week: Fable's use counts against both.
    var fableUsed: Double?
    var fableReset: Date?
    /// Short lines shown under the row: credits, extra usage. Nothing in one counts from now: a reading can stay on screen
    /// for hours after a failed refresh, so what does is a date below, and `lines` says how far off it is.
    var extras: [String] = []
    /// Codex's full resets to spend, and when the first of them expires. Optional, as is the next, since an older feed has neither.
    var fullResets: Int?
    var resetExpires: Date?
    /// When there's an hour of balance readings to say what was spent, while there isn't yet.
    var spendShows: Date?
    /// cswap can't read this account until it's logged in again.
    var needsLogin = false
    /// When the numbers here were read, for a login that's out: cswap keeps the last reading that worked.
    var lastGood: Date?
    /// Turned off in cswap on purpose here: no warning, alert or login is about it. Optional, as an older feed has neither.
    var disabled: Bool?
    /// cswap couldn't open the keychain, so whether logins are out is unknown this time.
    var loginUnread: Bool?
    /// Codex credits or Devin's extra-usage dollars left, recorded so Fleet can show what was spent.
    var balance: Double?
    /// The lines under the row as they read at `now`.
    func lines(now: Date = .now) -> [String] {
        let resets = fullResets.map { n in
            "\(n) full reset\(n == 1 ? "" : "s")" + (resetExpires.map { $0 > now ? " · expires \(Format.within($0, now: now))" : " · expired" } ?? "")
        }
        let spend = spendShows.flatMap { $0 > now ? "spend shows \(Format.within($0, now: now))" : nil }
        return [resets].compactMap { $0 } + extras + [spend].compactMap { $0 }
    }
    /// The sub with its balance at zero when this read had none. CodexBar leaves Codex's credits and
    /// Devin's extra usage out of its output once they reach zero, so a sub that had one would lose
    /// the line, and the last drop would never count as spent.
    func withEmptyBalance() -> Sub {
        guard balance == nil else { return self }
        var s = self
        s.balance = 0
        s.extras.append(emptyBalanceLine)
        return s
    }
    /// The line a balance at zero shows, which `QuotasStore.spendLine` drops once nothing was spent in 7 days.
    var emptyBalanceLine: String { kind == .devin ? "\(Format.money(0)) extra usage left" : "0 credits" }
    /// The name as shown: capitalized, and all capitals for a short one, such as an acronym. A dashed name is who,
    /// then where: "dev-xy" shows as "Dev XY", the first word a name and only the rest read as acronyms.
    /// `name` stays as cswap and the history key it.
    var label: String {
        return name.split(separator: "-").enumerated().map { i, word in
            let w = String(word)
            if i > 0, let short = Self.shortened[w] { return short }
            if let spelled = Self.spellings[w] { return spelled }
            let acronym = w.count <= 3 && (i > 0 || !name.contains("-"))
            return acronym ? w.uppercased() : w.prefix(1).uppercased() + w.dropFirst()
        }.joined(separator: " ")
    }
    /// Names cswap lowercases that are written another way.
    static let spellings = ["openai": "OpenAI"]
    static let shortened: [String: String] = [:]
    /// Other Macs where this account's login is dead, or that don't have it at all.
    var loginExpiredOn: [String] = []
    var missingOn: [String] = []
    /// The same with when each began and how relogin's last try went (LoginWatch). Nil when none is out, or from an older feed.
    var loginTroubles: [LoginTrouble]?
    /// cswap's slot number and email, for logging the account back in.
    var slot: Int?
    var email: String?
    /// When this sub's own read last answered, for a sub read apart from the rest of its kind, such as a second Codex
    /// account, or a Claude account whose reading cswap hasn't renewed for 15 minutes: a failed read keeps its last
    /// reading, so this says how old that is. Nil for the others, which `QuotasStore.readAt` dates by kind.
    var readAt: Date?
    static let oldRead: TimeInterval = 15 * 60
    /// The oldest last good read among `subs`, or nil when there are none: a sub's own `readAt`, else its kind's.
    static func oldestRead(_ subs: [Sub], readAt: [Kind: Date]) -> Date? {
        subs.map { $0.readAt ?? readAt[$0.kind] ?? .distantPast }.min()
    }
    /// No weekly window yet: it starts with the account's first message.
    var unstarted: Bool { weekReset == nil && weekUsed <= 0 && !needsLogin }
    /// The service's own usage page, which a click on the row opens. claude.ai shows the account the browser is signed in as.
    var dashboard: URL {
        switch kind {
        case .claude: URL(string: "https://claude.ai/settings/usage")!
        case .codex: URL(string: "https://chatgpt.com/codex/cloud/settings/analytics#usage")!
        case .devin: URL(string: "https://app.devin.ai/settings/usage")!
        }
    }

    var isFull: Bool { weekUsed >= 98 }
    var left: Double { max(0, 100 - weekUsed) }

    enum Status: Sendable { case open, ahead, full }
    var status: Status {
        if isFull { return .full }
        if let pace, weekUsed > pace + 5 { return .ahead }
        return .open
    }

    /// Open subs first, the one whose capacity expires soonest on top, since
    /// that's the one to use next. Full subs follow in the order they come back.
    static func ordered(_ subs: [Sub]) -> [Sub] {
        subs.sorted { a, b in
            if a.isFull != b.isFull { return !a.isFull }
            return (a.weekReset ?? .distantFuture, a.name) < (b.weekReset ?? .distantFuture, b.name)
        }
    }

    var windowStart: Date? { weekReset.map { $0.addingTimeInterval(-Sub.week) } }
    static let week: TimeInterval = 7 * 24 * 3600

    /// Elapsed share of the weekly window, as a percent.
    static func elapsedPace(reset: Date?, now: Date) -> Double? {
        guard let reset else { return nil }
        let elapsed = 1 - reset.timeIntervalSince(now) / week
        return min(100, max(0, elapsed * 100))
    }
}

/// API-equivalent spend on one calendar day. Sessions per day are Pipeline's since 2026-11-25.
struct Day: Identifiable, Equatable, Sendable, Codable {
    var id: String { date }
    var date: String           // yyyy-MM-dd, local
    var claude: Double = 0
    var codex: Double = 0
    /// Why `codex` is less than that day's Codex cost: models with no price, or threads the ledger didn't read. Nil when
    /// nothing is known to be left out.
    var codexShort: String? = nil
    var total: Double { claude + codex }

    /// "$60", "$60+" when some of Codex is left out, "–" when that leaves nothing.
    static func money(_ usd: Double, short: Bool) -> String { short && usd <= 0 ? "–" : Format.money(usd) + (short ? "+" : "") }
    static func short(_ days: some Sequence<Day>) -> Bool { days.contains { $0.codexShort != nil } }
}

/// The Claude subs taken together. With n subs the target is n full weekly
/// limits a week, which is n × 100 / 7 points a day: one full limit a day for seven.
struct Fleet: Equatable, Sendable, Codable {
    var subs: [Sub]
    /// Points used per day, averaged over the last 7 days.
    var burnPerDay: Double = 0
    /// Points used in the last 24 hours.
    var lastDay: Double = 0

    var used: Double { subs.reduce(0) { $0 + $1.weekUsed } }
    var capacity: Double { Double(subs.count) * 100 }
    var targetPerDay: Double { capacity / 7 }
    /// The last 24 hours against the target: 1.6× means using 160 a day where 7 subs give 100.
    var ratio: Double { targetPerDay > 0 ? lastDay / targetPerDay : 0 }
    var open: [Sub] { subs.filter { !$0.isFull } }
    /// Percent of this week's capacity still left across the subs.
    var percentLeft: Int { capacity > 0 ? Int((subs.reduce(0) { $0 + $1.left } / capacity * 100).rounded()) : 0 }
    /// How far the week's spending runs past even pace, the pace ticks on the bars, as a percent of the subs' week:
    /// +22 means 22% more spent than spreading each sub evenly over its window would have, -8 that 8% less. The menu
    /// bar's and the header's first number, so it reads against a target of 0. Nil until a readable sub has a pace.
    var overPace: Int? {
        let paced = subs.filter { $0.pace != nil && !$0.needsLogin }
        guard !paced.isEmpty else { return nil }
        let over = paced.reduce(0) { $0 + $1.weekUsed - ($1.pace ?? 0) } / Double(paced.count)
        // A provider's pace outside 0...100 would trap Int(); no real distance passes ±100.
        guard over.isFinite else { return nil }
        return Int(min(max(over, -100), 100).rounded())
    }
    /// Where `overPace` sits, in the band's words: more than 5% past even pace runs dry early, more than 5% short of it
    /// leaves points to expire.
    static func zone(overPace: Int) -> Band.Zone { overPace > 5 ? .over : overPace < -5 ? .under : .inside }
    var burnPerHour: Double { burnPerDay / 24 }
    /// Subs it would take to cover the last 24 hours' usage every day: one sub gives 100/7 points a day.
    var subsNeeded: Double { lastDay / (100 / 7) }
    var onPace: Bool { (0.9...1.1).contains(ratio) }
    var paceLabel: String { onPace ? "On pace" : ratio > 1 ? "Above pace" : "Below pace" }
}

/// A point on a sub's weekly curve.
struct UsagePoint: Equatable, Sendable, Codable {
    var at: Date
    var used: Double
}
