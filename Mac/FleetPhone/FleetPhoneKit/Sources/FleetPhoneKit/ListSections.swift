import Foundation

public enum ListSections {
    public static let queueRows = 5

    public static func priority(_ rows: [WorkspaceRow]) -> [WorkspaceRow] {
        func place(_ row: WorkspaceRow) -> (Int, Int) {
            return (row.priority == .urgent ? 0 : 1, ProjectTree.Stage.allCases.firstIndex(of: row.folder) ?? 0)
        }
        return WorkspaceRow.once(rows).filter { $0.priority != nil }
            .sorted { place($0) == place($1) ? ProjectTree.key($0) < ProjectTree.key($1) : place($0) < place($1) }
    }

    public static func queue(_ status: Status?, shown: Queue, now: Date) -> [WorkspaceRow] {
        ordered(status, shown: shown, now: now).filter { $0.priority == nil }
    }

    static func ordered(_ status: Status?, shown: Queue, now: Date) -> [WorkspaceRow] {
        guard let status else { return [] }
        func byRow(_ queue: Queue) -> [String: [InboxItem]] {
            Dictionary(grouping: queue.onePress + queue.lookFirst + queue.yourWords) { $0.row?.id ?? $0.question?.ws ?? "" }
        }
        let read = byRow(Queue(status, now: now)), items = byRow(shown)
        func place(_ row: WorkspaceRow) -> QueueOrder? {
            let left = items[row.id] ?? []
            if left.isEmpty, read[row.id] != nil { return nil }
            let since = row.waitSince ?? row.waitingSince
            switch row.stage {
            case _ where row.isWaiting:
                let ease = QueueOrder.ease(row.stage)
                var first = left.map {
                    QueueOrder(.question, sure: $0.isSure && $0.actions.contains(.take), score: $0.score ?? ease, since: $0.since, ids: [row.id])
                }.min() ?? QueueOrder(.question, score: ease, since: nil, ids: [row.id])
                first.since = first.since ?? since
                return first
            case "running" where row.peek: return QueueOrder(.peek, since: row.dueAt, ids: [row.id])
            case "running": return QueueOrder(row.isLate(now: now) ? .late : row.scheduled ? .scheduled : .running, since: row.dueAt, ids: [row.id])
            case "done": return QueueOrder(.done, since: since, ids: [row.id])
            default: return nil
            }
        }
        var rows = WorkspaceRow.once(status.workspaces ?? [])
        let listed = Set(rows.map(\.id))
        rows = rows.map { row in row.isWaiting ? row : items[row.id]?.first?.listed ?? row }
        rows += items.filter { !listed.contains($0.key) }.values.compactMap { $0.first?.listed }
        return rows
            .compactMap { row in place(row).map { (row, $0) } }
            .sorted { $0.1 < $1.1 }
            .map(\.0)
    }

    public static func counts(_ rows: [WorkspaceRow], asking: Bool = false) -> [ProjectTree.Folder] {
        let stages = Dictionary(grouping: rows, by: \.folder)
        return ProjectTree.Stage.allCases.compactMap { stage in
            guard stage != .none, !asking || WorkspaceRow.waitingStages.contains(stage.rawValue) else { return nil }
            return stages[stage].map { ProjectTree.Folder(project: "", stage: stage, rows: $0) }
        }
    }
}
