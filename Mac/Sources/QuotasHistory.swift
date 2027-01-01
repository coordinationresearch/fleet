import Foundation

/// Every hour Fleet has kept of the accounts' weekly limits: what was left, how many accounts there were, what was used,
/// and what moved the line besides use. The Runway scrolls back through it and the Quotas history window draws all of it
///. It holds no account's name but Codex's row labels, so the phone's copy says nothing more.
///
/// Points are as read. An offer makes one go further (Offer), so `worth` draws them at what they buy: a point left while
/// a point costs half counts two.
struct QuotasHistory: Codable, Equatable, Sendable {
    /// Why the line moved by itself.
    struct Event: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            /// An account's week ended; `points` expired unused.
            case weekly
            /// A free reset gave back `points` before the week ended.
            case free
            /// The week restarted ahead of its time for a reason the readings don't hold; `points` came back.
            case early
            /// A new account's first reading.
            case added
        }
        var at: Date
        var kind: Kind
        var points: Double
    }

    /// One Codex login's week.
    struct Codex: Codable, Equatable, Sendable {
        var name: String
        var left: [Double?]
        /// When its week restarted ahead of its time.
        var early: [Date]
    }

    struct Balance: Codable, Equatable, Sendable { var at: Date; var left: Double }

    /// Hours since 1970 of the first column. Column `i` is the hour from `start + i`, read at its end.
    var start: Int
    /// Claude points left, nil where no reading came within the hour before, so a gap shows as one.
    var left: [Double?]
    /// Claude accounts then, nil where `left` is.
    var accounts: [Int?]
    /// Claude points used in each hour. Over a gap the use is spread evenly, so a day's sum holds.
    var used: [Double]
    var events: [Event]
    var codex: [Codex]
    /// Codex's credit balance each time it changed.
    var balance: [Balance]
    /// Claude API credits used a day, by local day. Nil from a copy of Fleet that reads none.
    var api: [String: Double]?

    var count: Int { left.count }
    /// When column `i` was read: its hour's end.
    func date(_ i: Int) -> Date { Date(timeIntervalSince1970: Double(start + i + 1) * 3600) }
    /// The column holding `t`, whatever the bounds.
    func column(_ t: Date) -> Int { Int((t.timeIntervalSince1970 / 3600).rounded(.up)) - 1 - start }
    var from: Date { Date(timeIntervalSince1970: Double(start) * 3600) }

    /// The pace over columns `r` against what the accounts then sustain, 1 being the whole week used evenly.
    func pace(over r: Range<Int>) -> Double? {
        let r = r.clamped(to: 0..<count), known = r.filter { accounts[$0] != nil }
        guard !known.isEmpty else { return nil }
        let sustained = known.reduce(0.0) { $0 + Double(accounts[$1] ?? 0) * 100 / Double(Runway.hours) }
        return sustained > 0 ? known.reduce(0.0) { $0 + used[$1] } / sustained : nil
    }
    /// Column `i`'s, over the hour each side too, as the Runway's last week is.
    func pace(_ i: Int) -> Double? { pace(over: i - 1..<i + 2) }

    /// Points at what they buy: the cost is the hour's own, read inside it so an offer's edge falls on its hour.
    static func worth(_ points: Double, at t: Date) -> Double { points / Offer.cost(t.addingTimeInterval(-1)) }

    /// The most recent `days` alone, for a feed.
    func suffix(days: Int) -> QuotasHistory {
        let cut = count - days * 24
        guard cut > 0 else { return self }
        var h = self
        h.start += cut
        h.left.removeFirst(cut)
        h.accounts.removeFirst(cut)
        h.used.removeFirst(cut)
        let from = h.from
        h.events.removeAll { $0.at < from }
        for i in h.codex.indices {
            h.codex[i].left.removeFirst(min(cut, h.codex[i].left.count))
            h.codex[i].early.removeAll { $0 < from }
        }
        // The last change before the cut still holds after it.
        let before = h.balance.last { $0.at < h.from }
        h.balance = (before.map { [Balance(at: h.from, left: $0.left)] } ?? []) + h.balance.filter { $0.at >= h.from }
        h.api = h.api.map { api in let first = Archive.dayName(h.from); return api.filter { $0.key >= first } }
        return h
    }
}

