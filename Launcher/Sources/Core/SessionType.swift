/// What a session's work is, as the Inbox sorts it, and the mark a row draws for it. Other apps that draw these keep
/// the same table. A session the Inbox can't sort has none.
nonisolated public enum SessionType: String, Sendable, Hashable, CaseIterable, Codable {
    case bug, feature, plan, upkeep, task

    public var title: String { rawValue.capitalized }

    /// Its SF Symbol.
    public var symbol: String {
        switch self {
        case .bug: "ladybug.fill"
        case .feature: "sparkles"
        case .plan: "map.fill"
        case .upkeep: "wrench.adjustable.fill"
        case .task: "checklist"
        }
    }
}
