import Charts
import SwiftUI

/// One reading of the bundled blockers.py (`--fleet`): what held the sessions up each day, the sessions in each state
/// now, and what your replies did.
struct BlockersReading: Codable, Equatable {
    /// Session-hours in the hours the user was answering sessions. Compute is the hours builds waited to start, which
    /// fall inside working, so the chart takes them out of it (`queued` and `busy`).
    struct Day: Codable, Equatable {
        var day: String
        var working: Double
        var owner: Double
        var systems: Double
        var tokens: Double
        var compute: Double
        /// Unrounded session-hours of systems' and compute's time by cause (`causeGroups`). Nil from a reading saved
        /// before 2026-12-23.
        var causes: [String: Double]? = nil

        /// Builds' waits. blockers.py counts at most the sessions working; a reading saved before 2026-12-15 may hold more.
        var queued: Double { min(compute, working) }
        /// Working with no build waiting.
        var busy: Double { working - queued }
    }

    /// Sessions that exist now, by their last stage. Nil when ParaDev didn't list its workspaces.
    struct Now: Codable, Equatable {
        var working: Int
        var owner: Int
        var systems: Int
    }

    /// The four numbers to push down. A share is nil when nothing answered that kind of ask.
    struct Rates: Codable, Equatable {
        var rubberStamp: Double?
        var reviewCorrected: Double?
        var doneCorrected: Double?
        var nursing: Int

        enum CodingKeys: String, CodingKey {
            case rubberStamp = "rubber_stamp", reviewCorrected = "review_corrected", doneCorrected = "done_corrected", nursing
        }
    }

    struct Replies: Codable, Equatable {
        var week: Rates
        var prior: Rates
    }

    /// One clock hour or 10-minute slot, with a day's parts.
    struct Bin: Codable, Equatable {
        var start: Double
        var working: Double
        var owner: Double
        var systems: Double
        var tokens: Double
        var compute: Double
        var causes: [String: Double]? = nil

        var parts: Day {
            Day(day: "", working: working, owner: owner, systems: systems, tokens: tokens, compute: compute, causes: causes)
        }
    }

    /// One bar of the picked range: its parts, nil before the stage log began.
    struct Bar: Identifiable, Equatable {
        var start: Date
        var parts: Day?
        var id: Date { start }
    }

    /// One row of a category's breakdown over the picked range.
    struct Cause: Identifiable, Equatable {
        var name: String
        var hours: Double
        // An unread build can add time, or take an overlapping hold away from Load cap or Land queue.
        enum Bound { case lower, upper, either }
        var bound: Bound?
        var id: String { name }

        static let unknown = "Unknown cause"

        /// "39h", "45m", "<1m", "at least 2.1h", "about 2.1h", or "unknown" for none found in a partial read.
        var time: String {
            if bound == .lower || bound == .either, hours <= 0 { return "unknown" }
            // Round outward so a lower bound of 42 seconds never claims a full minute.
            if bound == .lower && hours < 1 / 60.0 { return ">0m" }
            let rounding: FloatingPointRoundingRule = bound == .lower ? .down : bound == .upper ? .up : .toNearestOrAwayFromZero
            let m = Int((hours * 60).rounded(rounding))
            let t = hours > 0 && m == 0 ? "<1m" : m < 60 ? "\(m)m" : Format.hours(rounding == .toNearestOrAwayFromZero ? hours * 60 : Double(m), rounding)
            switch bound {
            case .lower: return "at least \(t)"
            case .upper: return hours > 0 ? "up to \(t)" : t
            case .either: return "about \(t)"
            case nil: return t
            }
        }
    }

    /// The categories with a breakdown, each with its total and its causes' keys in blockers.py and names. The load cap
    /// moved from Compute to Systems on 2026-12-24 under a new key, so an older reading's shows as an unknown cause.
    static var causeGroups: [(name: String, total: KeyPath<Day, Double>, causes: [(key: String, name: String)])] {
        [("Systems", \.systems, [("queue", "Land queue"), ("loadcap", "Load cap"), ("failures", "API or login"), ("dialogs", "Dialogs")]),
         ("Compute", \.queued, [("build", "Build waits")])]
    }

    /// What to get more of, from the last few days (blockers.py `more_of`): which, never how much.
    struct More: Codable, Equatable {
        /// "owner", "systems", "tokens" or "compute".
        var pick: String
        /// "clear", "likely" or "close".
        var sure: String
        var days: Int
        /// Session-hours held up, by the same four names.
        var hours: [String: Double]
        /// Hours until every Claude account is spent at the usual pace, nil when a reset comes first.
        var dry: Double?
        /// Points an hour over the last 4 hours, and the most that lasts to the next reset.
        var burn: Double?
        var ceiling: Double?
        /// A source that didn't read.
        var unread: String?

