import Foundation

/// Turns the JSON that `cswap list --json`, `codexbar usage --json`, and
/// `codexbar cost --json` print into subs and days. Every field is optional:
/// a field the tools drop leaves a blank, not a failed refresh.
enum Parse {
    static func date(_ s: String?) -> Date? {
        guard var s else { return nil }
        // Python writes microseconds, which ISO8601DateFormatter rejects; drop the fraction.
        if let r = s.range(of: #"\.\d+"#, options: .regularExpression) { s.removeSubrange(r) }
        return iso.date(from: s)
    }
    nonisolated(unsafe) private static let iso = ISO8601DateFormatter()

    // MARK: cswap

    private struct CswapList: Decodable { var accounts: [Account] }
    private struct Account: Decodable {
        var number: Int
        var alias: String?
        var email: String?
        var active: Bool?
        var usage: Usage?
        var usageStatus: String?
        var usageAgeSeconds: Double?
        /// cswap's last good reading, kept when the account's login has expired.
        var lastGoodUsage: Usage?
        var lastGoodFetchedAt: String?
        var loginExpiresAt: String?
        var disabled: Bool?

        /// relogin's `signed_out`, so Fleet warns about every account relogin would log in. With the keychain `locked`,
        /// cswap says "no_credentials" for logins that are fine (one read over SSH, 2026-12-26).
        func signedOut(_ now: Date, locked: Bool) -> Bool {
            usageStatus == "relogin_required" || (usageStatus == "no_credentials" && !locked) || (date(loginExpiresAt).map { $0 <= now } ?? false)
        }
    }
    /// `scoped` holds the limits inside the week, such as Fable's: its use counts against the week and against its own limit.
    private struct Usage: Decodable { var fiveHour: Window?; var sevenDay: Window?; var scoped: [Window]? }
    private struct Window: Decodable { var pct: Double?; var resetsAt: String?; var expectedPct: Double?; var name: String? }

    static func claudeSubs(cswap data: Data, now: Date) throws -> [Sub] {
        let list = try JSONDecoder().decode(CswapList.self, from: data)
        let aliases = Set(list.accounts.compactMap(\.alias))
        // Two accounts can't share a name: history keeps one reading a name. The lower slot has the short one, so the
        // account that was there first keeps its history when the second comes in.
        var short: [String: Int] = [:]
        for a in list.accounts where a.alias == nil {
            if let n = a.email?.components(separatedBy: "@").first { short[n] = min(short[n] ?? a.number, a.number) }
        }
        let locked = list.accounts.contains { $0.usageStatus == "keychain_unavailable" }
        return list.accounts.map { a in
            // An account without an alias goes by its email's local part, else the whole email, else its slot:
            // the first that no account's alias already has (dev@example.org beside "dev", 2026-12-13).
            let fallback = a.email.flatMap { email -> String? in
                let first = email.components(separatedBy: "@").first ?? email
                if !aliases.contains(first), short[first] != a.number { return nil }
                return [first, email].first { !aliases.contains($0) }
            }
            var slot = "account \(a.number)"
            while aliases.contains(slot) { slot += "#" }
            // An account whose login expired has no current usage. Its last reading
            // still holds until that week resets: it can't be used in the meantime.
            let stale = a.usage == nil && a.lastGoodUsage != nil
            var week = a.usage?.sevenDay ?? a.lastGoodUsage?.sevenDay
            let session = a.usage?.fiveHour
            var fable = (a.usage ?? a.lastGoodUsage)?.scoped?.first { $0.name == "Fable" }
            if stale, let r = date(fable?.resetsAt), r <= now { fable = nil }
            if stale, let r = date(week?.resetsAt), r <= now { week = nil }
            let reset = date(week?.resetsAt)
            let out = a.signedOut(now, locked: locked)
            let read = a.usage != nil ? a.usageAgeSeconds.map { now.addingTimeInterval(-$0) } : date(a.lastGoodFetchedAt)
            return Sub(
                name: a.alias ?? fallback ?? slot,
                kind: .claude,
                active: a.active ?? false,
                weekUsed: week?.pct ?? 0,
                weekReset: reset,
                pace: week?.expectedPct ?? Sub.elapsedPace(reset: reset, now: now),
                sessionUsed: session?.pct,
                sessionReset: date(session?.resetsAt),
                fableUsed: fable?.pct,
                fableReset: date(fable?.resetsAt),
                needsLogin: out,
                lastGood: stale ? date(a.lastGoodFetchedAt) : nil,
                disabled: a.disabled,
                loginUnread: locked ? true : nil,
                slot: a.number,
                email: a.email,
                // cswap answers from its store while its fetches fail. It polls each account within about 11 minutes.
                readAt: out ? nil : read.flatMap { now.timeIntervalSince($0) > Sub.oldRead ? $0 : nil }
            )
        }
    }

    // MARK: codexbar usage

    private struct Provider: Decodable {
        var provider: String
        var error: ProviderError?
        var usage: ProviderUsage?
        var pace: [String: Pace]?
        var credits: Credits?
    }
    private struct ProviderError: Decodable { var message: String? }
    private struct ProviderUsage: Decodable {
        var primary: RateWindow?
        var secondary: RateWindow?
        var providerCost: Cost?
        var codexResetCredits: ResetCredits?
    }
    private struct RateWindow: Decodable { var usedPercent: Double?; var resetsAt: String?; var windowMinutes: Int? }
    private struct Pace: Decodable { var expectedUsedPercent: Double? }
    private struct Cost: Decodable { var used: Double?; var balance: Double?; var currencyCode: String?; var period: String? }
    private struct ResetCredits: Decodable { var availableCount: Int?; var credits: [ResetCredit]? }
    private struct ResetCredit: Decodable { var status: String?; var expires_at: String? }
    private struct Credits: Decodable { var remaining: Double? }

    private struct Service: Decodable { var provider: String; var enabled: Bool }

    /// The services `codexbar config providers --json` says are on; all three when it printed something else.
    static func servicesOn(_ data: Data) -> Set<Sub.Kind> {
        guard let all = try? JSONDecoder().decode([Service].self, from: data) else { return Set(Sub.Kind.allCases) }
        return Set(all.filter(\.enabled).compactMap { Sub.Kind(rawValue: $0.provider) })
    }

    /// One provider's sub from its `codexbar usage --json` output, named after its kind unless `name` says otherwise, as
    /// a second account of that kind needs.
    static func providerSub(_ data: Data, kind: Sub.Kind, name: String? = nil, now: Date) throws -> Sub? {
        let all = try JSONDecoder().decode([Provider].self, from: data)
        guard let p = all.first(where: { $0.provider == kind.rawValue }), p.error == nil, let u = p.usage else { return nil }
        // Every provider reports the weekly window as secondary; fall back to primary, except Claude's, its 5-hour session.
        let key = u.secondary != nil ? "secondary" : "primary"
        guard let w = u.secondary ?? (kind == .claude ? nil : u.primary) else { return nil }
        let reset = date(w.resetsAt)
        var sub = Sub(
            name: name ?? kind.rawValue,
            kind: kind,
            weekUsed: w.usedPercent ?? 0,
            weekReset: reset,
            pace: p.pace?[key]?.expectedUsedPercent ?? Sub.elapsedPace(reset: reset, now: now)
        )
        if kind == .claude, let session = u.primary {
            sub.active = true
            sub.sessionUsed = session.usedPercent
            sub.sessionReset = date(session.resetsAt)
        }
        if let rc = u.codexResetCredits, let n = rc.availableCount, n > 0 {
            let exp = rc.credits?.compactMap { $0.status == "available" ? date($0.expires_at) : nil }.min()
            (sub.fullResets, sub.resetExpires) = (n, exp)
        }
        if let remaining = p.credits?.remaining ?? u.providerCost?.balance, remaining > 0 {
            sub.extras.append("\(Format.short(remaining)) credits")
            sub.balance = remaining
        }
        if let cost = u.providerCost, cost.currencyCode == "USD", let amount = cost.used, amount > 0 {
            // CodexBar puts Devin's remaining extra-usage balance in `used`, under this period name.
            let isBalance = cost.period?.localizedCaseInsensitiveContains("balance") == true
            sub.extras.append("\(Format.money(amount)) extra usage \(isBalance ? "left" : "spent")")
            if isBalance { sub.balance = amount }
        }
        return sub
    }

    // MARK: codexbar cost

    private struct CostReport: Decodable { var provider: String; var daily: [CostDay]? }
    private struct CostDay: Decodable { var date: String; var totalCost: Double? }

    /// Spend per day, keyed by yyyy-MM-dd, for Claude and Codex.
    static func spend(_ data: Data) throws -> [String: (claude: Double, codex: Double)] {
        var out: [String: (claude: Double, codex: Double)] = [:]
        for report in try JSONDecoder().decode([CostReport].self, from: data) {
            for d in report.daily ?? [] {
                var v = out[d.date] ?? (0, 0)
                // Claude only: Codex's cost is this line's other branch.
                if report.provider == "claude" { v.claude += d.totalCost ?? 0 } else if report.provider == "codex" { v.codex += d.totalCost ?? 0 }
                out[d.date] = v
            }
        }
        return out
    }

    // MARK: CodexBar plan history

    private struct PlanHistory: Decodable { var accounts: [String: [Series]]? }
    private struct Series: Decodable { var name: String?; var entries: [Entry]? }
    private struct Entry: Decodable { var capturedAt: String?; var resetsAt: String?; var usedPercent: Double? }

    /// Every weekly series in CodexBar's history file, one per account key,
    /// each sample carrying its window's reset. Decoding takes a while, so callers keep the result.
    static func weeklySeries(_ data: Data) -> [[Need.Sample]] {
        guard let h = try? JSONDecoder().decode(PlanHistory.self, from: data) else { return [] }
        return (h.accounts ?? [:]).values.flatMap { $0 }.filter { $0.name == "weekly" }.map { series in
            (series.entries ?? []).compactMap { e -> Need.Sample? in
                guard let at = date(e.capturedAt), let r = date(e.resetsAt), let used = e.usedPercent else { return nil }
                return Need.Sample(reset: r, point: UsagePoint(at: at, used: used))
            }
        }
    }

    /// The samples for the window that resets at `reset`. CodexBar keys accounts
    /// by an opaque hash, so the window is matched by its reset time, from the
    /// series with the most samples in it.
    static func weeklyHistory(_ series: [[Need.Sample]], reset: Date) -> [UsagePoint] {
        var best: [UsagePoint] = []
        for samples in series {
            let points = samples.filter { Need.sameWindow($0.reset, reset) && $0.point.at > reset.addingTimeInterval(-Sub.week) }.map(\.point)
            if points.count > best.count { best = points }
        }
        return best.sorted { $0.at < $1.at }
    }

    static func weeklyHistory(_ data: Data, reset: Date) -> [UsagePoint] {
        weeklyHistory(weeklySeries(data), reset: reset)
    }
}

enum Format {
    /// "+22%", "−8%" (a true minus) or "0%": a distance from a target of 0.
    static func signed(_ percent: Int) -> String {
        percent > 0 ? "+\(percent)%" : percent < 0 ? "\u{2212}\(-percent)%" : "0%"
    }
    /// A multiple of a target as its distance from it: 1.7 is "+70%", 0.6 is "−40%".
    static func vsTarget(_ ratio: Double) -> String { signed(percentOver(ratio)) }
    /// A ratio's distance from 1 in whole percent, clamped so a wild reading can't trap Int(): -100 to +99,900.
    static func percentOver(_ ratio: Double) -> Int {
        guard ratio.isFinite else { return ratio > 0 ? 99_900 : -100 }
        return Int(((min(max(ratio, 0), 1000) - 1) * 100).rounded())
    }
    /// `vsTarget` with which side of the pace it's on: "+70% over pace", "−40% under pace", "on pace".
    static func vsPace(_ ratio: Double) -> String {
        let p = percentOver(ratio)
        return p == 0 ? "on pace" : signed(p) + (p > 0 ? " over pace" : " under pace")
    }
    /// How every reading writes a number from 1,000 up: "1.5k", "14.8k", "40k", "398k", "1.2M". One decimal under 100 of
    /// a unit, none when it's zero. Nil under 1,000, where each reading picks its own decimals.
    static func thousands(_ v: Double) -> String? {
        let a = abs(v)
        guard a.isFinite, a >= 999.5 else { return nil }
        // Each cutoff is where the smaller unit would round up to 1000.
        let (unit, name) = a < 999_500 ? (1e3, "k") : a < 999_500_000 ? (1e6, "M") : (1e9, "B")
        let n = v / unit
        let text = String(format: abs(n) < 99.95 ? "%.1f" : "%.0f", n)
        return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + name
    }
    /// "842", "5.1k": a whole count, half rounded up (`%.0f` alone would write 0.5 as 0), or `thousands`.
    static func short(_ v: Double) -> String { thousands(v) ?? String(format: "%.0f", v.rounded()) }
    static func short(_ n: Int) -> String { short(Double(n)) }
    /// "$616", "$14.8k", "$40k".
    static func money(_ v: Double) -> String { "$" + short(v) }
    /// "17,785": every digit, for a hover that backs up a short number.
    static func count(_ v: Double) -> String { Int(v.rounded()).formatted() }

