import Foundation

/// Merges per local hour over the last 90 days, from the bundled `merges.py`: merged PRs in
/// each "prs" project, lands in every other project, by its name in `projects`.
/// The Pipeline popover's 7, 30 and 90-day ranges draw it; the 24-hour range keeps fleet.py's rolling hours.
struct MergeHistory: Codable, Equatable, Sendable {
    /// The first local midnight, in seconds since 1970.
    var start: Double
    var days: Int
    var repos: [String: [Int]]
    /// Each other project's commits per hour; `repos["Other"]` adds them up. Nil from a merges.py
    /// older than 2026-11-26.
    var projects: [String: [Int]]?
    /// Repos whose gh query failed for some day; their counts are short.
    var missing: [String]
    /// The time zone its days are in, the reading Mac's; nil from before 2026-12-26.
    var zone: String? = nil
    /// When each series with another Mac's lands in it was read, in seconds since 1970: the older of the two reads.
    var asOf: [String: Double]? = nil

    var startDate: Date { Date(timeIntervalSince1970: start) }

    /// The hour slot `date` falls in, counting from the first midnight.
    func slot(_ date: Date, calendar: Calendar = .current) -> Int {
        let day = calendar.days(from: startDate, to: date)
        return day * 24 + calendar.component(.hour, from: date)
    }

    /// The last `n` hours through the one in progress, oldest first.
    func hours(_ repo: String, last n: Int, now: Date = .now) -> [Int] {
        guard let all = repos[repo] ?? projects?[repo] else { return Array(repeating: 0, count: n) }
        let end = min(slot(now) + 1, all.count)
        let from = max(0, end - n)
        return Array(repeating: 0, count: n - (end - from)) + Array(all[from..<end])
    }

    /// The last `n` days through today, oldest first.
    func days(_ repo: String, last n: Int) -> [Int] {
        guard let all = repos[repo] ?? projects?[repo] else { return Array(repeating: 0, count: n) }
        let totals = stride(from: 0, to: all.count, by: 24).map { all[$0..<min($0 + 24, all.count)].reduce(0, +) }
        return Array(repeating: 0, count: max(0, n - totals.count)) + totals.suffix(n)
    }

    /// What the chart's bars over the last `n` days add up to: 168 hours for 7d, calendar days beyond. Seven calendar
    /// days would leave out up to a day the chart shows.
    func total(_ repo: String, last n: Int, now: Date = .now) -> Int {
        (n <= 7 ? hours(repo, last: n * 24, now: now) : days(repo, last: n)).reduce(0, +)
    }

    /// One day's 24 hours, midnight first; zeros outside the history.
    func day(_ repo: String, of date: Date, calendar: Calendar = .current) -> [Int] {
        let all = repos[repo] ?? projects?[repo] ?? []
        let first = slot(calendar.startOfDay(for: date), calendar: calendar)
        return (first..<first + 24).map { all.indices.contains($0) ? all[$0] : 0 }
    }

    /// The three series with the most in them, busiest first, then the rest added up as Other.
    /// A series named Other (a reading that doesn't name its projects) always goes into Other.
    static func topThree(_ series: [String: [Int]]) -> [(name: String, counts: [Int])] {
        let total = { (v: [Int]) in v.reduce(0, +) }
        let ranked = series.filter { $0.key != "Other" && total($0.value) > 0 }
            .sorted { (total($0.value), $1.key) > (total($1.value), $0.key) }
        let rest = ranked.dropFirst(3).map(\.value) + [series["Other"]].compactMap { $0 }
        let n = rest.map(\.count).max() ?? 0
        let other = (0..<n).map { i in rest.reduce(0) { $0 + ($1.indices.contains(i) ? $1[i] : 0) } }
        return ranked.prefix(3).map { ($0.key, $0.value) } + (total(other) > 0 ? [("Other", other)] : [])
    }

    static var script: String? { Bundle.main.path(forResource: "merges", ofType: "py") }

    /// About 25 seconds the first time on a Mac (90 days of gh queries), about a second after.
    static func read() async -> MergeHistory? {
        guard let script else { return nil }
        var h = await Readers.run("/usr/bin/python3", [script, "90"], timeout: 300)
            .flatMap { try? JSONDecoder().decode(MergeHistory.self, from: $0) }
        h?.zone = TimeZone.current.identifier
        return h
    }
}