        static let names = ["owner": "your time", "systems": "working systems", "tokens": "tokens", "compute": "compute"]
        static let parts = ["owner": "You", "systems": "Systems", "tokens": "Tokens", "compute": "Compute"]

        var title: String { "Most needed: \(Self.names[pick] ?? pick)" }
        var part: String { Self.parts[pick] ?? "" }
        var confidence: String {
            let next = hours.filter { $0.key != pick }.max { $0.value < $1.value }?.key
            return sure == "close" ? "close with \(next.flatMap { Self.names[$0] } ?? "the next")" : sure
        }

        /// Why: its share of the hours sessions were held up, or when the tokens run out.
        var why: String {
            if pick == "tokens", let dry { return "Every account is spent in about \(Int(dry.rounded())) h at the usual pace" }
            let all = hours.values.reduce(0, +)
            return "\(BlockersReading.percent(all > 0 ? (hours[pick] ?? 0) / all : nil)) of the hours sessions were held up, last \(days) days"
        }

        /// Tokens going faster than lasts to the next reset, while something else is needed most.
        var warning: String? {
            guard pick != "tokens", let burn, let ceiling, burn > ceiling else { return nil }
            guard ceiling > 0 else { return "Tokens next: every account is spent until a reset" }
            return "Tokens next: going \(max(1, Int(((burn / ceiling - 1) * 100).rounded())))% too fast to last until the next reset"
        }
    }

    /// Nil from a reading saved before 2026-12-19, or with nothing held up.
    var more: More? = nil
    var days: [Day]
    /// Nil from a reading saved before the range followed the picker.
    var hours: [Bin]? = nil
    var slots: [Bin]? = nil
    /// The stage log's first line, epoch seconds.
    var first: Double? = nil
    var now: Now?
    var replies: Replies?
    /// His batches of messages and the breaks between them (rhythm.py). Nil without a finished day to count.
    var rhythm: Rhythm? = nil
    var missing: [String]

    /// The last 7 finished days and the 7 before.
    struct Rhythm: Codable, Equatable {
        struct Week: Codable, Equatable {
            /// Days with a kept reading, 7 when none is unknown.
            var days: Int
            var messages: Int
            /// Batches a day, then the median batch and the median break between two, in minutes.
            var batches: Double
            var length: Double?
            var rest: Double?
            /// Messages a day in each clock hour from midnight.
            var hours: [Double]
        }

        var week: Week
        var prior: Week?
    }

    /// The picked range's bars, oldest first, nil when this reading has none at its grain.
    func bars(_ range: TimeRange) -> [Bar]? {
        let n = RangeGrain.count(range)
        // Without the stage log the script's rows are zeros, not readings.
        if missing.contains("stage log") { return bars(of: range, n).map { $0.map { Bar(start: $0.start, parts: nil) } } }
        return bars(of: range, n)
    }

    private func bars(of range: TimeRange, _ n: Int) -> [Bar]? {
        switch RangeGrain(range) {
        case .slot, .hour:
            // A bin that ended before the stage log began is unknown, not zero.
            let width: Double = RangeGrain(range) == .slot ? 600 : 3600
            guard let rows = RangeGrain(range) == .slot ? slots : hours, rows.count >= n else { return nil }
            return rows.suffix(n).map { row in
                Bar(start: Date(timeIntervalSince1970: row.start), parts: first.map { row.start + width > $0 } ?? true ? row.parts : nil)
            }
        case .day:
            // A reading with fewer days than the range (one saved before 2026-12-13 held 14) has no bars for it.
            guard days.count >= n else { return nil }
            let began = first.map { Calendar.current.startOfDay(for: Date(timeIntervalSince1970: $0)) }
            return days.suffix(n).compactMap { d in
                guard let start = RangeGrain.day(d.day) else { return nil }
                return Bar(start: start, parts: began.map { start >= $0 } ?? true ? d : nil)
            }
        }
    }

