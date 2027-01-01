import Foundation

public struct SessionOrder: Equatable, Sendable {
    public struct Section: Equatable, Sendable {
        public let key: String
        public let rows: [SessionTarget]

        public init(_ key: String, _ rows: [WorkspaceRow]) { self.init(key, rows.compactMap { SessionTarget($0) }) }
        public init(_ key: String, _ rows: [SessionTarget]) { (self.key, self.rows) = (key, rows) }
    }

    public private(set) var sessions: [SessionTarget]

    public init(_ sections: [Section], from session: SessionTarget, in key: String? = nil, row: Int? = nil) {
        let home = sections.firstIndex { $0.key == key && $0.rows.contains { $0.ws == session.ws } }
            ?? sections.firstIndex { $0.rows.contains { $0.ws == session.ws } }
        let rows = sections.enumerated().flatMap { at, section in section.rows.map { (row: $0, isHome: at == home) } }
        let mine = rows.indices.filter { rows[$0].isHome && rows[$0].row.ws == session.ws }
        let first = rows.firstIndex { $0.isHome } ?? 0
        let tapped = mine.first { $0 - first == row } ?? mine.first
        let from = tapped ?? -1
        var seen: Set<String> = tapped == nil ? [session.ws] : []
        let kept = rows.indices
            .sorted { (rows[$0].isHome ? 0 : 1, abs($0 - from), $0) < (rows[$1].isHome ? 0 : 1, abs($1 - from), $1) }
            .filter { seen.insert(rows[$0].row.ws).inserted }
        sessions = (tapped == nil ? [session] : []) + kept.sorted().map { rows[$0].row }
    }

    public func next(to ws: String, after: Bool, isThere: (String) -> Bool = { _ in true }) -> SessionTarget? {
        guard let at = sessions.firstIndex(where: { $0.ws == ws }) else { return nil }
        return after ? sessions[(at + 1)...].first { isThere($0.ws) } : sessions[..<at].last { isThere($0.ws) }
    }
}
