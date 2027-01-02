import SwiftUI

/// The time ranges every graph in Fleet picks from, with one set of labels in one order: 10m, 30m, 2h, 12h, 24h,
/// 7d, 30d, 90d, 6mo. Every picker offers `picks`, and Macs and Battery `live`.
enum TimeRange: Int, CaseIterable, Sendable, Identifiable, Comparable {
    case m10 = 10, m30 = 30, h2 = 120, h12 = 720, d1 = 1440, d7 = 10080, d30 = 43200, d90 = 129_600, d182 = 262_080

    static func < (a: TimeRange, b: TimeRange) -> Bool { a.rawValue < b.rawValue }

    var id: Int { rawValue }
    var minutes: Int { rawValue }
    var seconds: TimeInterval { Double(rawValue) * 60 }
    var hours: Double { Double(rawValue) / 60 }
    /// Whole days, 1 for 24 hours and less.
    var days: Int { max(1, rawValue / 1440) }

    var label: String {
        switch self {
        case .m10: "10m"
        case .m30: "30m"
        case .h2: "2h"
        case .h12: "12h"
        case .d1: "24h"
        case .d7: "7d"
        case .d30: "30d"
        case .d90: "90d"
        case .d182: "6mo"
        }
    }

    /// The ranges every picker offers: 2h, 24h, 7d, 30d, 90d. The other cases stay for what they still key, such as
    /// live.py's buckets.
    static let picks: [TimeRange] = [.h2, .d1, .d7, .d30, .d90]

    /// What Macs and Battery offer: the last 10 minutes from Fleet's own readings, seconds apart, then `picks` (the
    /// user, 2026-12-14: "basically live"). The other pickers' sources are a minute apart or slower.
    static let live: [TimeRange] = [.m10] + picks

    /// The mean of points by the time each covers: until the next one, at most a minute (a minute record's span), and
    /// the last until `end`, at least 10 seconds. So the 10m range's minute records after a restart weigh as much as the
    /// six 10-second readings that cover the same minute.
    static func timeMean(_ points: [(t: Double, v: Double)], end: Double) -> Double? {
        let p = points.sorted { $0.t < $1.t }
        guard !p.isEmpty else { return nil }
        var sum = 0.0, total = 0.0
        for (i, x) in p.enumerated() {
            let w = i + 1 < p.count ? min(p[i + 1].t - x.t, 60) : min(max(end - x.t, 10), 60)
            sum += x.v * w
            total += w
        }
        return total > 0 ? sum / total : nil
    }

    /// The pick nearest `minutes`, so a range saved before 2026-12-01 (30m, 12h, 6mo) lands on one still offered.
    static func pick(_ minutes: Int) -> TimeRange {
        picks.min { abs(log(Double($0.minutes) / Double(max(minutes, 1)))) < abs(log(Double($1.minutes) / Double(max(minutes, 1)))) }!
    }

    /// Moves each saved range that's no longer offered to the nearest pick, once at launch.
    static func migrateSaved(_ defaults: UserDefaults = .standard) {
        for (key, offered) in [("runwayMinutes", picks), ("macsGraphMinutes", live), ("batteryGraphMinutes", live), ("pipelineRange", picks)] {
            guard let v = defaults.object(forKey: key) as? Int, !offered.contains(where: { $0.minutes == v }) else { continue }
            defaults.set(pick(v).minutes, forKey: key)
        }
    }
}

/// One tile in a RangeTiles row: the range's own number, a bar filled to `fill` (0 to 1) in `color`, or split
/// into `parts` by their shares when they add up to more than 0, and an optional tick at `mark` (0 to 1), such as
/// Usage's 100% line.
struct RangeTile: Identifiable {
    var range: TimeRange
    var value: String
    var valueColor: Color = .primary
    var fill: Double
    var color: Color
    var mark: Double? = nil
    var parts: [(Double, Color)] = []
    /// Hover text for what the tile hides, or empty for none.
    var tip = ""
    var id: Int { range.minutes }
}

/// The range picker with a graphic: a row of tiles, each a range's label over its number and a bar. Clicking
/// one picks that range. Pipeline, Usage, Macs and Battery all pick their range this way.
struct RangeTiles: View {
    var tiles: [RangeTile]
    var picked: Int?
    var pick: (Int) -> Void

