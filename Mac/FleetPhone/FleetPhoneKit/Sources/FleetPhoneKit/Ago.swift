import Foundation

public enum Ago {
    public static func text(_ at: Date, now: Date) -> String { text(now.timeIntervalSince(at)) }
    public static func text(_ age: TimeInterval) -> String { age >= 60 && age.isFinite ? span(age) + " ago" : "just now" }

    public static func span(_ seconds: TimeInterval) -> String {
        let minutes = seconds.isFinite ? Int(min(max(0, seconds), 1e10) / 60) : 0
        if minutes <= 90 { return "\(minutes)m" }
        if minutes < 72 * 60 { return "\(max(2, minutes / 60))h" }
        let days = minutes / 1440
        return days < 60 ? "\(days)d" : "\(days / 30)mo"
    }
}
