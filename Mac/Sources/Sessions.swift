import SwiftUI
import Foundation

/// Who started a session, as the Sessions chart splits them: the user at a terminal, a subagent a session
/// spawned, a headless run (`claude -p`, the Agent SDK, `codex exec`) an agent or a script started (on
/// November 23 one agent polling cloud logs started 148 in an hour), or a Claude Code cloud session.
/// The raw values are starts.py's.
enum SessionKind: Int, CaseIterable, Sendable, Codable, CodingKeyRepresentable {
    case yours = 0, headless = 1, subagent = 2, cloud = 3

    /// Bottom up, as the chart stacks them.
    static let stack: [SessionKind] = [.yours, .subagent, .headless, .cloud]

    var label: String {
        switch self {
        case .yours: "Yours"
        case .subagent: "Subagents"
        case .headless: "Headless"
        case .cloud: "Cloud"
        }
    }

    var color: Color {
        if let c = Self.overrides[self] { return c }
        // Brightest for what matters most: Yours, then Subagents, Cloud, Headless. Headless was grey, then mint, that day.
        return switch self {
        case .yours: Theme.attention
        case .subagent: Theme.subagent.opacity(0.8)
        case .cloud: Theme.unattended
        case .headless: Theme.unattended.opacity(0.6)
        }
    }

    /// `defaults write <bundle id> sessionColors "yours=yellow,headless=blue@0.5"` overrides a kind's color by
    /// hosts.json color name, with an opacity after @, for trying a palette in snapshots.
    static var overrides: [SessionKind: Color] {
        var out: [SessionKind: Color] = [:]
        for pair in (UserDefaults.standard.string(forKey: "sessionColors") ?? "").split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2, let k = allCases.first(where: { $0.label.lowercased().hasPrefix(kv[0].lowercased()) }) else { continue }
            let spec = kv[1].split(separator: "@", maxSplits: 1).map(String.init)
            out[k] = Color(nsColor: MacsItem.hostColor(spec[0])).opacity(spec.count > 1 ? Double(spec[1]) ?? 1 : 1)
        }
        return out
    }

    /// Yours shows your sessions and the cloud's; All adds subagents and headless runs.
    static func shown(all: Bool) -> [SessionKind] { all ? stack : [.yours, .cloud] }
}

/// A session started on one of the Macs, or in the cloud.
struct SessionStart: Equatable, Sendable, Codable {
    var at: Date
    var kind: SessionKind
    /// The Mac's hosts.json label, or the name it reported when none matched.
    var mac: String = ""

    /// Starts in one order, by time, kind and Mac, each time in whole seconds, so two copies of a reading hold equal
    /// lists.
    static func canonical(_ starts: [SessionStart]) -> [SessionStart] {
        starts.map { SessionStart(at: Date(timeIntervalSince1970: $0.at.timeIntervalSince1970.rounded(.down)), kind: $0.kind, mac: $0.mac) }
            .sorted { ($0.at, $0.kind.rawValue, $0.mac) < ($1.at, $1.kind.rawValue, $1.mac) }
    }
}

/// What the starts leave out of Codex's sessions: the Macs whose Codex wasn't read, by name, the sessions in no count
/// on the others together, and what each Mac couldn't read.
struct CodexStarts: Equatable, Sendable, Codable {
    var unread: [String] = []
    var unsorted = 0
    var errors: [String: String] = [:]
}

/// One Mac's `starts.py` output: a start hour, kind, short session id and size per session.
struct SessionReading: Decodable, Sendable {
    var host: String
    var at: [Int]
    var kind: [Int]
    var id: [String]
    var kb: [Int]
    /// Codex's sessions that are in no count, nil when none of them could be read, and what didn't read.
    var codex_unsorted: Int? = nil
    var codex_error: String? = nil

    static var script: String? { Bundle.main.path(forResource: "starts", ofType: "py") }

    /// Every Mac's sessions, a session on two Macs counted once. A Mac set up from another holds copies of
    /// its transcripts with their birth times, so the larger copy, where the session went on, gets it;
    /// on a tie, the earlier reading (this Mac first).
    static func merge(_ readings: [SessionReading], hosts: [Host]) -> [SessionStart] {
        var best: [String: (kb: Int, start: SessionStart)] = [:]
        var order: [String] = []
        for r in readings {
            let mac = Host.this(hosts, names: [r.host])?.name ?? r.host
            for i in r.at.indices where i < r.kind.count && i < r.id.count && i < r.kb.count {
                if let b = best[r.id[i]], b.kb >= r.kb[i] { continue }
                if best[r.id[i]] == nil { order.append(r.id[i]) }
                best[r.id[i]] = (r.kb[i], SessionStart(at: Date(timeIntervalSince1970: Double(r.at[i]) * 3600),
                                                       kind: SessionKind(rawValue: r.kind[i]) ?? .yours, mac: mac))
            }
        }
        return order.compactMap { best[$0]?.start }
    }

