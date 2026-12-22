import Foundation

/// Quota that went unused: the points of each weekly window still left when it reset, counted on the
/// local day of the reset. A window whose last reading came more than a day before its reset is left
/// out, since it may have kept climbing unseen. Claude's windows come from `Need.windows`, which keys
/// a window by its reset alone, so two accounts resetting at the same minute count once.
enum Unused {
    static let maxGap: TimeInterval = 24 * 3600

    /// Points left at each past reset, keyed by the reset's local day (yyyy-MM-dd).
    static func byDay(_ windows: [UsageWindow], now: Date, calendar: Calendar = .current) -> [String: Double] {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.calendar = calendar; f.timeZone = calendar.timeZone
        var out: [String: Double] = [:]
        for w in windows where w.reset <= now && !w.replaced {
            // The curve starts with the window's own 0 at its start; a window needs a real reading after it.
            guard w.curve.count > 1, let last = w.curve.last, w.reset.timeIntervalSince(last.at) <= maxGap else { continue }
            out[f.string(from: w.reset), default: 0] += max(0, 100 - last.used)
        }
        return out
    }

    /// Points used between `from` and `to` across the windows, for turning points into API-price dollars.
    static func used(_ windows: [UsageWindow], from: Date, to: Date) -> Double {
        var sum = 0.0
        for w in windows where w.reset > from && w.start < to {
            sum += HistoryStore.value(w.curve, at: min(to, w.reset)) - HistoryStore.value(w.curve, at: max(from, w.start))
        }
        return sum
    }
}

/// One day's unused points for each provider on the Spend by day chart.
struct UnusedDay: Equatable, Sendable, Codable {
    var claude: Double = 0
    var codex: Double = 0
    var total: Double { claude + codex }
}
