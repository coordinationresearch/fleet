import Foundation

/// One paid usage pool: a Claude account, Codex, or Devin.
struct Sub: Identifiable, Equatable, Sendable, Codable {
    enum Kind: String, Sendable, CaseIterable, Codable, CodingKeyRepresentable { case claude, codex, devin }

    var id: String { "\(kind.rawValue):\(name)" }
    var name: String
    var kind: Kind
    var active = false
    /// Weekly points used in the last hour, from cswap's log; nil when none. Sessions keep the account they
    /// started on after cswap switches, and cloud lanes and `cswap run` pick their own, so several burn at once.
    var lastHour: Double?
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
    /// Short lines shown under the row: credits, reset credits, extra usage.
    var extras: [String] = []
    /// cswap can't read this account until it's logged in again.
    var needsLogin = false
    /// Codex credits or Devin's extra-usage dollars left, recorded so Fleet can show what was spent.
    var balance: Double?
    /// The sub with its balance at zero when this read had none. CodexBar leaves Codex's credits and
    /// Devin's extra usage out of its output once they reach zero, so a sub that had one would lose
    /// the line, and the last drop would never count as spent.
    func withEmptyBalance() -> Sub {
        guard balance == nil else { return self }
        var s = self
        s.balance = 0
        s.extras.append(kind == .devin ? "\(Format.money(0)) extra usage left" : "0 credits")
        return s
    }
    /// The name as shown: capitalized, and all capitals for a short one, such as an acronym.
    /// `name` stays as cswap and the history key it.
    var label: String {
        if let spelled = Self.spellings[name] { return spelled }
        return name.count <= 3 ? name.uppercased() : name.prefix(1).uppercased() + name.dropFirst()
    }
    /// Names cswap lowercases that are written another way.
    static let spellings = ["openai": "OpenAI"]
    /// Other Macs where this account's login is dead, or that don't have it at all.
    var loginExpiredOn: [String] = []
    var missingOn: [String] = []
    /// cswap's slot number and email, for logging the account back in.
    var slot: Int?
    var email: String?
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
    var total: Double { claude + codex }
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