    /// What the readings of `hosts` leave out of Codex's sessions. A Mac that gave none is unread too.
    static func missed(_ readings: [SessionReading], hosts: [Host]) -> CodexStarts {
        var out = CodexStarts(unread: Host.silent(hosts, answered: readings.map(\.host)))
        for r in readings {
            let mac = Host.this(hosts, names: [r.host])?.name ?? r.host
            out.errors[mac] = r.codex_error
            if let n = r.codex_unsorted { out.unsorted += n } else { out.unread.append(mac) }
        }
        return out
    }

    /// Every Mac's starts, the hosts.json names of the Macs that answered, and what's left out of Codex's; nil when
    /// none answered.
    static func read(since: Date) async -> (starts: [SessionStart], macs: [String], codex: CodexStarts)? {
        guard let script else { return nil }
        let readings = await Readers.onEveryMac(script, args: [String(Int(since.timeIntervalSince1970))] + LiveStore.rollout)
            .compactMap { try? JSONDecoder().decode(SessionReading.self, from: $0) }
        guard !readings.isEmpty else { return nil }
        let hosts = Host.all()
        return (SessionStart.canonical(merge(readings, hosts: hosts)), readings.map { Host.this(hosts, names: [$0.host])?.name ?? $0.host },
                missed(readings, hosts: hosts))
    }
}

/// Sessions started in each hour of the last 7 days, by kind.
struct SessionHours: Equatable, Sendable, Codable {
    var days: [Date]
    /// Each kind's grid, a row per day and a column per hour.
    var counts: [SessionKind: [[Int]]]

    var mine: [[Int]] { counts[.yours] ?? [] }

    /// The kinds in `kinds` added together, hour by hour.
    func sum(_ kinds: [SessionKind]) -> [[Int]] {
        days.indices.map { d in (0..<24).map { h in kinds.reduce(0) { $0 + (counts[$1]?[d][h] ?? 0) } } }
    }

    static func from(_ starts: [SessionStart], now: Date, calendar cal: Calendar = .current) -> SessionHours {
        let today = cal.startOfDay(for: now)
        let days = (0..<7).map { cal.date(byAdding: .day, value: $0 - 6, to: today)! }
        var counts = Dictionary(uniqueKeysWithValues: SessionKind.allCases.map { ($0, Array(repeating: Array(repeating: 0, count: 24), count: 7)) })
        for s in starts {
            guard let d = days.firstIndex(where: { cal.isDate(s.at, inSameDayAs: $0) }) else { continue }
            counts[s.kind]![d][cal.component(.hour, from: s.at)] += 1
        }
        return SessionHours(days: days, counts: counts)
    }
}

/// Sessions started each day, by kind, in whole weeks from the week of the first transcript through this
/// one, at most `weeks` of them: the columns of the heat map.
struct SessionDays: Equatable, Sendable, Codable {
    /// The first day of the first week.
    var first: Date
    /// Today's index; the days after it in this week are left blank.
    var today: Int
    var counts: [SessionKind: [Int]]
    /// The time zone its days are in, the reading Mac's; nil from before 2026-12-26.
    var zone: String? = nil

    var weeks: Int { (counts[.yours]?.count ?? 0) / 7 }

    /// The kinds in `kinds` added together, day by day.
    func sum(_ kinds: [SessionKind]) -> [Int] {
        let n = counts[.yours]?.count ?? 0
        return (0..<n).map { i in kinds.reduce(0) { $0 + (counts[$1]?[i] ?? 0) } }
    }

    /// The 7-day average of `kinds`' starts a day over the last `shown` days. It counts from the first day with a start
    /// of any kind: before it nothing was kept, and a day with only other kinds is a real zero.
    func average(_ kinds: [SessionKind], shown: Int) -> [RollingAverage.Point] {
        guard today >= 0, let kept = sum(SessionKind.allCases).firstIndex(where: { $0 > 0 }), kept <= today else { return [] }
        return RollingAverage.points(sum(kinds)[kept...today].map(Double.init), window: RollingAverage.days, shown: shown)
    }