    /// The picked range's total of one part, nil without a known bar.
    func total(_ part: KeyPath<Day, Double>, over range: TimeRange) -> Double? {
        let known = (bars(range) ?? []).compactMap { $0.parts?[keyPath: part] }
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    /// The Macs whose build waits didn't read ("Atlas build waits"), so compute is a floor.
    var unreadBuilds: [String] { missing.filter { $0.hasSuffix("build waits") } }

    /// What of the land queue didn't read ("Atlas land queue", or "land sessions" for which session sent each), so
    /// its hours in systems are a floor.
    var unreadLands: [String] { missing.filter { $0.hasSuffix("land queue") || $0 == "land sessions" } }

    /// What didn't read of one category's waits. Unread builds count for Systems too, since they can take hours from it.
    func unread(_ category: String) -> [String] {
        switch category {
        case "Compute": unreadBuilds
        case "Systems": unreadLands + unreadBuilds
        default: []
        }
    }

    /// An unread wait's own hours can only grow. A build comes before the load cap and the land queue where they
    /// overlap, so unread builds can only take hours from those two.
    private func bound(_ cause: String) -> Cause.Bound? {
        switch cause {
        case "build": unreadBuilds.isEmpty ? nil : .lower
        case "queue" where !unreadLands.isEmpty: unreadBuilds.isEmpty ? .lower : .either
        case "queue", "loadcap": unreadBuilds.isEmpty ? nil : .upper
        default: nil
        }
    }

    /// A category's causes over the picked range, most hours first. Hours its bars don't explain (a row saved before the
    /// causes, or a cause this build doesn't know) come last as unknown, and a cause at zero shows only without them.
    /// Nil without a known bar, or when none of the category's hours has a cause.
    func causes(_ category: String, over range: TimeRange) -> [Cause]? {
        let known = (bars(range) ?? []).compactMap(\.parts)
        guard !known.isEmpty, let group = Self.causeGroups.first(where: { $0.name == category }) else { return nil }
        var rows = group.causes.map { c in
            Cause(name: c.name, hours: known.reduce(0) { $0 + max($1.causes?[c.key] ?? 0, 0) },
                  bound: bound(c.key))
        }
        let unknown = known.reduce(0.0) { sum, d in
            let rest = d[keyPath: group.total] - group.causes.reduce(0.0) { $0 + max(d.causes?[$1.key] ?? 0, 0) }
            // The totals are rounded to 0.01 h and the causes aren't.
            return sum + (rest > 0.0051 ? rest : 0)
        }
        let explained = rows.reduce(0.0) { $0 + $1.hours }
        guard explained > 0 || unknown == 0 else { return nil }
        rows.sort { $0.hours != $1.hours ? $0.hours > $1.hours : $0.name < $1.name }
        if unknown > 0 {
            rows.removeAll { $0.hours == 0 && $0.time != "unknown" }
            rows.append(Cause(name: Cause.unknown, hours: unknown))
        }
        return rows
    }

    /// The hours a full bar stands for: the longest cause drawn in either category, so a bar compares with every other. A
    /// bound has no bar (`CauseRows`), so it never sets the scale.
    /// As a share of its own category, Compute's one cause always filled its bar and looked longer than a bigger Systems
    /// one.
    func longestCause(over range: TimeRange) -> Double {
        Self.causeGroups.flatMap { causes($0.name, over: range) ?? [] }.filter { $0.bound == nil }.map(\.hours).max() ?? 0
    }

    /// Your share of the picked range's session-hours, of every part's hours.
    func ownerShare(over range: TimeRange) -> Double? { share(\.owner, over: range) }

    /// The stacked parts, bottom to top: working on the floor and him at the top, so in a bar of shares both start
    /// from an edge and compare across bars. Compute is its own band since 2026-12-15 (user: "Is
    /// compute the bottleneck or tokens the bottleneck?").
    static var parts: [(String, KeyPath<Day, Double>, Color)] {
        [("Working", \.busy, Theme.working.opacity(0.70)),
         ("Compute", \.queued, Theme.compute),
         ("Tokens", \.tokens, Theme.tokens),
         ("Systems", \.systems, Theme.redMark),
         ("You", \.owner, Theme.attention.opacity(0.66))]
    }

    static func color(_ name: String) -> Color { parts.first { $0.0 == name }?.2 ?? .secondary }

    /// Each part's share of the picked range's session-hours, nil without a known bar.
    func share(_ part: KeyPath<Day, Double>, over range: TimeRange) -> Double? {
        let all = Self.parts.compactMap { total($0.1, over: range) }.reduce(0, +)
        return all > 0 ? (total(part, over: range) ?? 0) / all : nil
    }

    static var script: String? { Bundle.main.path(forResource: "blockers", ofType: "py") }

    /// About 30 seconds: it reads every transcript of the last 14 days for the reply rates.
    static func read() async -> BlockersReading? {
        // A snapshot on a worker draws Laptop's reading: `FLEET_BLOCKERS_JSON=<file>` reads it instead of running.
        if let path = ProcessInfo.processInfo.environment["FLEET_BLOCKERS_JSON"] {
            return (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap { try? JSONDecoder().decode(BlockersReading.self, from: $0) }
        }
        guard let script else { return nil }
        return await Readers.run("/usr/bin/python3", [script, "--fleet"], timeout: 300)
            .flatMap { try? JSONDecoder().decode(BlockersReading.self, from: $0) }
    }

    /// "1.2k h", "84 h", "3.4 h".
    static func hours(_ h: Double) -> String {
        Format.thousands(h).map { $0 + " h" } ?? (h >= 10 ? "\(Int(h.rounded())) h" : String(format: "%.1f h", h))
    }

    static func percent(_ v: Double?) -> String { v.map { "\(Int(($0 * 100).rounded()))%" } ?? "–" }
}


/// The sessions waiting on the user now (blockers.py `--waiting`, about 3 seconds): the workspaces ParaDev's sidebar
/// shows on Quick, Grill or Review on every Mac, less Reviews over a day old, and when the longest of them stopped.
/// The Pipeline item draws it.
struct WaitingNow: Codable, Equatable {
    var count: Int
    var oldest: Double?
    /// When the count goes stale without a newer read, as blockers.py judges it: 10 minutes after the oldest reading of
    /// an online Mac in it.
    var until: Double?
    /// The Macs ParaDev couldn't list whose last reading stands (asleep, so nothing on them moves), and its time.
    var held: [String: Double]?
    /// Whether what's new since he left makes a batch. Nil when a Mac's last-prompt mark didn't read.
    var batch: Batch? = nil
    /// One workspace in the popover's Workspaces: its stage ("grill", "running", ...; nil with
    /// none), about when it got there (nil when ParaDev's time didn't read), and its name.
    struct Workspace: Codable, Equatable {
        var stage: String?
        var since: Double?
        var name: String
        /// ParaDev's id, which a tap on the phone opens. Nil for one that couldn't be a link's.
        var id: String? = nil
        // What the phone's list draws besides (WaitingPart.swift); each nil when it didn't read, or before 2026-12-31.
        /// The name without its priority mark, stage icon and countdown. The popover shows `name`.
        var title: String? = nil
        var project: String? = nil
        var projectID: String? = nil
        /// "urgent" or "high", from the mark before the name.
        var priority: String? = nil
        var created: Double? = nil
        /// When a run said it would be done.
        var due: Double? = nil

        enum CodingKeys: String, CodingKey { case stage, since, name, id, title, project, projectID = "project_id", priority, created, due }

        /// Whether it waits on him as the count reads it: a Review over a day old doesn't (blockers.py's STALE_REVIEW).
        func onYou(now: Double) -> Bool {
            stage == "review" ? since.map { now - $0 < WaitingNow.staleReview } ?? true : stage == "grill" || stage == "quick"
        }
    }

    static let staleReview: TimeInterval = 86400

    /// One Mac's list and when it was read (held while the Mac sleeps), or both nil when it has none: unread, or held
    /// from before the lists, so its workspaces read as unknown, not as none.
    struct MacWorkspaces: Codable, Equatable {
        var name: String
        var at: Double?
        var workspaces: [Workspace]?
        /// True for a Mac hosts.json keeps sessions off. With no workspaces it reads "builds only", since "idle" beside
        /// a Mac busy with builds was wrong.
        var buildsOnly: Bool? = nil
        /// True when this read of the Mac failed, so its list is from `at`.
        var held: Bool? = nil
        /// An unread Mac's last list, too old for the popover, which says the Mac is unread. The phone shows it with its age.
        var last: Last? = nil

        struct Last: Codable, Equatable {
            var at: Double
            var workspaces: [Workspace]
        }

        enum CodingKeys: String, CodingKey { case name, at, workspaces, buildsOnly = "builds_only", held, last }

        /// What an empty list says in place of a count.
        var none: String { buildsOnly == true ? "builds only" : "idle" }
    }

    /// What came to wait on him since he last typed to a session (blockers.py's `batch_now`). It only shows: no
    /// notification until a week of it says what a useful threshold is.
    struct Batch: Codable, Equatable {
        var since: Double
        var new: Int
        var ready: Bool
        /// About when the next batch will be ready, nil once it is or with nothing coming.
        var readyAt: Double?

        enum CodingKeys: String, CodingKey { case since, new, ready, readyAt = "ready_at" }

        /// The silence that ends a batch, rhythm.py's BATCH_GAP.
        static let gap: TimeInterval = 1200

        func working(now: Date = .now) -> Bool { now.timeIntervalSince1970 - since < Self.gap }

        /// "in ~40m" to the nearest 10 minutes, since the forecast is off by about that much, or "soon" once that
        /// time has come.
        func about(now: Date = .now) -> String? {
            readyAt.map { t in
                let left = ((t - now.timeIntervalSince1970) / 600).rounded() * 600
                return left > 0 ? "in ~" + Format.span(hours: left / 3600) : "soon"
            }
        }

        /// The open section's line. Ready wins over working, so a batch that fills while he works still says so.
        func line(now: Date = .now) -> String {
            let came = "\(new) new in \(Format.age(since, now: now))"
            if ready { return "Batch ready: \(came)" }
            if working(now: now) { return "In a batch now" }
            return came + (about(now: now).map { ", next batch \($0)" } ?? ", none coming")
        }

        /// The closed header's part, nil while he works.
        func short(now: Date = .now) -> String? {
            ready ? "batch ready" : working(now: now) ? nil : about(now: now).map { "batch \($0)" }
        }
    }

    /// An hour on him turns the item's waiting dot amber.
    static let lateAfter: TimeInterval = 3600

    func late(now: Date = .now) -> Bool { oldest.map { now.timeIntervalSince1970 - $0 >= Self.lateAfter } ?? false }

    /// A missed read or two says nothing.
    static let ordinary: TimeInterval = 600

    func fresh(now: Date = .now) -> Bool { until.map { now.timeIntervalSince1970 < $0 } ?? false }

    /// "Atlas read 3h ago" for each Mac held longer than an ordinary missed read, or "Atlas 3h old" for a header.
    func heldLines(now: Date = .now, short: Bool = false) -> [String] {
        (held ?? [:]).sorted { $0.key < $1.key }.compactMap { name, at in
            let age = MacsView.ago(now.timeIntervalSince1970 - at)
            return now.timeIntervalSince1970 - at < Self.ordinary ? nil : short ? "\(name) \(age) old" : "\(name) read \(age) ago"
        }
    }

    /// What one read came to: the count, or the Macs (or "ParaDev") that left it unknown.
    enum Read: Equatable {
        case now(WaitingNow), unknown([String])

        var known: WaitingNow? { if case .now(let w) = self { w } else { nil } }

        /// The Macs its warnings name: a Mac held under an ordinary missed read gets none.
        func macs(now: Date = .now) -> [String] {
            switch self {
            case .now(let w): (w.held ?? [:]).filter { now.timeIntervalSince1970 - $0.value >= WaitingNow.ordinary }.keys.sorted()
            case .unknown(let macs): macs
            }
        }

        /// Whether blockers.py judged a Mac uncountable, past its own hold, rather than the read itself failing.
        var judged: Bool {
            if case .unknown(let macs) = self { !macs.isEmpty && !macs.contains("blockers.py") && !macs.contains("ParaDev") } else { false }
        }

        /// What the popover warns of: the Macs whose last reading stands, or the ones that left the count unknown.
        func warnings(now: Date = .now, short: Bool = false) -> [String] {
            switch self {
            case .now(let w): w.heldLines(now: now, short: short)
            case .unknown(let macs): macs.isEmpty ? [] : ["\(macs.joined(separator: ", ")) not listed"]
            }
        }
    }

    static func parse(_ data: Data?) -> Read {
        struct Printed: Decodable { var count: Int?, oldest: Double?, until: Double?, held: [String: Double]?, batch: Batch?, missing: [String]? }
        guard let data, let p = try? JSONDecoder().decode(Printed.self, from: data) else { return .unknown(["blockers.py"]) }
        guard let count = p.count else { return .unknown(p.missing ?? []) }
        return .now(WaitingNow(count: count, oldest: p.oldest, until: p.until, held: p.held, batch: p.batch))
    }

    /// The same read's workspace lists, each Mac ParaDev listed now or held, also when another Mac left the count
    /// unknown; nil when it printed none (a failed read, or a blockers.py older than the lists).
    static func lists(_ data: Data?) -> [MacWorkspaces]? {
        struct Printed: Decodable { var macs: [MacWorkspaces]?, held: [String: Double]? }
        guard let p = data.flatMap({ try? JSONDecoder().decode(Printed.self, from: $0) }) else { return nil }
        return p.macs?.map { mac in
            var mac = mac
            if p.held?[mac.name] != nil { mac.held = true }
            return mac
        }
    }

    /// blockers.py --waiting's output, nil without the script.
    static func run() async -> Data? {
        guard let script = BlockersReading.script else { return nil }
        return await Readers.run("/usr/bin/python3", [script, "--waiting"], timeout: 60)
    }
}

/// Only the first three keys can fail a list. A later one that doesn't read is nil, so it never costs the popover its rows.
extension WaitingNow.Workspace {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String? { try? c.decodeIfPresent(String.self, forKey: key) }
        func time(_ key: CodingKeys) -> Double? { try? c.decodeIfPresent(Double.self, forKey: key) }
        self.init(stage: try c.decodeIfPresent(String.self, forKey: .stage), since: try c.decodeIfPresent(Double.self, forKey: .since),
                  name: try c.decode(String.self, forKey: .name), id: text(.id).flatMap { Self.linkable($0) ? $0 : nil },
                  title: text(.title), project: text(.project), projectID: text(.projectID), priority: text(.priority),
                  created: time(.created), due: time(.due))
    }

    /// Whether an id can go in a link: `^[A-Za-z0-9_-]{1,128}$`, as the phone checks it (FleetPhoneKit's AppLink). By bytes,
    /// since a regular expression's `$` also matches before a last line break.
    static func linkable(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy { b in
            (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) || b == 0x5F || b == 0x2D
        }
    }
}

/// What to get more of, how sure that is, and why.
struct MoreRow: View {
    var more: BlockersReading.More

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Circle().fill(BlockersReading.color(more.part)).frame(width: 7, height: 7)
                Text(more.title).font(.callout.weight(.semibold))
                Text(more.confidence).font(.caption).foregroundStyle(.secondary)
            }
            Text(more.why).font(.caption).foregroundStyle(.secondary)
            if let w = more.warning { Text(w).font(.caption).foregroundStyle(Theme.amber) }
            if let u = more.unread { Text("\(u.prefix(1).uppercased() + u.dropFirst()): unknown").font(.caption).foregroundStyle(Theme.amber) }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}


