import Foundation

/// The phone's reading of Fleet: what a copy of the four items on an iPhone is sent, one part at a time. Each part is
/// {"v", "at", "source", "problem", "state"}, with the store's `State` as `state`. This file has the envelope, how it's
/// encoded and decoded, and the bounds that keep each part under `maxBytes`. FleetFeed.swift is the reader.
enum Feed {}

extension Feed {
    /// The most a part may hold. One that would be bigger isn't sent, so the last one that fit stays.
    static let maxBytes = 1 << 20

    /// Dates as epoch seconds, as the envelope's `at`, so any reader takes them as numbers. JSON has
    /// no NaN or Infinity, so the glance writes null for a number that isn't finite, and anything else
    /// that ever comes out nonfinite is written as a string ("nan") rather than failing the write or the part.
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }

    /// The public reader refuses a part with a number that isn't finite or is past `most`, before it's shown or saved, so its
    /// last good reading stays: the screens round numbers to `Int`, which stops the app on one that doesn't fit.
    static func decoder() -> JSONDecoder {
        let d = Bounded()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }

    /// The largest number a part may hold, either side of zero. A Mac's largest are process start times in microseconds,
    /// 1.8e15. `Int` holds 9e18, which leaves room to turn one into a percent.
    static let most = 1e16

    private final class Bounded: JSONDecoder, @unchecked Sendable {
        override func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
            guard Self.fits(try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "a number is too large"))
            }
            return try super.decode(type, from: data)
        }

        private static func fits(_ value: Any) -> Bool {
            switch value {
            case let n as NSNumber: abs(n.doubleValue) <= Feed.most    // false for nan
            case let list as [Any]: list.allSatisfy(fits)
            case let object as [String: Any]: object.values.allSatisfy(fits)
            default: true
            }
        }
    }

    /// One part's file. `problem` is written as null when there's none, so a reader can check the key is there.
    struct File<State> {
        var v = 1
        var at: Double
        var source: String
        var problem: String?
        /// True, and written only then, on a part that also holds another Mac's readings, so a restart never shows it as
        /// this Mac's own.
        var merged: Bool? = nil
        var state: State

        fileprivate enum Keys: String, CodingKey { case v, at, source, problem, merged, state }
    }

    /// The Battery item's part.
    struct Daily: Codable, Equatable, Sendable {
        var battery: BatteryStore.State
    }

    struct Problem: LocalizedError {
        var text: String
        init(_ text: String) { self.text = text }
        var errorDescription: String? { text }
    }

    /// One part to write: its `at` and `problem`, and its state, or states to try in order until one encodes within
    /// `maxBytes`.
    struct Job: Sendable {
        var part: String
        var at: Double
        var problem: String?
        var states: [any Encodable & Sendable]
        var merged = false
    }

    /// The job's file from the first of its states that fits in `maxBytes`.
    static func encode(_ job: Job, source: String) throws -> Data {
        var size = 0
        for state in job.states {
            let data = try envelope(state, at: job.at, source: source, problem: job.problem, merged: job.merged)
            if data.count <= maxBytes { return data }
            size = data.count
        }
        throw Problem("it would be \(size) bytes, over the \(maxBytes) the service takes")
    }

    private static func envelope<S: Encodable>(_ state: S, at: Double, source: String, problem: String?, merged: Bool) throws -> Data {
        try encoder().encode(File(at: at, source: source, problem: problem, merged: merged ? true : nil, state: state))
    }
}

extension Feed.File: Encodable where State: Encodable {
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(v, forKey: .v)
        try c.encode(at, forKey: .at)
        try c.encode(source, forKey: .source)
        try c.encode(problem, forKey: .problem)
        try c.encodeIfPresent(merged, forKey: .merged)
        try c.encode(state, forKey: .state)
    }
}

extension Feed.File: Decodable where State: Decodable {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        v = try c.decode(Int.self, forKey: .v)
        at = try c.decode(Double.self, forKey: .at)
        source = try c.decode(String.self, forKey: .source)
        problem = try c.decodeIfPresent(String.self, forKey: .problem)
        merged = try c.decodeIfPresent(Bool.self, forKey: .merged)
        state = try c.decode(State.self, forKey: .state)
    }
}