    /// `kinds`' starts by the end of today (RestOfDay). Starts are kept by the hour, so they're counted by clock hour
    /// from this reading's own midnights, which on the phone are the Mac's. Nil without 7 kept days before today.
    /// `read` is when the starts were read: what usually starts since then counts as still to come.
    func projected(_ kinds: [SessionKind], starts: [SessionStart], read: Date? = nil, now: Date = .now) -> Double? {
        let back = RollingAverage.days, at = min(now, read ?? now)
        guard zone != nil, today >= back, let kept = sum(SessionKind.allCases).firstIndex(where: { $0 > 0 }), kept <= today - back else { return nil }
        let midnights = (today - back...today + 1).map { date($0) }
        guard at >= midnights[back], now < midnights[back + 1] else { return nil }
        let cal = calendar, hour = cal.component(.hour, from: at)
        var hours = Array(repeating: 0.0, count: back * 24 + hour + 1)
        for s in starts where kinds.contains(s.kind) && s.at >= midnights[0] && s.at <= now {
            guard let day = midnights.lastIndex(where: { $0 <= s.at }) else { continue }
            hours[min(day * 24 + cal.component(.hour, from: s.at), hours.count - 1)] += 1
        }
        // The feed sends only the last days' starts. A day with fewer than its count would read as a quiet one.
        let counted = sum(kinds)
        guard (0..<back).allSatisfy({ d in Int(hours[(d * 24)..<(d * 24 + 24)].reduce(0, +)) == counted[today - back + d] }) else { return nil }
        return RestOfDay.project(hours: hours, hour: hour, minute: cal.component(.minute, from: at))
    }

    /// Starts of `kind` over the last `days` days through today.
    func total(_ kind: SessionKind, days: Int) -> Int {
        guard let c = counts[kind], today >= 0 else { return 0 }
        return c[max(0, today - days + 1)...today].reduce(0, +)
    }

    static func from(_ starts: [SessionStart], now: Date, weeks: Int = 26, calendar cal: Calendar = .current) -> SessionDays {
        let day = cal.startOfDay(for: now)
        let thisWeek = cal.dateInterval(of: .weekOfYear, for: day)?.start ?? day
        var first = cal.date(byAdding: .weekOfYear, value: 1 - weeks, to: thisWeek)!
        if let earliest = starts.map(\.at).min(), let w = cal.dateInterval(of: .weekOfYear, for: earliest)?.start, w > first { first = w }
        let index = { (d: Date) in cal.days(from: first, to: d) }
        let count = (index(day) / 7 + 1) * 7
        var counts = Dictionary(uniqueKeysWithValues: SessionKind.allCases.map { ($0, Array(repeating: 0, count: count)) })
        for s in starts {
            let i = index(s.at)
            guard i >= 0, i < count else { continue }
            counts[s.kind]![i] += 1
        }
        return SessionDays(first: first, today: index(day), counts: counts, zone: cal.timeZone.identifier)
    }

    /// The calendar its days are in.
    var calendar: Calendar { .reading(zone) }

    /// Day `i`'s midnight, in the reading's own zone.
    func date(_ i: Int) -> Date { calendar.day(i, from: first)! }

    /// Day `i`'s date as this device's midnight, for a chart's bar and labels: the Mac's midnight can fall on the evening
    /// before here.
    func shown(_ i: Int, here: Calendar = .current) -> Date {
        here.date(from: calendar.dateComponents([.year, .month, .day], from: date(i))) ?? date(i)
    }
}

/// Sessions started in each hour of the last 7 days, of the kinds Yours or All shows. Hovering a cell opens
/// that day by hour.
struct SessionHourGrid: View {
    var hours: SessionHours
    var all: Bool
    var starts: [SessionStart]
    @State private var hover: (day: Int, hour: Int)?
    @Environment(\.popoverWiden) private var widen