/// Systems' and compute's hours by cause under the legend, most first, each bar its share of the category.
struct CauseRows: View {
    var reading: BlockersReading
    var range: TimeRange
    @Environment(\.popoverWiden) private var widen

    var body: some View {
        // One grid and one scale, so both categories' bars compare.
        let longest = reading.longestCause(over: range)
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
            ForEach(BlockersReading.causeGroups, id: \.name) { g in
                let color = BlockersReading.color(g.name)
                if g.name != BlockersReading.causeGroups.first?.name { Divider() }
                title(g.name, color)
                ForEach(reading.causes(g.name, over: range) ?? []) { row($0, color, longest) }
            }
        }
        .font(.caption).monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func title(_ name: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(name).fontWeight(.semibold).foregroundStyle(color).accessibilityAddTraits(.isHeader)
            if reading.causes(name, over: range) == nil { Text("causes unknown").foregroundStyle(.secondary) }
            if !reading.unread(name).isEmpty {
                Text("\(reading.unread(name).joined(separator: ", ")) unread").foregroundStyle(Theme.amber)
            }
        }
    }

    private func row(_ c: BlockersReading.Cause, _ color: Color, _ longest: Double) -> some View {
        GridRow {
            Text(c.name).frame(minWidth: 84 * widen, alignment: .leading).accessibilityHidden(true)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.track)
                    // A few minutes beside days still shows as a dot.
                    if c.bound == nil, c.hours > 0 { Capsule().fill(color).frame(width: max(g.size.height, g.size.width * c.hours / longest)) }
                }
            }
            .frame(height: 5)
            .opacity(c.bound == nil ? 1 : 0) // Shares can shift in either direction when a worker returns.
            .accessibilityHidden(true)
            Text(c.time).foregroundStyle(c.time == "unknown" ? .secondary : .primary).lineLimit(1).fixedSize()
                .frame(minWidth: 64 * widen, alignment: .trailing).gridColumnAlignment(.trailing)
                .accessibilityLabel("\(c.name), \(c.time)")
        }
    }
}

