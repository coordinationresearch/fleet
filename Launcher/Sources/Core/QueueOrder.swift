// Shared with the public iPhone app: private or writing code goes inside `#if !FLEET_PUBLIC`.
import Foundation

/// Where a session stands in Queue, the order the sessions need you in: marked ones that wait on you, questions, Peek, late
/// runs, Running, Scheduled, then Done. Every app that shows this order compiles this same file, so they can't drift, and
/// one set of examples tests it.
nonisolated public struct QueueOrder: Comparable, Sendable {
    public enum Level: Int, Sendable {
        /// 🚨 or ⭐ and waiting on you. The lists show these in Priority instead.
        case marked, question, peek, late, running, scheduled, done, unstaged, later
    }

    public var level: Level
    /// 🚨 rather than ⭐, on a marked session.
    public var urgent: Bool
    /// A question whose recommendation the Inbox is sure you'd take.
    public var sure: Bool
    public var score: Double
    public var since: Date?
    /// Settles a tie, so the order holds from one reading to the next: the workspace's id first.
    public var ids: [String]

    public init(_ level: Level, urgent: Bool = false, sure: Bool = false, score: Double = 0, since: Date?, ids: [String]) {
        self.level = level
        self.urgent = urgent
        self.sure = sure
        self.score = score
        self.since = since
        self.ids = ids
    }

    /// How quickly you can settle a question, and its whole score when the Inbox gave none: a Quick a one-line reply
    /// settles 3, one that needs a look 2, Review 2, Grill 1.
    public static func ease(_ stage: String?, phone: Bool? = nil) -> Double {
        switch stage {
        case "quick": phone == false ? 2 : 3
        case "review": 2
        case "grill": 1
        default: 0
        }
    }

    public static func < (a: QueueOrder, b: QueueOrder) -> Bool {
        if a.level != b.level { return a.level.rawValue < b.level.rawValue }
        if a.level == .marked, a.urgent != b.urgent { return a.urgent }
        if a.level == .question {
            if a.sure != b.sure { return a.sure }
            if a.score != b.score { return a.score > b.score }
        }
        switch (a.since, b.since) {
        // Done: the newest first. Everything else: the longest wait first.
        case let (x?, y?) where x != y: return a.level == .done ? x > y : x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.ids.lexicographicallyPrecedes(b.ids)
        }
    }
}
