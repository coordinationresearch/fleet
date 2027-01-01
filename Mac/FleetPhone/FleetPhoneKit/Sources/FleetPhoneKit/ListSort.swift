import Foundation

public enum ListSort: String, CaseIterable, Sendable {
    case cleanProjects
    case cleanList
    case all

    public var isClean: Bool { self == .cleanProjects || self == .cleanList }

    public static let key = "listSort"

    public init(in defaults: UserDefaults) {
        self = defaults.string(forKey: Self.key).flatMap(ListSort.init(rawValue:)) ?? .cleanProjects
    }

    public func keep(in defaults: UserDefaults) { defaults.set(rawValue, forKey: Self.key) }

    public var label: String { self == .cleanProjects ? "By project" : title }

    public var title: String {
        switch self {
        case .cleanProjects: "Projects"
        case .cleanList: "One list"
        case .all: "All"
        }
    }
}

public struct FlatList: Equatable, Sendable {
    public var cards: [InboxItem] = []
    public var rows: [RecentSession]
    public let key: String

    public static let shown = 30

    public init?(_ sort: ListSort, status: Status?, queue: Queue, cards: [InboxItem] = [], settled: (InboxItem) -> Bool = { _ in false },
                 outbox: [OutboxEntry] = [], now: Date) {
        key = "\n" + sort.rawValue
        switch sort {
        case .all, .cleanProjects, .cleanList: return nil
        }
    }

    public static func spot(_ card: InboxItem) -> String { "card " + card.id }

    public func sessions(from card: InboxItem) -> [String] {
        cards.drop { $0.id != card.id }.compactMap(\.session?.ws) + rows.map(\.row.id)
    }

    public var ids: Set<String> { Set(cards.map(Self.spot) + rows.map(\.id)) }

    public var cardsKey: String { key + "/cards" }

    public func cardsCut(whole: Set<String>) -> Int { whole.contains(cardsKey) ? 0 : max(0, cards.count - Self.shown) }

    public func cut(whole: Set<String>) -> Int { whole.contains(key) ? 0 : max(0, rows.count - Self.shown) }

    public func place(of card: InboxItem) -> ProjectTree.Place? {
        if let i = cards.firstIndex(where: { $0.id == card.id }) {
            return .init(id: Self.spot(cards[i]), folds: [], whole: i < Self.shown ? nil : cardsKey)
        }
        guard let id = card.row?.id ?? card.question?.ws, let i = rows.firstIndex(where: { $0.id == id && !$0.starting })
        else { return nil }
        return .init(id: id, folds: [], whole: i < Self.shown ? nil : key)
    }
}

extension InboxItem {
    var listed: WorkspaceRow {
        var row = row ?? WorkspaceRow(id: question?.ws ?? id, name: name, host: host, hostID: question?.hostID)
        row.stage = stage
        row.waitSince = since
        return row
    }
}