/// The open Blockers section: who holds the sessions now, the picked range's slots, hours or days stacked by what
/// held them as shares of each bar, and the reply rates against the week before. A bar is 100% since 2026-12-15: an
/// hours axis left the plot's top half empty, and the daily total barely moves (user:
/// "less wasted space and easier to see comparisons over time"). The legend keeps the hours.
struct BlockersPanel: View {
    var reading: BlockersReading
    var range: TimeRange
    /// The menu bar item's count, or that it's unknown, so the two agree; nil on the phone, which shows the reading's own.
    var waiting: WaitingNow.Read? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let m = reading.more { MoreRow(more: m) }
            VStack(alignment: .leading, spacing: 4) {
                now
                if let b = waiting?.known?.batch {
                    Text(b.line()).font(.caption.weight(b.ready ? .semibold : .regular)).monospacedDigit()
                        .foregroundStyle(b.ready ? Theme.green : .secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text("Last \(range.label), share of session-hours while you were active").font(.caption2).foregroundStyle(.secondary)
                if (reading.bars(range) ?? []).isEmpty {
                    Text("No \(range.label) rows in this reading yet").font(.caption2).foregroundStyle(.secondary).frame(height: 100)
                } else {
                    chart
                }
            }
            legend
            // Without rows for this range the chart's place already says so.
            if !(reading.bars(range) ?? []).isEmpty { CauseRows(reading: reading, range: range) }
            rates
            if let r = reading.rhythm { RhythmRows(rhythm: r) }
        }
    }