extension QuotasHistory {
    /// How long a reading stands for the hours after it.
    static let fresh: TimeInterval = 3600
    /// An account missing from this much of the readings is gone, not unread, unless it's back within `back`: another Mac,
    /// whose readings fill this one's gaps, can miss one for a while.
    static let gone: TimeInterval = 3 * 3600
    static let back: TimeInterval = 24 * 3600
    /// A fall this small that isn't a reset is a reading that came late, and the next one climbs back over it.
    static let dip = 15.0

    private struct Step { var at: Date; var used: Double; var reset: Date? }

    /// The history in `readings`, with `fill`'s where they have a gap: this Mac sleeps at night, and another's Fleet read
    /// the same accounts meanwhile. Nil with no Claude or Codex reading at all.
    static func build(_ readings: [HistoryStore.Reading], fill: [HistoryStore.Reading] = [], balances: [Balance] = [], codexNames: [String: String] = [:],
                      api: [String: Double]? = nil, now: Date) -> QuotasHistory? {
        let all = merged(readings, fill: fill).filter { $0.at <= now }
        let claude = all.filter { $0.used.keys.contains { $0.hasPrefix("claude:") } }
        let codex = all.filter { $0.used.keys.contains { $0.hasPrefix("codex:") } }
        guard let first = [claude.first?.at, codex.first?.at].compactMap({ $0 }).min(), let last = all.last?.at else { return nil }
        let start = Int(first.timeIntervalSince1970 / 3600)
        // The hour still running is read as far as it has come.
        let n = Int(last.timeIntervalSince1970 / 3600) - start + 1
        var h = QuotasHistory(start: start, left: Array(repeating: nil, count: n), accounts: Array(repeating: nil, count: n),
                              used: Array(repeating: 0, count: n), events: [], codex: [], balance: steps(balances), api: api)
        let accounts = Self.accounts(claude, prefix: "claude:")
        var weeks: [[Step]] = []
        for (_, steps) in accounts {
            if let at = steps.first?.at, at.timeIntervalSince(first) > 24 * 3600 { h.events.append(Event(at: at, kind: .added, points: 100)) }
            let (own, resets) = read(steps) { from, to, points in h.spread(points, from: from, to: to) }
            h.events += resets
            weeks.append(own)
        }
        h.events.sort { ($0.at, $0.kind.rawValue) < ($1.at, $1.kind.rawValue) }
        let sampled = claude.map(\.at)
        h.fillLeft(weeks, sampled: sampled, last: last)
        for (id, steps) in Self.accounts(codex, prefix: "codex:") {
            let (own, resets) = read(steps) { _, _, _ in }
            let early = resets.filter { $0.kind != .weekly }.map(\.at)
            let left = h.lefts(own, last: last)
            h.codex.append(Codex(name: codexNames[id] ?? String(id.dropFirst("codex:".count)), left: left, early: early))
        }
        // The login read longest leads: it's the one the lane fills.
        h.codex.sort { ($1.left.compactMap(\.self).count, $0.name) < ($0.left.compactMap(\.self).count, $1.name) }
        return h
    }

    /// `own` with `fill`'s readings inside its gaps alone: two Macs' readings are minutes out of order, and mixed together
    /// a late one would look like a fall.
    static func merged(_ own: [HistoryStore.Reading], fill: [HistoryStore.Reading]) -> [HistoryStore.Reading] {
        let own = own.sorted { $0.at < $1.at }
        guard !fill.isEmpty else { return own }
        let gaps = Self.gaps(own.map(\.at))
        var out = own, i = 0
        for r in fill.sorted(by: { $0.at < $1.at }) {
            while i < gaps.count, gaps[i].end <= r.at { i += 1 }
            guard i < gaps.count else { break }
            // Clear of both ends by a reading's own spacing.
            if r.at > gaps[i].start.addingTimeInterval(300), r.at < gaps[i].end.addingTimeInterval(-300) { out.append(r) }
        }
        return out.sorted { $0.at < $1.at }
    }

    /// The gaps to ask a Mac about that last `answered` then: those since two days before it, or all of them.
    static func wanted(_ gaps: [DateInterval], answered: Date?) -> [DateInterval] {
        guard let answered else { return gaps }
        return gaps.filter { $0.end > answered.addingTimeInterval(-2 * 86_400) }
    }