// MARK: the bounds that keep `daily` under 1 MB

extension Feed.Daily {
    /// The part with every list and line the saver, Adrafinil and the energy tally fill capped, so a runaway one can't
    /// push it past `maxBytes`. Counts are well past what each shows; a line over its cap ends in "…".
    func bounded() -> Self {
        var d = self
        let b = d.battery
        d.battery.recent = Array(b.recent.suffix(120))
        d.battery.day = b.day.suffix(1500).map { s in
            var s = s
            s.top = s.top.map { $0.prefix(5).map { EnergyShare(n: Self.cap($0.n, 64), w: $0.w) } }
            return s
        }
        d.battery.week = Array(b.week.suffix(24 * 8))
        d.battery.days = Array(b.days.suffix(100))
        if var saver = b.saver {
            saver.why = Self.cap(saver.why, 300)
            d.battery.saver = saver
        }
        if var awake = b.awake {
            awake.warnings = awake.warnings.prefix(20).map { Self.cap($0, 300) }
            d.battery.awake = awake
        }
        return d
    }

    /// Smaller still, for a day whose samples don't fit even so: the energy users only in the last hour's samples.
    func trimmed() -> Self {
        var d = self
        let keep = d.battery.day.count - 60
        for i in d.battery.day.indices where i < keep { d.battery.day[i].top = nil }
        return d
    }


    private static func cap(_ s: String, _ n: Int) -> String { s.count <= n ? s : String(s.prefix(n - 1)) + "…" }
}

// MARK: the bounds that keep quotas, pipeline and pipeline-history under 1 MB

extension Feed {
    static func cap(_ s: String, _ n: Int) -> String { s.count <= n ? s : String(s.prefix(n - 1)) + "…" }

    /// A weekly curve in as few points as draw the same line: of each run of equal readings, its first and last, so a
    /// flat stretch costs two points and the first reading at a level (SubDetail's "Ran out", at 98) stays. Still over
    /// `most`, the last point in each of `most - 3` equal slices of its time, with its first and last points and its
    /// first at 98 or more.
    static func thin(_ curve: [UsagePoint], most: Int) -> [UsagePoint] {
        var out: [UsagePoint] = []
        for (i, p) in curve.enumerated() {
            if i > 0, i < curve.count - 1, curve[i - 1].used == p.used, curve[i + 1].used == p.used { continue }
            out.append(p)
        }
        guard out.count > most, most > 3, let first = out.first, let last = out.last else { return out }
        let span = last.at.timeIntervalSince(first.at), slices = most - 3
        guard span > 0 else { return [first, last] }
        var bySlice: [Int: UsagePoint] = [:]
        for p in out.dropFirst().dropLast() {
            bySlice[min(slices - 1, max(0, Int(p.at.timeIntervalSince(first.at) / span * Double(slices))))] = p
        }
        var kept = [first] + bySlice.keys.sorted().compactMap { bySlice[$0] } + [last]
        if let ran = out.first(where: { $0.used >= 98 }), !kept.contains(ran) {
            kept.append(ran)
            kept.sort { $0.at < $1.at }
        }
        return kept
    }


    /// Steps added up in `seconds`-long bins, each at its bin's last step: fewer steps that still put each hour's points
    /// in its hour, for Runway's hourly use.
    static func binned(_ steps: [Burn.Step], seconds: TimeInterval) -> [Burn.Step] {
        var out: [Burn.Step] = [], bin: Int?
        for s in steps {
            let b = Int((s.at.timeIntervalSince1970 / seconds).rounded(.down))
            if b == bin, var last = out.popLast() {
                last.points += s.points
                last.at = s.at
                out.append(last)
            } else {
                out.append(s)
                bin = b
            }
        }
        return out
    }

    /// The `most` entries with the largest weight, all of them when there are fewer.
    static func busiest<V>(_ d: [String: V], most: Int, weight: (V) -> Int) -> [String: V] {
        guard d.count > most else { return d }
        return Dictionary(uniqueKeysWithValues: d.sorted { (weight($0.value), $1.key) > (weight($1.value), $0.key) }.prefix(most).map { ($0.key, $0.value) })
    }
}