    @ViewBuilder private var now: some View {
        let owner = waiting.map { $0.known?.count } ?? reading.now?.owner
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                if let owner { count(owner, "waiting on you", BlockersReading.color("You")) }
                if let n = reading.now {
                    count(n.working, "working", BlockersReading.color("Working"))
                    count(n.systems, "stopped on systems", BlockersReading.color("Systems"))
                }
            }
            ForEach(unknown(owner) + (waiting?.warnings() ?? []), id: \.self) {
                Text($0).font(.caption).foregroundStyle(Theme.amber)
            }
        }
    }

    /// Which counts are unknown. A Mac whose stage log didn't read may hold sessions in any state, so blockers.py sends
    /// no counts then.
    private func unknown(_ owner: Int?) -> [String] {
        // Unread build waits leave only compute short, never these counts.
        let why = reading.missing.filter { $0 != "ParaDev" && !reading.unreadBuilds.contains($0) }
        let because = why.isEmpty ? "ParaDev didn't list its workspaces" : "\(why.joined(separator: ", ")) unread"
        guard waiting != nil else { return reading.now == nil ? ["Sessions now: unknown, \(because)"] : [] }
        return (owner == nil ? ["Waiting on you: unknown"] : []) + (reading.now == nil ? ["Working and stopped: unknown, \(because)"] : [])
    }

    private func count(_ n: Int, _ label: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(n)").font(.caption.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    private struct Segment: Identifiable {
        var start: Date
        var part: String
        /// Percent of its bar's session-hours.
        var share: Double
        var id: String { "\(start.timeIntervalSince1970)-\(part)" }
    }

    private var segments: [Segment] {
        (reading.bars(range) ?? []).flatMap { b -> [Segment] in
            guard let d = b.parts else { return [] }
            let all = BlockersReading.parts.reduce(0) { $0 + d[keyPath: $1.1] }
            // A bar with no session-hours (an hour he wasn't answering) stays empty, not 0 of 0.
            guard all > 0 else { return [] }
            return BlockersReading.parts.map { Segment(start: b.start, part: $0.0, share: d[keyPath: $0.1] / all * 100) }
        }
    }

    private var chart: some View {
        let bars = reading.bars(range) ?? [], every = RangeGrain.labelEvery(range)
        let keys = Dictionary(uniqueKeysWithValues: bars.map { ($0.start, RangeGrain.label($0.start, range) + "|\($0.start.timeIntervalSince1970)") })
        let shown = bars.indices.filter { ($0 - (bars.count - 1)) % every == 0 }.compactMap { keys[bars[$0].start] }
        let segments = segments
        let stacked = Set(segments.map(\.start)).sorted()
        return Chart {
            ForEach(segments) { s in
                BarMark(x: .value("When", keys[s.start] ?? ""), y: .value("Share", s.share), width: .ratio(0.8))
                    .foregroundStyle(by: .value("Part", s.part))
            }
            .stackCorners {
                ForEach(stacked, id: \.self) { start in
                    BarMark(x: .value("When", keys[start] ?? ""), yStart: .value("Share", 0.0), yEnd: .value("Share", 100.0), width: .ratio(0.8))
                        .barCorners()
                }
            }
        }
        // Every bar keeps its place, an unknown one (before the stage log began) as a gap.
        .chartXScale(domain: bars.compactMap { keys[$0.start] })
        .chartForegroundStyleScale(domain: BlockersReading.parts.map(\.0), range: BlockersReading.parts.map(\.2))
        .chartLegend(.hidden)
        .chartYScale(domain: 0.0...100.0)
        .chartYAxis {
            AxisMarks(position: .leading, values: [0.0, 50.0, 100.0]) { v in
                AxisGridLine().foregroundStyle(Theme.track)
                AxisValueLabel { Text("\(Int(v.as(Double.self) ?? 0))%").font(.caption2) }
            }
        }
        .chartXAxis {
            // A category axis labels every bar whatever values it's given, so the label itself skips the others.
            AxisMarks(values: shown) { v in
                AxisValueLabel {
                    if let key = v.as(String.self), shown.contains(key) { Text(key.split(separator: "|").first.map(String.init) ?? "").font(.caption2) }
                }
            }
        }
        .frame(height: 100)
        // The 100% label sits on the plot's top edge, so it needs room under the caption above.
        .padding(.top, 5)
    }

    /// Each part's share and total over the picked range: "Working 34% · 715 h".
    private var legend: some View {
        let hours = { (name: String, part: KeyPath<BlockersReading.Day, Double>) in
            guard let h = reading.total(part, over: range) else { return "–" }
            return (reading.unread(name).isEmpty ? "" : "partial ") + "\(BlockersReading.percent(reading.share(part, over: range))) · \(BlockersReading.hours(h))"
        }
        let item = { (name: String, part: KeyPath<BlockersReading.Day, Double>, color: Color) in
            HStack(spacing: 3) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text("\(name) \(hours(name, part))").foregroundStyle(.secondary).lineLimit(1)
            }
            .fixedSize()
        }
        let parts = BlockersReading.parts
        // One row when the five fit, else working and compute on a row above the three waits, never a shrunk name.
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 9) { ForEach(parts, id: \.0) { item($0.0, $0.1, $0.2) } }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 9) { ForEach(parts.prefix(2), id: \.0) { item($0.0, $0.1, $0.2) } }
                HStack(spacing: 9) { ForEach(parts.dropFirst(2), id: \.0) { item($0.0, $0.1, $0.2) } }
            }
        }
        .font(.caption2).monospacedDigit()
    }

    /// The four reply rates: the last 7 days over the 7 before.
    @ViewBuilder private var rates: some View {
        if let r = reading.replies {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                GridRow {
                    Text("Your replies").gridColumnAlignment(.leading)
                    Text("just yes")
                    Text("Review fixed")
                    Text("Done fixed")
                    Text("nursing msgs")
                }
                .font(.caption2).foregroundStyle(.secondary)
                GridRow {
                    Text("last 7 days").font(.caption).foregroundStyle(.secondary)
                    rate(BlockersReading.percent(r.week.rubberStamp))
                    rate(BlockersReading.percent(r.week.reviewCorrected))
                    rate(BlockersReading.percent(r.week.doneCorrected))
                    rate("\(r.week.nursing)")
                }
                GridRow {
                    Text("7 before").font(.caption2).foregroundStyle(.secondary)
                    Text(BlockersReading.percent(r.prior.rubberStamp))
                    Text(BlockersReading.percent(r.prior.reviewCorrected))
                    Text(BlockersReading.percent(r.prior.doneCorrected))
                    Text("\(r.prior.nursing)")
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
            .monospacedDigit()
        }
    }

    private func rate(_ s: String) -> some View { Text(s).font(.caption.weight(.semibold)) }
}

