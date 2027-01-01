import Foundation

/// The Fleet tab's invented readings, for the same two invented Macs and projects as demo.json: one file for each part a Mac
/// sends, in the shape it sends it. They're made here and not kept as files, since the charts need this phone's own midnights
/// and days. Every number follows from how long ago it was, so the same moment reads the same in each range and on each launch.
///
/// Foundation only, since the Mac's tests build it too (Tests/FleetDemoTests.swift): they read each part as the Mac's own and
/// compare it with demo.json.
nonisolated enum FleetDemo {
    /// What the Inbox's demo says at its own time: sessions working on each Mac, and waiting.
    static let studio = "Studio", laptop = "Laptop"
    static let working = [studio: 5, laptop: 1], waiting = 13

    /// The projects with bars of their own, then the ones that share a bar.
    static let bars = ["Larkspur", "Bread Club", "Kite Lab"], rest = ["Nightjar", "Postcard", "Tin Robot"]
    /// A Mac's list of its projects, which the Pipeline screen reads for their bars.
    static let projects = """
    {"Larkspur": {"lands": "prs", "main_clone": "~/Code/larkspur", "color": "green"},
     "Bread Club": {"lands": "prs", "main_clone": "~/Code/bread-club", "color": "blue"},
     "Kite Lab": {"lands": "main", "main_clone": "~/Code/kite-lab", "color": "pink"}}
    """

    static let parts = ["glance", "quotas", "pipeline", "pipeline-history", "macs", "macs-history", "daily"]

    /// demo.json with every time in it moved by as much, so its own, which comes first, is `now`.
    static func inbox(_ text: String, now: Date) -> String {
        let time = /\b1[6-9]\d{8}\b/
        guard let made = text.firstMatch(of: time).flatMap({ Int($0.output) }) else { return text }
        return text.replacing(time) { String((Int($0.output) ?? made) + Int(now.timeIntervalSince1970) - made) }
    }

    /// A part's whole file as if read at `now`, nil for a name that's no part.
    static func part(_ name: String, now: Date) -> Data? {
        let day = DemoDay(now: now)
        let state: [String: Any]
        switch name {
        case "glance": state = day.glance
        case "quotas": state = day.quotas
        case "pipeline": state = day.pipeline
        case "pipeline-history": state = day.pipelineHistory
        case "macs": state = day.macs
        case "macs-history": state = day.macsHistory
        case "daily": state = ["battery": day.battery]
        default: return nil
        }
        let file: [String: Any] = ["v": 1, "at": day.now, "source": name == "daily" ? laptop : studio, "problem": NSNull(), "state": state]
        return try? JSONSerialization.data(withJSONObject: file)
    }
}

