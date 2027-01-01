import Foundation

public struct CleanList: Equatable, Sendable {
    public var priority: [WorkspaceRow]
    public var next: [WorkspaceRow]
    public var projects: [Project]

    public struct Project: Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var counts: [Count]
        public var shown: [ProjectTree.Folder]
        public var hasRows: Bool
        public var hasOwnRows: Bool
        public var isOpen: Bool { !shown.isEmpty }
        public var rows: [WorkspaceRow] { shown.flatMap(\.rows) }
    }

    public struct Count: Equatable, Sendable, Identifiable {
        public var stage: ProjectTree.Stage
        public var count: Int
        public var isShown: Bool
        public var id: String { stage.rawValue }
    }

    public static let nextRows = 12

    public init(_ status: Status?, shown: Queue, choices: CleanChoices = CleanChoices(), sort: ListSort = .cleanProjects, now: Date) {
        let rows = WorkspaceRow.once(status?.workspaces ?? [])
        let ordered = ListSections.ordered(status, shown: shown, now: now), placed = Set(ordered.map(\.id))
        let all = ordered + rows.filter { !placed.contains($0.id) && !$0.isWaiting }

        next = all.filter { $0.priority == nil && choices.isAlways($0.folder) }
        priority = ListSections.priority(all.filter { $0.isWaiting || sort == .cleanList && choices.isAlways($0.folder) })

        let ids = Set(all.map(\.id))
        projects = ProjectTree(all + rows.filter { !ids.contains($0.id) }).projects.compactMap { project in
            let folders = project.folders.map { folder in
                var folder = folder
                folder.rows.removeAll { !ids.contains($0.id) }
                return folder
            }.filter { !$0.rows.isEmpty }
            guard !folders.isEmpty else { return nil }
            let open = folders.filter { choices.shows($0.stage, in: project.id) }.map { folder in
                var folder = folder
                folder.rows.removeAll { $0.priority != nil && $0.isWaiting }
                return folder
            }.filter { !$0.rows.isEmpty }
            return Project(
                id: project.id, name: project.name,
                counts: folders.filter { $0.stage != .none && ($0.stage != .later || choices.isAlways(.later)) }
                    .map { Count(stage: $0.stage, count: $0.rows.count, isShown: choices.shows($0.stage, in: project.id)) },
                shown: choices.isFolded(project.id) ? [] : open, hasRows: !open.isEmpty,
                hasOwnRows: open.contains { choices.isOwn($0.stage, in: project.id) })
        }
    }
}