/// His batches a day, the median batch and break against the week before, and his messages by clock hour
///.
struct RhythmRows: View {
    var rhythm: BlockersReading.Rhythm

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                GridRow {
                    Text("Your batches").gridColumnAlignment(.leading)
                    Text("a day")
                    Text("each")
                    Text("break between")
                }
                .font(.caption2).foregroundStyle(.secondary)
                row(Self.label("last 7 days", rhythm.week), rhythm.week, .caption, bold: true)
                if let p = rhythm.prior { row(Self.label("7 before", p), p, .caption2, bold: false) }
            }
            .monospacedDigit()
            VStack(alignment: .leading, spacing: 2) {
                Text("Your messages by hour" + (Self.peak(rhythm.week.hours).map { ", most at \($0)" } ?? "")).font(.caption2).foregroundStyle(.secondary)
                hours
            }
        }
    }

    private func row(_ name: String, _ w: BlockersReading.Rhythm.Week, _ font: Font, bold: Bool) -> some View {
        let cells = [String(format: "%.0f", w.batches), Self.minutes(w.length), Self.minutes(w.rest)]
        return GridRow {
            Text(name).foregroundStyle(.secondary)
            ForEach(Array(cells.enumerated()), id: \.offset) { _, c in
                Text(c).fontWeight(bold ? .semibold : .regular).foregroundStyle(bold ? .primary : .secondary)
            }
        }
        .font(font)
    }

    /// "last 7 days", or "5 of last 7 days" with days Leverage didn't keep.
    static func label(_ name: String, _ w: BlockersReading.Rhythm.Week) -> String { w.days == 7 ? name : "\(w.days) of \(name)" }

    /// "4pm (38 a day)", the busiest clock hour, so the bars have a scale. Nil with no messages.
    static func peak(_ hours: [Double]) -> String? {
        guard let i = hours.indices.max(by: { hours[$0] < hours[$1] }), hours[i] > 0 else { return nil }
        return "\((i + 11) % 12 + 1)\(i < 12 ? "am" : "pm") (\(String(format: "%.0f", hours[i])) a day)"
    }

    static func minutes(_ m: Double?) -> String { m.map { "\(Int($0.rounded()))m" } ?? "–" }

    private var hours: some View {
        let h = rhythm.week.hours, peak = max(h.max() ?? 0, 0.1)
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(h.enumerated()), id: \.offset) { i, v in
                VStack(spacing: 2) {
                    BarShape().fill(v > 0 ? BlockersReading.color("You") : Theme.track)
                        .frame(height: max(1, 28 * v / peak))
                    // A label every 6 hours, wider than its bar.
                    Text(i % 6 == 0 ? ["12a", "6a", "12p", "6p"][i / 6 % 4] : " ").font(.system(size: 9)).foregroundStyle(.secondary)
                        .fixedSize().frame(width: 8)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 42, alignment: .bottom)
    }
}