    /// The spans over an hour with no reading, oldest first.
    static func gaps(_ times: [Date]) -> [DateInterval] {
        zip(times, times.dropFirst()).filter { $1.timeIntervalSince($0) > fresh }.map { DateInterval(start: $0, end: $1) }
    }

    /// Each account's readings, by its latest id. An id is the login's name, which its owner changes and uses again, so
    /// it's only a hint: when in the week an account resets is what says whose a reading is.
    private static func accounts(_ readings: [HistoryStore.Reading], prefix: String) -> [(String, [Step])] {
        var out: [(id: String, steps: [Step], reset: Date?)] = [], named: [String: Int] = [:]
        for r in readings {
            var here = Set<Int>()
            var ids = r.used.keys.filter { $0.hasPrefix(prefix) }.sorted()
            // Listed with a reading too old to record: there, so nobody else's new name.
            let unread = Set(r.resets.keys.filter { r.used[$0] == nil }.compactMap { named[$0] })
            func step(_ id: String) -> Step { Step(at: r.at, used: r.used[id] ?? 0, reset: r.resets[id]) }
            func last(_ k: Int) -> Step { out[k].steps[out[k].steps.count - 1] }
            func same(_ k: Int, _ s: Step) -> Bool {
                guard let a = out[k].reset, let b = s.reset else { return false }
                return HistoryStore.near(HistoryStore.inWeek(a), HistoryStore.inWeek(b))
            }
            // An idle Codex week slides with the clock, so its reset time says nothing about whose it is.
            func tells(_ s: Step) -> Bool { s.reset.map { $0 <= s.at.addingTimeInterval(Sub.week - 3600) } ?? false }
            func match(_ find: (String, Step) -> Int?) {
                ids.removeAll { id in
                    let s = step(id)
                    guard let k = find(id, s), here.insert(k).inserted else { return false }
                    named[id] = k
                    out[k].id = id
                    out[k].steps.append(s)
                    out[k].reset = s.reset ?? out[k].reset
                    return true
                }
            }
            match { id, s in named[id].flatMap { same($0, s) ? $0 : nil } }
            // Its own name: no reset time to compare, or a week that began since its last reading.
            match { id, s in
                guard let k = named[id] else { return nil }
                guard let b = s.reset, out[k].reset != nil else { return k }
                return out[k].id == id && b >= last(k).at.addingTimeInterval(Sub.week - 7200) ? k : nil
            }
            // Renamed or swapped. Last, so two idle logins under their own names never cross.
            match { _, s in
                guard tells(s) else { return nil }
                return out.indices.filter { !here.contains($0) && !unread.contains($0) && same($0, s) }.max { last($0).at < last($1).at }
            }
            for id in ids {
                let s = step(id)
                // A second name with no reset time can't say whose it is.
                if s.reset == nil, let k = named[id], here.contains(k) { continue }
                // One account listed under two names.
                if tells(s), let k = here.first(where: { same($0, s) && abs(last($0).used - s.used) <= 1 }) { named[id] = k; continue }
                here.insert(out.count)
                named[id] = out.count
                out.append((id, [s], s.reset))
            }
        }
        return out.sorted { $0.id < $1.id }.map { ($0.id, $0.steps) }
    }

    private static func steps(_ balances: [Balance]) -> [Balance] {
        var out: [Balance] = []
        for b in balances.sorted(by: { $0.at < $1.at }) where out.last.map({ abs($0.left - b.left) >= 1 }) ?? true { out.append(b) }
        return out
    }