extension QuotasStore.State {
    /// The part with every list capped well past what the popover shows, so a runaway one can't push it past
    /// `maxBytes`: cswap's steps cut to the week and two hours Runway reads (the store keeps 90 days for Burn, which goes
    /// whole), and each sub's curve to the points that draw it. A sub's address stays on the Mac.
    func bounded(now: Date) -> Self {
        var s = self
        func sub(_ x: Sub) -> Sub {
            var x = x
            x.extras = x.extras.prefix(10).map { Feed.cap($0, 200) }
            x.loginExpiredOn = x.loginExpiredOn.prefix(10).map { Feed.cap($0, 64) }
            x.missingOn = x.missingOn.prefix(10).map { Feed.cap($0, 64) }
            x.loginTroubles = x.loginTroubles.map { $0.prefix(20).map { t in
                var t = t
                t.mac = Feed.cap(t.mac, 64)
                t.why = t.why.map { Feed.cap($0, 100) }
                return t
            } }
            x.email = nil
            return x
        }
        s.claude = claude.prefix(64).map(sub)
        s.others = others.prefix(16).map(sub)
        // The runway's copy of the Claude subs carries their addresses too.
        s.fleet.subs = fleet.subs.prefix(64).map(sub)
        s.days = Array(days.suffix(40))
        s.spendHistory = Array(spendHistory.suffix(400))
        s.problem = problem.map { Feed.cap($0, 500) }
        s.weeks = Array(weeks.prefix(8))
        if unused.count > 400 { s.unused = Dictionary(uniqueKeysWithValues: unused.sorted { $0.key > $1.key }.prefix(400).map { ($0.key, $0.value) }) }
        if var band {
            band.deadlines = band.deadlines.prefix(64).map { d in
                var d = d
                d.name = Feed.cap(d.name, 64)
                d.account = d.account.map { Feed.cap($0, 64) }
                return d
            }
            s.band = band
        }
        s.pastBand = pastBand.map { Array($0.suffix(48)) }
        let since = now.addingTimeInterval(-Sub.week - 7200)
        s.burnSteps = Array(burnSteps.filter { $0.at >= since }.suffix(30_000))
        s.pastLeft = Array(pastLeft.suffix(240))
        // Half a year of hours is about 60 KB.
        s.hourly = hourly?.suffix(days: 180)
        let ids = Set((s.claude + s.others).map(\.id))
        s.curves = curves.filter { ids.contains($0.key) }.mapValues { Feed.thin($0, most: 500) }
        return s
    }

    /// Smaller still, for a reading whose bounded part doesn't fit: each curve in 120 points, and
    /// cswap's steps in 15-minute bins.
    func trimmed() -> Self {
        var s = self
        s.curves = curves.mapValues { Feed.thin($0, most: 120) }
        s.burnSteps = Feed.binned(burnSteps, seconds: 900)
        s.hourly = hourly?.suffix(days: 60)
        return s
    }
}

