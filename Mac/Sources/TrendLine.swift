import Charts
import SwiftUI

/// The rolling average drawn over a bar chart: Lands, Sessions and Spend by day.
enum RollingAverage {
    /// 7 days over day bars and 24 hours over hour bars, so weekends and nights don't bend the line.
    static let days = 7, hours = 24

    struct Point: Equatable {
        /// Slots before the newest, as the charts count them: 0 is the slot still filling, −1 the last full one.
        var offset: Int
        var value: Double
    }

    /// The mean of each `window` full slots, for the last `shown` slots of `values` (oldest first). `values` can start
    /// before the chart does, so the line starts at its left edge. The newest slot is still filling and is left out: at
    /// 9am it would pull the line down.
    static func points(_ values: [Double], window: Int, shown: Int) -> [Point] {
        let full = values.count - 1
        guard window > 0, shown > 0, full >= window else { return [] }
        return (max(window - 1, values.count - shown)..<full).map { i in
            Point(offset: i - full, value: values[(i - window + 1)...i].reduce(0, +) / Double(window))
        }
    }

    /// The middle of the bar a `unit: .day` mark draws for `date`. The bar covers this device's day, and the phone gets
    /// the Mac's midnights, which fall on the evening before when it's in an earlier time zone.
    static func midday(_ date: Date, calendar: Calendar = .current) -> Date { calendar.startOfDay(for: date).addingTimeInterval(43_200) }

    struct SpendPoint: Equatable {
        var date: String
        var usd: Double
        /// Some of its days leave out part of Codex's dollars.
        var short: Bool
    }

    /// The 7-day average of Claude's and Codex's dollars for each day in `shown` that has 7 days of `history` through
    /// it. A date the history skips had no spend. `today` is left out.
    static func spend(_ history: [Day], shown: [String], today: String) -> [SpendPoint] {
        guard let first = history.map(\.date).min() else { return [] }
        let byDate = Dictionary(history.map { ($0.date, $0) }, uniquingKeysWith: { $1 })
        let cal = Calendar.current
        return shown.compactMap { key in
            guard key < today else { return nil }
            let noon = Archive.noon(key)
            let window = (0..<days).compactMap { cal.date(byAdding: .day, value: -$0, to: noon).map(Archive.dayName) }
            guard window.count == days, let oldest = window.last, oldest >= first else { return nil }
            let rows = window.compactMap { byDate[$0] }
            return SpendPoint(date: key, usd: rows.reduce(0) { $0 + $1.total } / Double(days), short: Day.short(rows))
        }
    }
}

extension Calendar {
    /// The calendar a reading's days are in: `zone` is its Mac's, which the phone or a restart elsewhere may not share.
    static func reading(_ zone: String?) -> Calendar {
        var cal = Calendar.current
        if let zone, let z = TimeZone(identifier: zone) { cal.timeZone = z }
        return cal
    }

    /// The start of the day `n` days after `first`. It's 1 AM where the clocks skip midnight, on that day alone.
    func day(_ n: Int, from first: Date) -> Date? { date(byAdding: .day, value: n, to: first).map(startOfDay(for:)) }

    /// How many days `date`'s day is after `first`'s, below 0 before it. Rounded, since a day the clocks change on has 23
    /// or 25 hours and one can start at 1 AM.
    func days(from first: Date, to date: Date) -> Int {
        Int((startOfDay(for: date).timeIntervalSince(startOfDay(for: first)) / 86_400).rounded())
    }
}

/// Where today's count should end: what it has so far, plus what the 7 days before added after this time of day. On
/// Fleet's own lands this missed by less than today's pace did until evening (docs/eval-log.md, 2026-12-26).
enum RestOfDay {
    /// `hours` is 7 full days of hourly counts and then today's through the hour in progress, oldest first. The hour in
    /// progress counts by its share still to come. Nil without those 7 days.
    static func project(hours: [Double], hour: Int, minute: Int) -> Double? {
        let before = RollingAverage.days * 24
        guard (0..<24).contains(hour), hours.count == before + hour + 1 else { return nil }
        let rest = (0..<RollingAverage.days).reduce(0.0) { sum, d in
            let day = hours[(d * 24)..<((d + 1) * 24)]
            return sum + hours[d * 24 + hour] * Double(60 - minute) / 60 + day.dropFirst(hour + 1).reduce(0, +)
        }
        return hours[before...].reduce(0, +) + rest / Double(RollingAverage.days)
    }