    static func time(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.component(.minute, from: d) == 0 ? "ha" : "h:mma"
        f.amSymbol = "am"; f.pmSymbol = "pm"
        return f.string(from: d)
    }
    /// "11a" or "7:59p": `time` without the "m", for a label short on width.
    static func brief(_ d: Date) -> String { String(time(d).dropLast()) }
    /// "10pm" later today, "tmrw 2pm" tomorrow, else "Wed 8:59pm".
    static func when(_ d: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDate(d, inSameDayAs: now) { return time(d) }
        if let next = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(d, inSameDayAs: next) { return "tmrw " + time(d) }
        return weekday(d) + " " + time(d)
    }
    static func weekday(_ d: Date) -> String { d.formatted(.dateTime.weekday(.abbreviated)) }
    static func day(_ d: Date) -> String { d.formatted(.dateTime.month(.abbreviated).day()) }
    /// "45m", "5h", "60h" or "4d": minutes up to 90, then hours up to 72, since "2d" could mean
    /// 49 hours or 71.
    static func span(hours h: Double) -> String {
        let m = Int((h * 60).rounded())
        if m <= 90 { return "\(max(0, m))m" }
        return h < 72.5 ? "\(Int(h.rounded()))h" : "\(Int((h / 24).rounded()))d"
    }
    /// Minutes as one number of hours: tenths to "9.9h", then "14h", never hours and minutes.
    static func hours(_ minutes: Double, _ rule: FloatingPointRoundingRule = .down) -> String {
        let tenths = (minutes / 6).rounded(rule)
        return tenths < 100 ? String(format: "%gh", tenths / 10) : "\(Int((minutes / 60).rounded(rule)))h"
    }
    /// "just now", "5m ago", "3h ago", "4d ago", "5mo ago". A past time is always this, and never a clock time or a date
    ///, except in a push, which is read later than it's written, and on a chart's axis. The phone
    /// has the same steps in `Ago`. From 91 minutes it's 2h, as `span` has it: 1h would look younger than the 90m before it.
    static func ago(_ d: Date, now: Date = .now) -> String { now.timeIntervalSince(d) < 60 ? "just now" : age(d, now: now) + " ago" }
    static func ago(_ ts: Double, now: Date = .now) -> String { ago(Date(timeIntervalSince1970: ts), now: now) }
    /// `ago` without the "ago", for "armed for 3h".
    static func age(_ d: Date, now: Date = .now) -> String {
        let m = Int(min(max(0, now.timeIntervalSince(d)), 1e10) / 60)
        if m <= 90 { return "\(m)m" }
        if m < 72 * 60 { return "\(max(2, m / 60))h" }
        return m < 60 * 1440 ? "\(m / 1440)d" : "\(m / 43_200)mo"
    }
    static func age(_ ts: Double, now: Date = .now) -> String { age(Date(timeIntervalSince1970: ts), now: now) }
    /// "in 3h", or "now" once it has come.
    static func within(_ d: Date, now: Date = .now) -> String { d > now ? "in " + until(d, now: now) : "now" }
    static func until(_ d: Date, now: Date = .now) -> String { span(hours: d.timeIntervalSince(now) / 3600) }
}