extension PipelineStore.State {
    /// The part with fleet.py's lists, Live's day and Blockers' rows capped well past what the popover shows, so a
    /// runaway one can't push it past `maxBytes`.
    func bounded() -> Self {
        var s = self
        s.problem = problem.map { Feed.cap($0, 500) }
        if var r = reading {
            r.merges = Feed.busiest(r.merges, most: 50) { $0.hours.reduce(0, +) }.mapValues { m in
                var m = m
                m.merged_at = m.merged_at.map { Array($0.suffix(5000)) }
                m.repos = m.repos.map { repos in Feed.busiest(repos, most: 200) { n in n } }
                m.by_repo = m.by_repo.map { byRepo in
                    Feed.busiest(byRepo, most: 200) { stamps in stamps.count }.mapValues { stamps in Array(stamps.suffix(5000)) }
                }
                return m
            }
            r.queue.waiting = r.queue.waiting.prefix(200).map { w in
                var w = w
                w.branch = Feed.cap(w.branch, 200)
                return w
            }
            r.agents = Feed.busiest(r.agents, most: 20) { ($0?.working.count ?? 0) + ($0?.waiting.count ?? 0) }.mapValues { a in
                a.map { a in
                    var a = a
                    let agent = { (x: PipelineReading.Agent) in
                        PipelineReading.Agent(name: Feed.cap(x.name, 200), project: Feed.cap(x.project, 100), state: x.state.map { Feed.cap($0, 100) })
                    }
                    a.working = a.working.prefix(200).map(agent)
                    a.waiting = a.waiting.prefix(200).map(agent)
                    return a
                }
            }
            r.load = Feed.busiest(r.load, most: 20) { _ in 0 }
            r.cloud = r.cloud.prefix(200).map { c in
                var c = c
                c.slug = Feed.cap(c.slug, 200)
                c.url = Feed.cap(c.url, 500)
                c.pr_url = Feed.cap(c.pr_url, 500)
                c.branch = c.branch.map { Feed.cap($0, 200) }
                c.title = c.title.map { Feed.cap($0, 200) }
                c.summary = c.summary.map { Feed.cap($0, 500) }
                return c
            }
            s.reading = r
        }
        if var b = blockers {
            b.days = Array(b.days.suffix(100))
            b.missing = b.missing.prefix(20).map { Feed.cap($0, 200) }
            s.blockers = b
        }
        s.live.day = Array(live.day.suffix(1500))
        return s
    }

    /// Smaller still, for a reading whose bounded part doesn't fit: Live's last 6 hours, 1,000 merge times a repo and
    /// the newest 50 cloud sessions.
    func trimmed() -> Self {
        var s = self
        s.live.day = Array(live.day.suffix(360))
        s.reading?.merges = (reading?.merges ?? [:]).mapValues { m in
            var m = m
            m.merged_at = m.merged_at.map { Array($0.suffix(1000)) }
            m.by_repo = m.by_repo.map { byRepo in byRepo.mapValues { stamps in Array(stamps.suffix(1000)) } }
            return m
        }
        s.reading?.cloud = Array(reading?.cloud.prefix(50) ?? [])
        return s
    }
}

extension PipelineStore.HistoryState {
    /// The part with the merge history's projects, Flow's rows and Sessions' starts capped: today's starts and the 7
    /// days' before it, which the hour grid and today's projection read (so on the phone By Mac's 30 and 90 days and an
    /// older day's detail have only those; the day counts cover 26 weeks), the 60 busiest projects
    /// (Other's total keeps the rest), and Flow's newest 20,000 changes a repo.
    func bounded(now: Date) -> Self {
        var s = self
        // In the zone the day counts are in, which this Mac may have left since that read.
        let cal = Calendar.reading(sessionDays?.zone)
        let first = cal.day(-RollingAverage.days, from: cal.startOfDay(for: now)) ?? now
        s.starts = SessionStart.canonical(starts.filter { $0.at >= first }.map { x in
            var x = x
            x.mac = Feed.cap(x.mac, 64)
            return x
        })
        if var h = history {
            h.projects = h.projects.map { projects in Feed.busiest(projects, most: 60) { hours in hours.reduce(0, +) } }
            h.repos = Feed.busiest(h.repos, most: 60) { hours in hours.reduce(0, +) }
            h.missing = h.missing.prefix(20).map { Feed.cap($0, 200) }
            h.asOf = h.asOf?.filter { h.repos[$0.key] != nil || h.projects?[$0.key] != nil }
            s.history = h
        }
        if var f = flow {
            f.repos = Feed.busiest(f.repos, most: 20) { $0.count }.mapValues { Array($0.suffix(20_000)) }
            f.missing = f.missing.prefix(20).map { Feed.cap($0, 200) }
            s.flow = f
        }
        s.sessionMacs = sessionMacs.prefix(20).map { Feed.cap($0, 64) }
        if var c = sessionsCodex {
            c.unread = c.unread.prefix(20).map { Feed.cap($0, 64) }
            c.errors = Dictionary(c.errors.sorted { $0.key < $1.key }.prefix(20).map { (Feed.cap($0.key, 64), Feed.cap($0.value, 200)) },
                                  uniquingKeysWith: { a, _ in a })
            s.sessionsCodex = c
        }
        return s
    }