/// The invented readings up to one moment. Times are seconds since 1970, and an age is seconds before that moment.
nonisolated private struct DemoDay {
    let now: Double
    let calendar = Calendar.current
    private let zone: Double
    private let midnight: Double

    init(now date: Date) {
        now = date.timeIntervalSince1970
        zone = Double(TimeZone.current.secondsFromGMT(for: date))
        midnight = Calendar.current.startOfDay(for: date).timeIntervalSince1970
    }

    // MARK: made-up numbers that stay the same

    /// 0 to 1, the same for the same pair.
    private func chance(_ seed: Int, _ i: Int) -> Double {
        var x = UInt64(bitPattern: Int64(seed &* 7919 &+ i)) &* 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((x ^ (x >> 31)) >> 11) / Double(1 << 53)
    }

    /// `chance` with no jumps: it drifts from one number to the next every `every` seconds.
    private func drift(_ seed: Int, _ age: Double, every: Double) -> Double {
        let at = max(0, age) / every, i = at.rounded(.down), part = at - i
        let a = chance(seed, Int(i)), b = chance(seed, Int(i) + 1)
        return a + (b - a) * part * part * (3 - 2 * part)
    }

    /// The hour of the demo's day. It's always a quarter past five in the afternoon now, whatever time it is, so the numbers stay the same.
    private func hour(_ age: Double) -> Double {
        let h = (17.25 - age / 3600).truncatingRemainder(dividingBy: 24)
        return h < 0 ? h + 24 : h
    }

    private func daysAgo(_ age: Double) -> Int { Int(max(0, (age / 3600 + 6.75) / 24)) }

    /// How much is going on, 0 to about 1.2: a night's sleep, a slow start, dinner, and some days busier than others.
    private func busy(_ age: Double) -> Double {
        let marks: [(Double, Double)] = [(0, 0.45), (1, 0.1), (2, 0.03), (8, 0.03), (10, 0.8), (12, 1), (13, 0.7), (14.5, 1), (18.5, 0.95),
                                         (19.5, 0.35), (21, 0.7), (23, 0.65), (24, 0.45)]
        let h = hour(age), i = marks.lastIndex { $0.0 <= h } ?? 0, (from, low) = marks[i], (to, high) = marks[min(i + 1, marks.count - 1)]
        let level = to > from ? low + (high - low) * (h - from) / (to - from) : low
        let days = daysAgo(age)
        return level * (days == 0 ? 1 : 0.55 + 0.65 * chance(1, days)) * (0.8 + 0.4 * drift(2, age, every: 2400))
    }

    /// `value` eased into `last` over the final ten minutes, so a chart ends on the number beside it.
    private func settled(_ value: Double, _ age: Double, on last: Double) -> Double {
        let near = max(0, 1 - max(0, age) / 600)
        return value * (1 - near) + last * near
    }

    private func round(_ x: Double, _ places: Int = 1) -> Double {
        let scale = pow(10.0, Double(places))
        return (x * scale).rounded() / scale
    }

    /// The start of the day `n` days ago, and of tomorrow at -1. Counted from noon, since a day can begin at 1:00 where the
    /// clocks change at midnight.
    private func day(_ n: Int) -> Double {
        let noon = Date(timeIntervalSince1970: midnight + 43200)
        return calendar.startOfDay(for: calendar.date(byAdding: .day, value: -n, to: noon) ?? noon - Double(n) * 86400).timeIntervalSince1970
    }

    /// The hours of the day `n` days ago, the ones so far today. A day has 23 or 25 when the clocks change.
    private func hours(ofDay n: Int) -> Int {
        n == 0 ? Int((now - day(0)) / 3600) + 1 : Int(((day(n - 1) - day(n)) / 3600).rounded())
    }

    private func name(_ day: Double) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: day + 3600))
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// The times a chart's `count` steps of `every` seconds begin, oldest first, the last one holding now. Steps of an hour and
    /// more begin on this phone's own hours and days.
    private func steps(_ every: Double, _ count: Int) -> [Double] {
        if every == 86400 { return (0..<count).map { day(count - 1 - $0) } }
        let last = ((now + zone) / every).rounded(.down) * every - zone
        return (0..<count).map { last - Double(count - 1 - $0) * every }
    }

    // MARK: Quotas

    private struct Account {
        var name: String, used: Double, left: Double
        var session: Double?
        /// Percent of the week gone.
        var pace: Double { (168 - left) / 168 * 100 }
    }

    /// The Claude accounts, the soonest reset first, and the hours to it.
    private let accounts = [Account(name: "amber", used: 58, left: 38.4, session: 48), Account(name: "birch", used: 34, left: 93.6),
                            Account(name: "cedar", used: 18, left: 139.2)]
    private let codex = Account(name: "codex", used: 37, left: 81)
    private var leftNow: Double { accounts.reduce(0) { $0 + 100 - $1.used } }

    /// Points of the weekly limits used in the hour around an age, every Claude account together.
    private func points(_ age: Double) -> Double { 2.76 * busy(age) }

    /// Points an hour over the last `minutes`.
    private func burn(_ minutes: Int) -> Double {
        // Past a week, by the hour: 90 days would be 26,000 steps of five minutes.
        let step = minutes > 10080 ? 60 : 5, n = max(1, minutes / step)
        return (0..<n).reduce(0) { $0 + points((Double($1) + 0.5) * Double(step) * 60) } / Double(n)
    }

    /// The slowest pace that wastes none of the week, and the fastest that lasts to each reset.
    private var band: (floor: Double, ceiling: Double) {
        var due = 0.0, floor = 0.0, ceiling = Double.infinity
        for (i, a) in accounts.enumerated() {
            due += 100 - a.used
            floor = max(floor, due / a.left)
            ceiling = min(ceiling, (leftNow + 100 * Double(i)) / a.left)
        }
        return (floor, ceiling)
    }

    private func sub(_ a: Account, kind: String, active: Bool = false) -> [String: Any] {
        var s: [String: Any] = ["name": a.name, "kind": kind, "active": active, "weekUsed": a.used, "weekReset": now + a.left * 3600, "pace": round(a.pace),
                                "extras": [String](), "needsLogin": false, "loginExpiredOn": [String](), "missingOn": [String]()]
        if let used = a.session { (s["sessionUsed"], s["sessionReset"]) = (used, now + 2.4 * 3600) }
        if active { (s["used2h"], s["rateNow"]) = (round(burn(120) * 2), round(burn(120), 2)) }
        return s
    }

    /// The week so far, each account's use climbing with the work.
    private func curve(_ a: Account) -> [[String: Any]] {
        let hours = Int(168 - a.left)
        var total = 0.0
        let climb = (0...hours).reversed().map { h -> Double in
            total += h == hours ? 0 : busy((Double(h) + 0.5) * 3600)
            return total
        }
        return climb.enumerated().map { i, sum in
            ["at": now - Double(hours - i) * 3600, "used": i == hours ? a.used : round(a.used * sum / max(total, 0.01), 2)]
        }
    }

    /// Each hour's dollars, Claude's and Codex's.
    private func dollars(_ age: Double) -> (claude: Double, codex: Double) {
        let b = busy(age)
        return (9.4 * b * (0.7 + 0.6 * drift(21, age, every: 5400)), 1.9 * b * (0.3 + 1.4 * drift(22, age, every: 9000)))
    }

    /// Dollars from `age` seconds ago until now, in `count` steps, oldest first.
    private func dollars(steps count: Int, minutes: Double) -> (claude: [Double], codex: [Double]) {
        let sums = (0..<count).reversed().map { i -> (claude: Double, codex: Double) in
            // A long step is the sum of its hours.
            let n = max(1, Int(minutes / 60))
            let each = (0..<n).map { dollars((Double(i) + (Double($0) + 0.5) / Double(n)) * minutes * 60) }
            return (each.reduce(0) { $0 + $1.claude } * minutes / 60 / Double(n), each.reduce(0) { $0 + $1.codex } * minutes / 60 / Double(n))
        }
        return (sums.map { round($0.claude, 3) }, sums.map { round($0.codex, 3) })
    }

    private func spend(days: Int) -> [[String: Any]] {
        (0..<days).reversed().map { n in
            let from = day(n), each = (0..<hours(ofDay: n)).map { dollars(max(0, now - from - (Double($0) + 0.5) * 3600)) }
            return ["date": name(from), "claude": round(each.reduce(0) { $0 + $1.claude }, 2), "codex": round(each.reduce(0) { $0 + $1.codex }, 2)]
        }
    }

    var quotas: [String: Any] {
        let claude = accounts.enumerated().map { sub($1, kind: "claude", active: $0 == 0) }, others = [sub(codex, kind: "codex")]
        let windows = [120, 240, 1440, 10080, 43200, 129600], capacity = Double(accounts.count) * 100 / 168, limits = band
        var due = 0.0
        let deadlines = accounts.map { a -> [String: Any] in
            due += 100 - a.used
            return ["name": a.name.capitalized, "account": "claude:\(a.name)", "reset": now + a.left * 3600, "left": 100 - a.used, "cumulative": due,
                    "hours": a.left, "forecast": round(burn(1440) * a.left)]
        }
        // Ninety days of hours, each account starting again every week.
        let hours = 90 * 24, first = Int(now / 3600) - hours + 1
        func left(_ age: Double) -> Double {
            accounts.reduce(0) { sum, a in
                let into = (168 - a.left - age / 3600).truncatingRemainder(dividingBy: 168), week = into < 0 ? into + 168 : into
                let gone = age / 3600 < 168 - a.left, rate = gone ? a.used / (168 - a.left) : 0.44 + 0.13 * chance(31, Int((age / 3600 + a.left) / 168))
                return sum + max(2, 100 - rate * week)
            }
        }
        let resets = accounts.flatMap { a in
            (0..<12).map { week -> [String: Any] in
                let age = (168 - a.left + Double(week) * 168) * 3600
                return ["at": now - age, "kind": "weekly", "points": round(max(2, 100 - (0.44 + 0.13 * chance(31, week + 1)) * 168))]
            }
        }
        return [
            "claude": claude, "others": others, "days": spend(days: 30), "spendHistory": spend(days: 90),
            "updatedAt": now, "readAt": ["claude": now, "codex": now], "spendUpdatedAt": now, "spendFailed": false,
            "expected": ["claude": accounts.count, "others": 1],
            "fleet": ["subs": claude, "burnPerDay": round(burn(10080) * 24), "lastDay": round(burn(1440) * 24)],
            "weeks": (0..<8).map { ["end": now - Double($0) * 604_800, "used": 170 + 70 * chance(41, $0), "dryHours": 0, "subs": round(1.7 + 0.7 * chance(41, $0))] },
            "unused": [String: Any](), "pointsUsed14d": ["claude": round(burn(10080) * 336), "codex": 74],
            "burn": ["perHour": Dictionary(uniqueKeysWithValues: windows.map { (String($0), round(burn($0), 3)) }), "capacity": capacity,
                     "since": now - 90 * 86400, "now": now, "until": now - 60],
            "burnSteps": (0..<2016).reversed().map { ["at": now - Double($0) * 300 - 60, "points": round(points(Double($0) * 300 + 150) / 12, 4)] },
            "band": ["deadlines": deadlines, "returned": [Any](), "floor": limits.floor, "ceiling": limits.ceiling, "forecast15": round(burn(1440), 2)],
            "pastLeft": (-168...0).map { ["hour": $0, "left": $0 == 0 ? leftNow : round(left(Double(-$0) * 3600))] },
            "curves": Dictionary(uniqueKeysWithValues: accounts.map { ("claude:\($0.name)", curve($0)) } + [("codex:\(codex.name)", curve(codex))]),
            "hourly": ["start": first, "left": (0..<hours).map { round(left(Double(hours - 1 - $0) * 3600)) }, "accounts": Array(repeating: accounts.count, count: hours),
                       "used": (0..<hours).map { round(points(Double(hours - 1 - $0) * 3600), 3) }, "events": resets,
                       "codex": [Any](), "balance": [Any]()],
            // The author's own app won't read a part without it.
            "leaderboardPoints": [Any](),
        ]
    }

    // MARK: Pipeline

    private struct Merge { var age: Double, project: String }

    /// Three months of merges, the newest first. The last hour's four are set, so the card and the screen say the same.
    private var merges: [Merge] {
        let names = ["Larkspur", "Larkspur", "Larkspur", "Bread Club", "Bread Club", "Kite Lab", "Kite Lab", "Nightjar", "Postcard", "Tin Robot"]
        var out = [Merge(age: 540, project: "Larkspur"), Merge(age: 1320, project: "Kite Lab"), Merge(age: 2100, project: "Bread Club"), Merge(age: 3000, project: "Larkspur")]
        for h in 1..<(90 * 24) {
            let age = Double(h) * 3600, n = Int(busy(age + 1800) * 3.4 * (0.5 + chance(51, h)) + chance(52, h) * 0.6)
            for i in 0..<n {
                let key = h * 16 + i
                out.append(Merge(age: age + 3599 * chance(53, key), project: names[Int(chance(54, key) * Double(names.count))]))
            }
        }
        return out
    }

    private func perHour(_ list: [Merge], _ hours: Int) -> [Int] {
        var out = Array(repeating: 0, count: hours)
        for m in list where m.age < Double(hours) * 3600 { out[hours - 1 - Int(m.age / 3600)] += 1 }
        return out
    }

    /// Sessions at work on a Mac. The last quarter hour holds the Inbox's own count.
    private func sessions(_ mac: String, _ age: Double) -> Int {
        let most = Double(FleetDemo.working[mac] ?? 0), seed = mac == FleetDemo.studio ? 61 : 62
        return age < 900 ? Int(most) : Int((most * busy(age) * (0.6 + 0.8 * drift(seed, age, every: 1500))).rounded())
    }

    /// Subagents and runs with no session, on a Mac.
    private func spawned(_ mac: String, _ age: Double) -> (subagents: Int, headless: Int) {
        guard mac == FleetDemo.studio else { return (sessions(mac, age) > 0 && drift(65, age, every: 900) > 0.6 ? 1 : 0, 0) }
        let b = busy(age)
        return (Int((7 * b * drift(63, age, every: 700)).rounded()), Int((2.4 * b * drift(64, age, every: 1100)).rounded()))
    }

    private func minute(_ age: Double) -> (sessions: Int, subagents: Int, headless: Int, macs: [String: [Int]]) {
        let s = FleetDemo.studio, l = FleetDemo.laptop, a = spawned(s, age), b = spawned(l, age)
        return (sessions(s, age) + sessions(l, age), a.subagents + b.subagents, a.headless + b.headless,
                [s: [sessions(s, age), a.subagents + a.headless], l: [sessions(l, age), b.subagents + b.headless]])
    }

    private var live: [String: Any] {
        let start = (now / 60).rounded(.down) * 60 - 119 * 60
        let two = (0..<120).map { minute(Double(119 - $0) * 60) }
        let sizes: [(Int, Int)] = [(30, 15), (120, 24), (720, 24), (1440, 24), (10080, 24)]
        let buckets = sizes.map { range, n in (String(range), dollars(steps: n, minutes: Double(range) / Double(n))) }
        // Fable's part of each Claude bar.
        let fable = Dictionary(uniqueKeysWithValues: buckets.map { range, bars in
            (range, bars.claude.enumerated().map { round($1 * (0.1 + 0.3 * chance(23, $0)), 3) })
        })
        let each = dollars(steps: 120, minutes: 1)
        func sums(_ of: KeyPath<(claude: [Double], codex: [Double]), [Double]>) -> [String: Double] {
            Dictionary(uniqueKeysWithValues: buckets.map { ($0, round($1[keyPath: of].reduce(0, +), 2)) })
        }
        let macs = [FleetDemo.laptop, FleetDemo.studio], day = dollars(steps: 24, minutes: 60).claude.reduce(0, +)
        return [
            "series": [
                "start": start, "sessions": two.map(\.sessions), "subagents": two.map(\.subagents), "headless": two.map(\.headless),
                "cloud": Array(repeating: 0, count: 120), "usd": each.claude, "hosts": macs, "usdMinutes": sums(\.claude), "coveredHours": 169,
                "usdBuckets": Dictionary(uniqueKeysWithValues: buckets.map { ($0, $1.claude) }),
                "macs": macs.map { ["host": $0, "sessions": two[119].macs[$0]?[0] ?? 0, "spawned": two[119].macs[$0]?[1] ?? 0] },
                "perMac": macs.map { mac in ["host": mac, "sessions": two.map { $0.macs[mac]?[0] ?? 0 }, "spawned": two.map { $0.macs[mac]?[1] ?? 0 }] },
                "fableMinutes": fable.mapValues { round($0.reduce(0, +), 2) }, "fableBuckets": fable, "fableCoveredHours": 169,
                "codex": ["usd": each.codex, "minutes": sums(\.codex), "buckets": Dictionary(uniqueKeysWithValues: buckets.map { ($0, $1.codex) }),
                          "coveredHours": 169, "unpriced": [String: [String]](), "unread": [String](), "unsorted": 0, "errors": [String: String]()],
            ] as [String: Any],
            "pace": ["pointsPerDollar": round(burn(1440) * 24 / max(day, 1), 4), "hours": 24, "capacity": Double(accounts.count) * 100 / 168],
            "day": (0..<1440).reversed().map { i -> [String: Any] in
                let age = Double(i) * 60, m = minute(age)
                return ["t": now - age, "sessions": m.sessions, "subagents": m.subagents, "headless": m.headless, "cloud": 0, "macs": m.macs]
            },
            "readAt": now,
        ]
    }

    /// Session-hours over `hours` from an age back: at work, and held up by each cause.
    private func held(_ age: Double, hours: Double) -> [String: Double] {
        let b = busy(age), load = 0.16 * b * drift(71, age, every: 5000), fails = 0.1 * b * drift(72, age, every: 8000), asks = 0.05 * b * drift(73, age, every: 7000)
        let build = 0.34 * b * drift(74, age, every: 4000)
        return ["working": 4.6 * b * hours, "owner": 2.3 * b * (0.4 + 1.2 * drift(75, age, every: 6000)) * hours, "tokens": 0,
                "compute": build * hours, "systems": (load + fails + asks) * hours, "loadcap": load * hours, "failures": fails * hours, "dialogs": asks * hours]
    }

    private func bin(_ each: [[String: Double]]) -> [String: Any] {
        func sum(_ key: String) -> Double { round(each.reduce(0) { $0 + ($1[key] ?? 0) }, 4) }
        return ["working": sum("working"), "owner": sum("owner"), "systems": sum("systems"), "tokens": sum("tokens"), "compute": sum("compute"),
                "causes": ["queue": 0, "loadcap": sum("loadcap"), "failures": sum("failures"), "dialogs": sum("dialogs"), "build": sum("compute")]]
    }

    private var blockers: [String: Any] {
        func bins(_ every: Double, _ count: Int) -> [[String: Any]] {
            steps(every, count).map { bin([held(max(0, now - $0 - every / 2), hours: every / 3600)]).merging(["start": $0]) { $1 } }
        }
        // Messages a day in each clock hour, from midnight, for a week of `messages`.
        func rhythm(_ messages: Int) -> [Double] {
            let day = (0..<24).map { h in busy(Double((17 - h + 24) % 24) * 3600 + 86400) }, all = day.reduce(0, +)
            return day.map { round($0 / all * Double(messages) / 7, 2) }
        }
        return [
            "more": ["pick": "owner", "sure": "likely", "days": 3, "hours": ["owner": 52, "systems": 5, "tokens": 0, "compute": 6]],
            "days": (0..<90).reversed().map { n -> [String: Any] in
                let from = day(n)
                return bin((0..<hours(ofDay: n)).map { held(max(0, now - from - (Double($0) + 0.5) * 3600), hours: 1) }).merging(["day": name(from)]) { $1 }
            },
            "hours": bins(3600, 25), "slots": bins(600, 145), "first": day(120),
            "now": ["working": FleetDemo.working.values.reduce(0, +), "owner": FleetDemo.waiting, "systems": 0],
            "replies": ["week": ["rubber_stamp": 0.31, "review_corrected": 0.22, "done_corrected": 0.09, "nursing": 2],
                        "prior": ["rubber_stamp": 0.36, "review_corrected": 0.25, "done_corrected": 0.12, "nursing": 3]],
            "rhythm": ["week": ["days": 7, "messages": 412, "batches": 9.5, "length": 34, "rest": 52, "hours": rhythm(412)],
                       "prior": ["days": 7, "messages": 377, "batches": 8.9, "length": 31, "rest": 58, "hours": rhythm(377)]] as [String: Any],
            "missing": [String](),
        ]
    }

    var pipeline: [String: Any] {
        let all = merges.filter { $0.age < 86400 }
        func read(_ project: String) -> [String: Any] {
            let own = all.filter { $0.project == project }
            return ["hours": perHour(own, 24), "last_hour": own.filter { $0.age < 3600 }.indices.map { 214 + $0 }, "merged_at": own.map { now - $0.age }]
        }
        // Kite Lab works on its main branch, so its lands count under Other until the screen takes them out.
        let others = all.filter { $0.project == "Kite Lab" || FleetDemo.rest.contains($0.project) }, by = Dictionary(grouping: others, by: \.project)
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return [
            "reading": [
                "at": clock.string(from: Date(timeIntervalSince1970: now)),
                "merges": ["Larkspur": read("Larkspur"), "Bread Club": read("Bread Club"),
                           "Other": ["hours": perHour(others, 24), "last_hour": others.filter { $0.age < 3600 }.indices.map { 31 + $0 }, "merged_at": others.map { now - $0.age },
                                     "repos": by.mapValues(\.count), "by_repo": by.mapValues { $0.map { now - $0.age } }] as [String: Any]],
                "queue": ["stopped": false, "waiting": [Any]()], "agents": [String: Any](), "load": [String: Any](), "cloud": [Any](),
            ] as [String: Any],
            "updatedAt": now, "blockers": blockers, "blockersAt": now, "blockersFailed": false, "live": live,
            // The author's own app won't read a part without these.
            "backlogFailed": false, "leverageFailed": false,
        ]
    }

    var pipelineHistory: [String: Any] {
        let days = 90, start = day(days - 1), count = days * 24
        let list = merges.filter { now - $0.age >= start }
        func hours(_ of: [Merge]) -> [Int] {
            var out = Array(repeating: 0, count: count)
            for m in of { out[min(count - 1, max(0, Int((now - m.age - start) / 3600)))] += 1 }
            return out
        }
        let mains = ["Kite Lab"] + FleetDemo.rest
        func flow(_ project: String, _ seed: Int, slow: Double) -> [[Double]] {
            list.filter { $0.project == project }.enumerated().reversed().map { i, m in
                let waits = (3 + 9 * chance(seed, i)) * slow, builds = (4 + 6 * chance(seed + 1, i)) * slow, reviews = (5 + 22 * chance(seed + 2, i)) * slow, lands = 1 + 3 * chance(seed + 3, i)
                return [now - m.age, round(waits), round(builds), round(lands), round(waits + builds + reviews + lands), round((70 + 260 * chance(seed + 4, i)) * slow), round(reviews)]
            }
        }
        // Sessions begun in each hour of eight weeks, from a Sunday. 0 is the person's own, 1 a run with no session, 2 a subagent, 3 the cloud's.
        let weekday = calendar.component(.weekday, from: Date(timeIntervalSince1970: midnight)) - 1, today = 49 + weekday
        var begun = (0..<4).map { _ in Array(repeating: 0, count: 56) }, week = (0..<4).map { _ in Array(repeating: Array(repeating: 0, count: 24), count: 7) }
        var rows: [[Int]] = []
        for d in 0...today {
            let from = day(today - d)
            for h in 0..<24 {
                let at = from + Double(h) * 3600 + 600
                guard at < now else { break }
                let age = now - at, b = busy(age), key = Int(age / 3600)
                let counts = [Int(b * 2.6 * (0.4 + 1.2 * chance(81, key))), Int(b * 2.2 * chance(82, key)), Int(b * 7 * chance(83, key)), 0]
                for (kind, n) in counts.enumerated() where n > 0 {
                    begun[kind][d] += n
                    guard today - d < 7 else { continue }
                    week[kind][6 - (today - d)][h] += n
                    // One in four of the person's own is on the laptop.
                    let there = kind == 0 ? (n + Int(chance(84, key) * 3)) / 4 : 0
                    for (mac, k) in [(0, n - there), (1, there)] where k > 0 { rows.append([Int(at), kind, mac, k]) }
                }
            }
        }
        func keyed<T>(_ each: [T]) -> [String: T] { Dictionary(uniqueKeysWithValues: each.enumerated().map { (String($0), $1) }) }
        return [
            "history": ["start": start, "days": days, "repos": ["Larkspur": hours(list.filter { $0.project == "Larkspur" }), "Bread Club": hours(list.filter { $0.project == "Bread Club" }),
                                                                "Other": hours(list.filter { mains.contains($0.project) })],
                        "projects": Dictionary(uniqueKeysWithValues: mains.map { p in (p, hours(list.filter { $0.project == p })) }),
                        "missing": [String](), "zone": TimeZone.current.identifier] as [String: Any],
            "historyAt": now, "historyFailed": false,
            "flow": ["repos": ["Larkspur": flow("Larkspur", 91, slow: 1), "Bread Club": flow("Bread Club", 96, slow: 0.7), "Kite Lab": flow("Kite Lab", 101, slow: 1.3)], "missing": [String]()],
            "flowAt": now, "flowFailed": false,
            "sessions": ["days": (0..<7).map { day(6 - $0) }, "counts": keyed(week)],
            "sessionDays": ["first": day(today), "today": today, "counts": keyed(begun), "zone": TimeZone.current.identifier],
            "starts": ["rows": rows, "macs": [FleetDemo.studio, FleetDemo.laptop]],
            "sessionsAt": now, "sessionMacs": [FleetDemo.studio, FleetDemo.laptop], "sessionsFailed": false,
            "sessionsCodex": ["unread": [String](), "unsorted": 0, "errors": [String: String]()],
        ]
    }

    // MARK: Macs

    private struct Mac {
        var key: String, name: String, role: String, color: String, symbol: String
        var fast: Int, slow: Int, gigabytes: Double, disk: Double
        /// The readings now.
        var cpu: Double, perCore: Double, memory: Double, gpu: Double, heat: Double, diskFree: Double, watts: Double
        var seed: Int
        var cores: Int { fast + slow }
        var free: Double { (gigabytes * (1 - memory / 100)).rounded() }
    }

    private let both = [
        Mac(key: "laptop", name: FleetDemo.laptop, role: "daily", color: "blue", symbol: "laptopcomputer", fast: 10, slow: 4, gigabytes: 36, disk: 1000,
            cpu: 16, perCore: 0.4, memory: 53, gpu: 7, heat: 48, diskFree: 312, watts: 9.8, seed: 200),
        Mac(key: "studio", name: FleetDemo.studio, role: "worker", color: "orange", symbol: "macstudio.fill", fast: 16, slow: 8, gigabytes: 96, disk: 2000,
            cpu: 57, perCore: 1.3, memory: 64, gpu: 12, heat: 63, diskFree: 846, watts: 92, seed: 300),
    ]

    private func cpu(_ m: Mac, _ age: Double) -> Double {
        let idle = m.cpu / 9
        let value = idle + (m.cpu - idle) * busy(age) * (0.55 + 0.6 * drift(m.seed, age, every: 1700) + 0.35 * drift(m.seed + 1, age, every: 75))
        return min(98, settled(value, age, on: m.cpu))
    }
    private func memory(_ m: Mac, _ age: Double) -> Double {
        settled(m.memory * (0.72 + 0.2 * min(1, busy(age)) + 0.14 * drift(m.seed + 2, age, every: 6000)), age, on: m.memory)
    }
    private func gpu(_ m: Mac, _ age: Double) -> Double { settled(m.gpu * (0.3 + 1.5 * drift(m.seed + 3, age, every: 400) * busy(age)), age, on: m.gpu) }

    /// One reading in the order a Mac keeps them.
    private func sample(_ m: Mac, _ age: Double) -> [Double] {
        let c = cpu(m, age), share = c / m.cpu, g = gpu(m, age), isLaptop = m.key == "laptop", onBattery = isLaptop && charge(age).onBattery
        let heat = 34 + (m.heat - 34) * (0.35 + 0.65 * share), watts = m.watts * (0.3 + 0.7 * share)
        let disk = settled(m.diskFree + 0.35 * age / 86400 - 22 * (drift(m.seed + 4, age, every: 86400 * 3) - drift(m.seed + 4, 0, every: 86400 * 3)), age, on: m.diskFree)
        let net = busy(age) * (isLaptop ? 1 : 2.4)
        return [round(c), round(m.perCore * share, 2), round(memory(m, age)), isLaptop ? 0.4 : 0, round(g), round(heat), round(heat - 5),
                (isLaptop ? 0 : 1180 + 260 * share).rounded(), round(disk), (4.2e6 * share * (0.3 + drift(m.seed + 5, age, every: 220))).rounded(),
                (9.1e6 * share * (0.3 + drift(m.seed + 6, age, every: 260))).rounded(), (1.6e6 * net * (0.2 + drift(m.seed + 7, age, every: 190))).rounded(),
                (4.4e5 * net * (0.2 + drift(m.seed + 8, age, every: 190))).rounded(), round(watts * 0.45), round(watts * 0.04 * g / 10, 2), round(watts),
                onBattery ? 0 : round(watts * 1.06), isLaptop ? -54 : -47, (4.1e8 + 9e7 * drift(m.seed + 9, age, every: 7200)).rounded(), (3.4e7 + 4e6 * drift(m.seed + 10, age, every: 7200)).rounded()]
    }

    private func reading(_ m: Mac) -> [String: Any] {
        let s = sample(m, 0), isLaptop = m.key == "laptop", gb = 1_073_741_824.0, total = m.gigabytes * gb, used = total * m.memory / 100
        let cores = (0..<m.cores).map { i -> [String: Any] in
            let isFast = i < m.fast, share = min(100, m.cpu * (isFast ? 1.15 : 0.7) * (0.35 + 1.3 * chance(m.seed + 20, i)))
            return ["tier": isFast ? "P" : "E", "active": round(share), "usage": round(share * 0.9), "freq_mhz": isFast ? 3800 : 2400]
        }
        func cluster(_ label: String, _ n: Int, _ by: Double, _ mhz: Int) -> [String: Any] {
            ["label": label, "cores": n, "freq_mhz": mhz, "active": round(m.cpu * by), "usage": round(m.cpu * by * 0.9)]
        }
        let apps: [(String, Double, Double, Int)] = isLaptop
            ? [("Safari", 0.3, 0.2, 14), ("Claude Code", 0.24, 0.17, 6), ("WindowServer", 0.16, 0.06, 1), ("Mail", 0.05, 0.05, 3), ("Music", 0.04, 0.03, 2)]
            : [("Larkspur: swift build", 0.36, 0.14, 22), ("Claude Code", 0.2, 0.24, 31), ("Kite Lab tests: node", 0.15, 0.09, 12), ("WindowServer", 0.05, 0.03, 1), ("Spotlight", 0.03, 0.02, 5)]
        var power: [String: Any] = ["cpu_w": s[13], "gpu_w": s[14], "ane_w": 0, "sys_w": s[15], "has_battery": isLaptop, "on_battery": isLaptop, "charging": false, "adapter_deficit": 0]
        if isLaptop { power["battery_pct"] = Int(charge(0).percent.rounded()) } else { power["sys_in_w"] = s[16] }
        var mac: [String: Any] = [
            "key": m.key, "name": m.name, "status": "calm", "level": 0, "role": m.role, "color": m.color, "symbol": m.symbol, "per_core": m.perCore, "load_level": 0,
            "free_gb": m.free, "free_level": 0, "trend": "steady", "cores": m.cores,
            "load": [m.perCore, m.perCore * 1.04, m.perCore * 0.93].map { round($0 * Double(m.cores), 2) },
            "readings": [
                "cpu": ["user": round(m.cpu * 0.78), "system": round(m.cpu * 0.22), "idle": round(100 - m.cpu), "usage": m.cpu,
                        "clusters": [cluster("P", m.fast, 1.12, 3800), cluster("E", m.slow, 0.76, 2400)], "cores": cores,
                        "load": [m.perCore, m.perCore * 1.04, m.perCore * 0.93].map { round($0 * Double(m.cores), 2) }, "uptime_s": isLaptop ? 412_000 : 1_296_000] as [String: Any],
                "memory": ["total": total, "app": used * 0.66, "wired": used * 0.18, "compressed": used * 0.16, "cached": total * 0.2, "free": total - used - total * 0.2,
                           "swap_used": isLaptop ? 0.4 * gb : 0, "swap_total": isLaptop ? 2 * gb : 0, "pressure": "normal", "free_gb": m.free],
                "gpu": ["util": m.gpu, "usage": round(m.gpu * 0.7), "freq_mhz": 620, "watts": s[14]],
                "sensors": ["cpu_temp": s[5], "gpu_temp": s[6], "fans": [["name": "fan0", "rpm": s[7], "max_rpm": isLaptop ? 5800 : 2700]], "thermal": "nominal"],
                "power": power,
                "disk": ["free": m.diskFree * 1e9, "total": m.disk * 1e9, "read_mbps": round(s[9] / 1e6, 2), "write_mbps": round(s[10] / 1e6, 2)],
                "network": ["down_bps": s[11], "up_bps": s[12],
                            "wifi": ["on": true, "joined": true, "rssi": Int(s[17]), "noise": -93, "tx_mbps": 864, "band": "5", "channel": 44, "width_mhz": 80, "default_route": isLaptop],
                            "speedtest": ["t": now - 2400, "down_bps": s[18], "up_bps": s[19], "rpm": 920, "interface": isLaptop ? "en0" : "en8"]] as [String: Any],
            ] as [String: Any],
            "disk": ["free": m.diskFree * 1e9, "total": m.disk * 1e9], "swap": ["total": isLaptop ? 2 * gb : 0, "used": isLaptop ? 0.4 * gb : 0],
            "fans": ["installed": false, "mode": "auto"], "pressure": 1, "builds": ["waiting": 0, "room": isLaptop ? 1 : 3, "full": [String]()],
            "groups": apps.map { ["label": $0.0, "cpu": round(m.cpu * Double(m.cores) * $0.1), "procs": $0.3, "rss_mb": Int(used / 1_048_576 * $0.2), "energy": round(m.watts * $0.1 * 0.6, 2)] },
            "mem_groups": apps.sorted { $0.2 > $1.2 }.map { ["label": $0.0, "mb": Int(used / 1_048_576 * $0.2), "procs": $0.3] },
            "energy_groups": apps.map { ["label": $0.0, "watts": round(m.watts * $0.1 * 0.6, 2), "procs": $0.3] },
            "powermode": ["battery": "auto", "charger": "auto"], "power_modes": ["low", "auto"], "power_tool": false,
            "heavy": isLaptop ? [Any]() : [["slot": 1, "pid": 4127, "cmd": "swift build", "where": "Larkspur", "secs": 212], ["slot": 2, "pid": 4388, "cmd": "npm test", "where": "Kite Lab", "secs": 47]],
            "untracked": [Any](), "locks": [Any](), "sims": [Any](),
            "placements": ["here": isLaptop ? 3 : 46, "there": isLaptop ? 21 : 0, "cloud": 0, "here_linux": 0, "there_linux": 0],
        ]
        if isLaptop { mac["battery"] = ["pct": Int(charge(0).percent.rounded()), "ac": false] }
        return mac
    }

    var macs: [String: Any] {
        ["reading": ["macs": both.map(reading),
                     "histories": Dictionary(uniqueKeysWithValues: both.map { m in
                         (m.key, (0..<60).reversed().map { i -> [Double] in
                             let age = Double(i) * 10
                             return [now - age, round(cpu(m, age)), round(gpu(m, age)), round(memory(m, age))]
                         })
                     })] as [String: Any],
         "updatedAt": now, "screenFailures": [String: String](), "liveAt": Dictionary(uniqueKeysWithValues: both.map { ($0.key, now) }),
         "readAt": Dictionary(uniqueKeysWithValues: both.map { ($0.key, now) })]
    }

    var macsHistory: [String: Any] {
        let ranges: [(minutes: Int, every: Double)] = [(10, 10), (30, 60), (120, 60), (720, 300), (1440, 600), (10080, 3600), (43200, 21600), (129_600, 86400), (262_080, 86400)]
        var long: [String: Any] = [:], average: [String: Any] = [:]
        for m in both {
            var rows: [String: [[Double]]] = [:], means: [String: Double] = [:]
            for r in ranges {
                let count = min(Int(Double(r.minutes) * 60 / r.every), r.every == 86400 ? 90 : .max) + 1, looks = r.every < 3600 ? 1 : 6
                let starts = steps(r.every, count)
                let list = starts.indices.map { step -> [Double] in
                    // A long step is the average of what it holds, up to the next one, and never of what hasn't happened yet.
                    let at = starts[step], length = (step + 1 < count ? starts[step + 1] : now) - at, each = (0..<looks).map { sample(m, max(0, now - at - length * (Double($0) + 0.5) / Double(looks))) }
                    return [at] + each[0].indices.map { i in round(each.reduce(0) { $0 + $1[i] } / Double(looks), 2) }
                }
                rows[String(r.minutes)] = list
                means[String(r.minutes)] = round(list.reduce(0) { $0 + $1[1] } / Double(list.count))
            }
            (long[m.key], average[m.key]) = (rows, means)
        }
        let at = Dictionary(uniqueKeysWithValues: both.map { ($0.key, now) })
        return ["long": long, "cpuAverage": average, "coveredDays": Dictionary(uniqueKeysWithValues: both.map { ($0.key, 90) }), "longAt": at,
                "longProblems": [String: String](), "hourlyAt": at]
    }

    // MARK: Battery

    /// The laptop's charge. It's off the charger from mid afternoon to the evening.
    private func charge(_ age: Double) -> (percent: Double, onBattery: Bool, charging: Bool) {
        let h = hour(age), days = daysAgo(age), perHour = 13.6 * (days == 0 ? 1 : 0.5 + 0.9 * chance(301, days)), off = 14.6, on = 18.5
        if h >= off, h < on { return (100 - (h - off) * perHour, true, false) }
        let low = 100 - (on - off) * perHour
        if h >= on, h < on + 2 { return (min(100, low + (100 - low) * (h - on) / 1.9), false, h < on + 1.9) }
        return (100, false, false)
    }

    private let usage = [("Safari", 2.9), ("Claude Code", 2.1), ("WindowServer", 1.2)]

    private func batterySample(_ age: Double) -> [String: Any] {
        let c = charge(age), draw = round(c.onBattery ? settled(7.4 + 4.8 * drift(302, age, every: 500), age, on: 9.8) : 11 + 13 * busy(age) * drift(303, age, every: 600))
        let share = draw / 9.8
        var s: [String: Any] = ["t": now - age, "pct": Int(c.percent.rounded()), "draw": draw, "batt": c.onBattery ? -draw : c.charging ? 31 : 0, "ac": !c.onBattery,
                                "top": usage.map { ["n": $0.0, "w": round($0.1 * share)] }]
        if !c.onBattery { s["adapter"] = 140 }
        return s
    }

    /// An hour, or a day, of the battery.
    private func batterySpan(_ from: Double, _ length: Double, looks: Int) -> [String: Any] {
        let held = min(length, now - from), each = (0..<looks).map { batterySample(max(0, now - from - held * (Double($0) + 0.5) / Double(looks))) }
        let draws = each.compactMap { $0["draw"] as? Double }, percents = each.compactMap { $0["pct"] as? Int }, off = each.filter { $0["ac"] as? Bool == false }.count
        return ["t": from, "draw": round(draws.reduce(0, +) / Double(looks)), "peak": round((draws.max() ?? 0) * 1.25), "low": percents.min() ?? 0, "high": percents.max() ?? 0,
                "last": percents.last ?? 0, "onBattery": round(Double(off) / Double(looks), 3), "short": 0]
    }

    /// Minutes left at the last 5 minutes' draw, as the Mac works it out.
    private var minutesLeft: Int {
        let draws = (0...30).compactMap { batterySample(Double($0) * 10)["draw"] as? Double }
        return Int((60 * charge(0).percent.rounded() * 11.9 / (draws.reduce(0, +) / Double(draws.count)) * 60 / 1000).rounded())
    }

    var battery: [String: Any] {
        let percent = Int(charge(0).percent.rounded())
        return [
            "reading": ["pct": percent, "external": false, "charging": false, "full": false, "remainingMAh": 6000 * percent / 100, "maxMAh": 6000, "designMAh": 6250,
                        "cycles": 84, "volts": 11.9, "amps": -0.82, "celsius": 30.4, "macMinutes": minutesLeft],
            "recent": (0..<60).reversed().map { batterySample(Double($0) * 10) }, "day": (0..<1440).reversed().map { batterySample(Double($0) * 60) },
            "week": steps(3600, 169).map { batterySpan($0, 3600, looks: 6) },
            "days": (0..<91).reversed().map { batterySpan(day($0), day($0 - 1) - day($0), looks: 48) },
            "updatedAt": now, "limit": 100, "gauging": false, "topUp": [String: Any](),
        ]
    }

    // MARK: the cards

    /// The four cards' numbers, each worked out from the same readings as its screen.
    var glance: [String: Any] {
        let eight = merges.filter { $0.age < 8 * 3600 }, groups = FleetDemo.bars.map { bar in perHour(eight.filter { $0.project == bar }, 8) }
            + [perHour(eight.filter { FleetDemo.rest.contains($0.project) }, 8)]
        let sessions = Dictionary(uniqueKeysWithValues: both.map { ($0.key, FleetDemo.working[$0.name] ?? 0) })
        func bar(_ a: Account) -> [String: Any] { ["used": a.used, "pace": round(a.pace), "full": false] }
        return [
            "v": 1,
            "quotas": ["at": now, "left_pct": Int((leftNow / Double(accounts.count)).rounded()), "pace": round(burn(1440) / band.ceiling, 2), "pace_level": burn(1440) < band.floor ? 1 : 0,
                       "dry": "lasts the week", "accounts": accounts.map(bar) + [bar(codex)], "main": accounts.count] as [String: Any],
            "pipeline": ["at": now, "last_hour": eight.filter { $0.age < 3600 }.count, "projects": FleetDemo.bars + ["Other"], "hours": (0..<8).map { h in groups.map { $0[h] } },
                         "sessions": sessions, "cloud": 0, "stuck": 0] as [String: Any],
            "macs": ["at": now, "macs": both.map { ["key": $0.key, "name": $0.name, "role": $0.role, "color": $0.color, "symbol": $0.symbol, "status": "calm",
                                                   "per_core": $0.perCore, "load_level": 0, "free_gb": $0.free, "free_level": 0, "mark": 0] }] as [String: Any],
            "battery": ["at": now, "mac": FleetDemo.laptop, "pct": Int(charge(0).percent.rounded()), "state": "battery", "minutes": minutesLeft, "level": 0],
        ]
    }
}