    /// The range `by` tiles from the picked one, or nil past either end.
    static func next(_ by: Int, from picked: Int?, in minutes: [Int]) -> Int? {
        guard let i = picked.flatMap({ minutes.firstIndex(of: $0) }), minutes.indices.contains(i + by) else { return nil }
        return minutes[i + by]
    }

    private func step(_ by: Int) {
        if let minutes = Self.next(by, from: picked, in: tiles.map(\.id)) { rolling { pick(minutes) } }
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(tiles) { t in
                // Eight tiles fit 420 pt only with the range over its number.
                VStack(alignment: .leading, spacing: 2) {
                    // The keys lie over the end tiles' spare room, so no tile moves when they show.
                    Text(t.range.label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .trailing) {
                            if t.id == tiles.first?.id { KeyCap("[") } else if t.id == tiles.last?.id { KeyCap("]") }
                        }
                    Text(t.value).font(.caption.weight(.semibold)).foregroundStyle(t.valueColor).monospacedDigit().lineLimit(1)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Theme.track)
                            let w = g.size.width * min(max(t.fill, 0), 1), sum = t.parts.reduce(0) { $0 + $1.0 }
                            if sum > 0 {
                                HStack(spacing: 0) {
                                    ForEach(t.parts.indices, id: \.self) { i in
                                        Rectangle().fill(Theme.mark(t.parts[i].1)).frame(width: w * t.parts[i].0 / sum)
                                    }
                                }
                                .frame(width: w, alignment: .leading).clipShape(Capsule())
                            } else {
                                // A short value is a round dot: narrower than its height, a capsule nearly vanishes.
                                Capsule().fill(Theme.mark(t.color)).frame(width: t.fill > 0 ? max(w, 6) : 0)
                            }
                            if let m = t.mark {
                                Rectangle().fill(Color.primary.opacity(0.8)).frame(width: 1.5, height: 8).offset(x: g.size.width * m - 0.75)
                            }
                        }
                        .frame(height: 6)
                    }
                    .frame(height: 6)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 4).padding(.vertical, 4)
                .background(picked == t.range.minutes ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
                .onTapGesture { rolling { pick(t.range.minutes) } }
                .tip(t.tip)
            }
        }
        .popoverKeys {
            [PopoverKey(key: "[", name: "Shorter range") { step(-1) }, PopoverKey(key: "]", name: "Longer range") { step(1) }]
        }
        // The tiles' inset is for the picked one's background; pull the row out by it so the labels line up
        // with the section title and the rows above and below.
        .padding(.horizontal, -4)
    }
}

/// The bars a Pipeline chart that follows the picked range draws: 10-minute slots for 2h, clock hours for 24h, and a
/// day each from 7d, 90 at most.
enum RangeGrain: Equatable {
    case slot, hour, day

    init(_ range: TimeRange) { self = range <= .h2 ? .slot : range <= .d1 ? .hour : .day }

    static func count(_ range: TimeRange) -> Int {
        switch RangeGrain(range) {
        case .slot: Int(range.minutes / 10)
        case .hour: Int(range.hours)
        case .day: min(range.days, 90)
        }
    }

    /// The axis label for a bar starting at `start`: "1:40", "3 PM", "Thu" for a week's days, "Dec 4" for longer.
    static func label(_ start: Date, _ range: TimeRange) -> String {
        switch RangeGrain(range) {
        case .slot: start.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
        case .hour: start.formatted(.dateTime.hour())
        case .day: range <= .d7 ? start.formatted(.dateTime.weekday(.abbreviated)) : start.formatted(.dateTime.month(.abbreviated).day())
        }
    }

    /// Every how many bars an axis label fits at the popover's width.
    static func labelEvery(_ range: TimeRange) -> Int {
        switch RangeGrain(range) {
        case .slot: 3
        case .hour: 6
        case .day: range <= .d7 ? 1 : range <= .d30 ? 7 : 21
        }
    }

    /// The local midnight of a yyyy-MM-dd day.
    static func day(_ iso: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: iso)
    }
}
