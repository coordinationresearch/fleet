import Foundation

nonisolated public struct QueueOrder: Comparable, Sendable {
    public enum Level: Int, Sendable {
        case marked, question, peek, late, running, scheduled, done, unstaged, later
    }

    public var level: Level
    public var urgent: Bool
    public var sure: Bool
    public var score: Double
    public var since: Date?
    public var ids: [String]

    public init(_ level: Level, urgent: Bool = false, sure: Bool = false, score: Double = 0, since: Date?, ids: [String]) {
        self.level = level
        self.urgent = urgent
        self.sure = sure
        self.score = score
        self.since = since
        self.ids = ids
    }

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
        case let (x?, y?) where x != y: return a.level == .done ? x > y : x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.ids.lexicographicallyPrecedes(b.ids)
        }
    }
}