    /// Lands in `repos` by the end of today; nil when the history doesn't reach today or 7 days back, a project in it
    /// couldn't be read, or it doesn't name its zone. What usually lands since each project was read (`asOf`, else
    /// `read`) counts as still to come.
    static func lands(_ h: MergeHistory, repos: [String], read: Date? = nil, now: Date = .now) -> Double? {
        let calendar = Calendar.reading(h.zone)
        guard h.zone != nil, h.missing.isEmpty, h.days > RollingAverage.days,
              let midnight = calendar.day(h.days - 1, from: h.startDate), let next = calendar.day(h.days, from: h.startDate),
              now < next else { return nil }
        let today = (h.days - 1) * 24, first = today - RollingAverage.days * 24
        var sum = 0.0
        for name in repos {
            let at = min(now, h.asOf?[name].map { Date(timeIntervalSince1970: $0) } ?? read ?? now)
            let hour = calendar.component(.hour, from: at)
            // A series that stops before this hour can't say what today has.
            guard at >= midnight, let all = h.repos[name] ?? h.projects?[name], all.count > today + hour,
                  let ends = project(hours: all[first...today + hour].map(Double.init), hour: hour, minute: calendar.component(.minute, from: at))
            else { return nil }
            // A newer read can have seen later hours: each counts what it saw past the usual.
            sum += ends + ((hour + 1)..<24).reduce(0.0) { more, h in
                let usual = Double((1...RollingAverage.days).reduce(0) { $0 + all[today - $1 * 24 + h] }) / Double(RollingAverage.days)
                return more + max(0, Double(all.indices.contains(today + h) ? all[today + h] : 0) - usual)
            }
        }
        return sum
    }
}

/// The average's line: white as the other lines over bars are, on a dark edge that keeps it apart from bright bars.
struct TrendLine<X: Plottable>: ChartContent {
    var points: [(x: X, y: Double)]

    var body: some ChartContent {
        stroke("edge", Theme.ink.opacity(0.45), 3.5)
        stroke("average", Theme.onFill, 1.75)
        // One point has no line to draw.
        if points.count == 1 {
            PointMark(x: .value("Time", points[0].x), y: .value("Average", points[0].y)).foregroundStyle(Theme.onFill).symbolSize(12)
        }
    }

    private func stroke(_ name: String, _ color: Color, _ width: CGFloat) -> some ChartContent {
        ForEach(points.indices, id: \.self) { i in
            LineMark(x: .value("Time", points[i].x), y: .value("Average", points[i].y), series: .value("Line", name))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
                .interpolationMethod(.monotone)
        }
    }
}

/// The rest of today, faint on top of its bar and cut with it (`stackCorners`).
struct RestOfDayBar<X: Plottable>: ChartContent {
    static var color: Color { Theme.neutral.opacity(0.4) }
    var x: PlottableValue<X>
    var from: Double
    var to: Double
    var width: CGFloat

    var body: some ChartContent {
        if to > from {
            BarMark(x: x, yStart: .value("so far", from), yEnd: .value("by midnight", to), width: .fixed(width))  // In a stack: its chart cuts it
                .foregroundStyle(Self.color)
        }
    }
}

/// "▪ today ~340  ― 7-day avg 523/d": where today should end, then the line's swatch, what it averages and its latest
/// value.
struct TrendKey: View {
    var label: String
    var value: String
    var today: String?

    var body: some View {
        HStack(spacing: 4) {
            if let today {
                RoundedRectangle(cornerRadius: 1.5).fill(RestOfDayBar<Int>.color).frame(width: 7, height: 7)
                (Text("today ") + Text("~" + today).fontWeight(.semibold).foregroundStyle(.primary)).padding(.trailing, 6)
            }
            Capsule().fill(Theme.onFill).frame(width: 12, height: 2)
                .overlay(Capsule().stroke(Theme.ink.opacity(0.45), lineWidth: 0.5))
            (Text(label + " ") + Text(value).fontWeight(.semibold).foregroundStyle(.primary))
        }
        .font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).fixedSize()
        .accessibilityElement(children: .combine)
    }
}