    /// Smaller still: Flow's last 30 days.
    func trimmed(now: Date) -> Self {
        var s = self
        let since = now.timeIntervalSince1970 - 30 * 86_400
        s.flow?.repos = (flow?.repos ?? [:]).mapValues { rows in rows.filter { (($0.first ?? nil) ?? 0) >= since } }
        return s
    }
}

// MARK: each part's time and problem

extension Feed {
    /// quotas' `at` is the glance's: the oldest last good read among the providers it draws (Glance.readAt), since the
    /// store keeps a failed provider's last reading. Spend reads on its own clock, slower than the part's limit, and is
    /// dated inside the state.
    /// `problem` names each provider the store couldn't read, and spend when its last read failed.
    static func quotas(_ s: QuotasStore.State) -> (at: Double?, problem: String?) {
        let at = Glance.readAt(drawn: s.claude + s.others, readAt: s.readAt) ?? s.updatedAt
        let lines = [s.problem, s.spendFailed ? "CodexBar didn't answer for spend: spend is the last read" : nil].compactMap { $0 }
        return (at?.timeIntervalSince1970, lines.isEmpty ? nil : lines.joined(separator: "; "))
    }

    /// pipeline's `at` and `problem` are the glance's Pipeline item's (fleet.py's read, or Live's when that's older; every
    /// Mac Live didn't read and every repo whose merges are the last read), and its problem adds
    /// Blockers when its last read failed. That is dated inside the state and doesn't set `at`: Blockers reads every 10
    /// minutes, past the part's limit.
    static func pipeline(_ s: PipelineStore.State, hosts: [Host], now: Date) -> (at: Double?, problem: String?) {
        let g = Glance.pipeline(s.reading, macs: s.live.series?.macs, liveAt: s.live.readAt, hosts: hosts, at: s.updatedAt,
                                problem: s.problem, now: now)
        var lines = g.problem.map { [$0] } ?? []
        if s.blockersFailed { lines.append("blockers.py didn't answer: Blockers is the last read") }
        return (g.at, lines.isEmpty ? nil : lines.joined(separator: "; "))
    }

    /// pipeline-history's `at` is the oldest of its three reads' last good times, so a merge history that stopped
    /// reading isn't dated by Sessions that still do. Nil, so nothing is written, until each of the three has run once
    /// since Fleet started, so a restart doesn't replace the file with one whose slower reads haven't come yet.
    /// `problem` names each read that failed or never answered, and each Mac whose starts the last Sessions read didn't get.
    static func pipelineHistory(_ s: PipelineStore.HistoryState, hosts: [Host]) -> (at: Double?, problem: String?) {
        let reads = [(s.historyAt, s.historyFailed), (s.flowAt, s.flowFailed), (s.sessionsAt, s.sessionsFailed)]
        guard reads.allSatisfy({ $0.0 != nil || $0.1 }) else { return (nil, nil) }
        var lines: [String] = []
        func failed(_ at: Date?, _ failed: Bool, _ script: String, _ what: String) {
            if at == nil { lines.append("\(script) hasn't answered since Fleet started") } else if failed { lines.append("\(script) didn't answer: \(what) is the last read") }
        }
        failed(s.historyAt, s.historyFailed, "merges.py", "the merge history")
        failed(s.flowAt, s.flowFailed, "flow.py", "the time to land")
        failed(s.sessionsAt, s.sessionsFailed, "starts.py", "Sessions")
        if s.sessionsAt != nil {
            let missing = hosts.map(\.name).filter { !s.sessionMacs.contains($0) }
            if !missing.isEmpty { lines.append("Sessions didn't read \(missing.joined(separator: ", "))'s starts") }
        }
        // Each failed read with no time at all leaves the part undated: it isn't written until one answers.
        let at = [s.historyAt, s.flowAt, s.sessionsAt].compactMap { $0 }.min()
        return (at?.timeIntervalSince1970, lines.isEmpty ? nil : lines.joined(separator: "; "))
    }
}

/// The phone decodes a part off the main actor (FleetFeed).
extension Feed.File: Sendable where State: Sendable {}