    var body: some View {
        let counts = hours.sum(SessionKind.shown(all: all))
        let peak = max(1, counts.joined().max() ?? 1)
        let tint = Theme.claude
        Grid(horizontalSpacing: 2, verticalSpacing: 2) {
            ForEach(Array(hours.days.enumerated()), id: \.offset) { i, day in
                GridRow {
                    Text(String(Format.weekday(day).prefix(1))).font(.caption2).foregroundStyle(.secondary)
                        .frame(width: 10 * widen, alignment: .leading)
                    ForEach(0..<24, id: \.self) { h in
                        let v = counts[i][h]
                        let on = hover.map { $0.day == i && $0.hour == h } ?? false
                        RoundedRectangle(cornerRadius: 2)
                            .fill(v == 0 ? Theme.track : tint.opacity(0.22 + Double(v) / Double(peak) * 0.78))
                            .frame(width: 13, height: 13)
                            .overlay {
                                if v > 0 {
                                    Text("\(v)").font(.system(size: 8, weight: .semibold)).monospacedDigit()
                                        .foregroundStyle(Theme.onFill.opacity(0.9)).minimumScaleFactor(0.5).lineLimit(1)
                                }
                            }
                            .overlay { if on { RoundedRectangle(cornerRadius: 2).stroke(Color.primary.opacity(0.7), lineWidth: 1) } }
                            .linger { inside in
                                if inside { hover = (i, h) } else if on { hover = nil }
                            }
                    }
                }
            }
            GridRow {
                Text("")
                ForEach(0..<24, id: \.self) { h in
                    Text(h % 6 == 0 ? SessionDayDetail.hourName(h) : "")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize().frame(width: 13, alignment: .leading)
                }
            }
        }
        .panel(isPresented: Binding(get: { hover != nil }, set: { if !$0 { hover = nil } }), arrowEdge: .leading) {
            if let hv = hover, hours.days.indices.contains(hv.day) {
                SessionDayDetail(day: hours.days[hv.day], starts: starts, all: all, hour: hv.hour).frame(width: 300 * widen).padding(12)
            }
        }
    }
}

/// Sessions started each day in a GitHub-style heat map, a column per week, Sunday on top.
/// Hovering a day opens it by hour.
struct SessionHeatMap: View {
    var days: SessionDays
    var all: Bool
    var starts: [SessionStart]
    @State private var hover: Int?
    @Environment(\.popoverWiden) private var widen

    var body: some View {
        let d = days
        let cal = Calendar.current
        let counts = d.sum(SessionKind.shown(all: all))
        let peak = max(1, counts.max() ?? 1)
        let tint = Theme.claude
        let symbols = cal.shortWeekdaySymbols
        HStack(alignment: .top, spacing: 2) {
            VStack(alignment: .leading, spacing: 2) {
                Color.clear.frame(width: 22, height: 10)
                ForEach(0..<7, id: \.self) { row in
                    Text(row % 2 == 1 ? symbols[(cal.firstWeekday - 1 + row) % 7] : "")
                        .font(.system(size: 8)).foregroundStyle(.secondary).frame(width: 22, height: 12, alignment: .leading)
                }
            }
            ForEach(0..<d.weeks, id: \.self) { w in
                VStack(spacing: 2) {
                    // The month's name over the first week that starts in it; the first column's only when the
                    // next month's name is more than two columns away, so they don't overlap.
                    let start = d.shown(w * 7)
                    let turns = { (w: Int) in w > 0 && w < d.weeks && cal.component(.month, from: d.shown(w * 7)) != cal.component(.month, from: d.shown(w * 7 - 7)) }
                    let month = w == 0 ? !turns(1) && !turns(2) : turns(w)
                    Color.clear.frame(width: 12, height: 10).overlay(alignment: .leading) {
                        if month {
                            Text(start.formatted(.dateTime.month(.abbreviated))).font(.system(size: 8))
                                .foregroundStyle(.secondary).fixedSize()
                        }
                    }
                    ForEach(0..<7, id: \.self) { row in
                        let i = w * 7 + row
                        if i <= d.today {
                            let v = counts[i]
                            RoundedRectangle(cornerRadius: 2)
                                .fill(v == 0 ? Theme.track : tint.opacity(0.22 + Double(v) / Double(peak) * 0.78))
                                .frame(width: 12, height: 12)
                                .overlay { if hover == i { RoundedRectangle(cornerRadius: 2).stroke(Color.primary.opacity(0.7), lineWidth: 1) } }
                                .linger { inside in
                                    if inside { hover = i } else if hover == i { hover = nil }
                                }
                        } else {
                            Color.clear.frame(width: 12, height: 12)
                        }
                    }
                }
            }
        }
        .panel(isPresented: Binding(get: { hover != nil }, set: { if !$0 { hover = nil } }), arrowEdge: .leading) {
            if let i = hover { SessionDayDetail(day: d.date(i), starts: starts, all: all, calendar: d.calendar).frame(width: 300 * widen).padding(12) }
        }
    }
}