    /// One account's readings, each under the week it belongs to, and its resets, telling `use` what it used between
    /// which readings. A reset can show in the use before it does in the reset time, and a late reading can still hold
    /// the old week.
    private static func read(_ steps: [Step], use: (Date, Date, Double) -> Void) -> (steps: [Step], events: [Event]) {
        guard var prev = steps.first else { return ([], []) }
        var out = [prev], events: [Event] = [], most = prev.used
        // A reset already counted, whose time readings may still carry.
        var stale: Date?
        for i in steps.indices.dropFirst() {
            var s = steps[i]
            if let r = s.reset, let p = prev.reset, r < p.addingTimeInterval(-7200) {
                // An older week's reading is late, unless the new week has shown only in its use so far.
                guard let old = stale, abs(r.timeIntervalSince(old)) <= 7200 else { continue }
                s.reset = p
            } else if s.reset == nil {
                s.reset = prev.reset
            } else {
                stale = nil
            }
            let due = prev.reset.map { s.at >= $0.addingTimeInterval(-120) } ?? false
            let moved = prev.reset.flatMap { p in s.reset.map { $0 > p.addingTimeInterval(7200) } } ?? false
            let low = s.used <= 8
            let fell = (s.used <= most - dip && (low || due || holds(steps, i, under: most - 1))) || (due && low && s.used < most - 1)
            // A week that ended between two readings counts however far the new one has been used since.
            if moved ? due || most > 1 : fell {
                if due, let at = prev.reset {
                    events.append(Event(at: at, kind: .weekly, points: max(0, 100 - most)))
                    if !moved { stale = at; s.reset = at.addingTimeInterval(Sub.week) }
                } else {
                    events.append(Event(at: s.at, kind: moved ? .early : .free, points: most))
                }
                use(s.at, s.at, s.used)
                most = s.used
            } else if s.used > most {
                use(prev.at, s.at, s.used - most)
                most = s.used
            }
            prev = s
            out.append(s)
        }
        return (out, events)
    }

    /// Whether the fall at `i` lasted: a Mac that wakes can give a reading from before it slept, and the next ones climb
    /// back. The hour after it says which, so until then it's no reset.
    private static func holds(_ steps: [Step], _ i: Int, under level: Double) -> Bool {
        let hour = steps[i].at.addingTimeInterval(3600), after = steps[(i + 1)...]
        guard let last = after.last, last.at >= hour, let next = after.first else { return false }
        return next.used < level && !after.prefix { $0.at <= hour }.contains { $0.used >= level }
    }

    /// Adds points used between two readings to their hours, evenly over the time between.
    private mutating func spread(_ points: Double, from: Date, to: Date) {
        guard points > 0 else { return }
        let a = from.timeIntervalSince1970 / 3600 - Double(start), b = to.timeIntervalSince1970 / 3600 - Double(start)
        guard b > a else { used[min(count - 1, max(0, Int(b)))] += points; return }
        var x = a
        while x < b {
            let end = min(b, x.rounded(.down) + 1), i = Int(x)
            if used.indices.contains(i) { used[i] += points * (end - x) / (b - a) }
            x = end
        }
    }

    private mutating func fillLeft(_ read: [[Step]], sampled: [Date], last: Date) {
        var at = Array(repeating: -1, count: read.count), s = -1
        for i in 0..<count {
            let t = min(date(i), last)
            while s + 1 < sampled.count, sampled[s + 1] <= t { s += 1 }
            guard s >= 0, t.timeIntervalSince(sampled[s]) <= Self.fresh else { continue }
            var sum = 0.0, n = 0
            for (k, steps) in read.enumerated() {
                while at[k] + 1 < steps.count, steps[at[k] + 1].at <= t { at[k] += 1 }
                guard at[k] >= 0 else { continue }
                let since = steps[at[k]].at
                guard sampled[s].timeIntervalSince(since) <= Self.gone
                    || at[k] + 1 < steps.count && steps[at[k] + 1].at.timeIntervalSince(since) <= Self.back else { continue }
                n += 1
                sum += Self.left(steps[at[k]], at: t)
            }
            guard n > 0 else { continue }
            left[i] = (sum * 10).rounded() / 10
            accounts[i] = n
        }
    }

    private func lefts(_ steps: [Step], last: Date) -> [Double?] {
        var k = -1
        return (0..<count).map { i in
            let t = min(date(i), last)
            while k + 1 < steps.count, steps[k + 1].at <= t { k += 1 }
            guard k >= 0, t.timeIntervalSince(steps[k].at) <= Self.fresh else { return nil }
            return Self.left(steps[k], at: t)
        }
    }

    /// A week whose reset has passed since its reading is full.
    private static func left(_ s: Step, at t: Date) -> Double { s.reset.map { $0 <= t } == true ? 100 : max(0, 100 - s.used) }
}

/// What a day's dollars went to, best use first.
struct WentTo: Codable, Equatable, Sendable {
    /// By local day, then part. Nil for a day the ledger doesn't hold whole.
    var days: [String: [String: Double]?]? = nil
    var why: [String: String]? = nil
    /// Days some of Codex isn't read for, whose dollars are at least these.
    var short: [String]? = nil
    var error: String? = nil

    func day(_ key: String) -> [String: Double]? { days?[key] ?? nil }
}
