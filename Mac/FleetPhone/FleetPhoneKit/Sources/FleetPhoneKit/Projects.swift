import Foundation

public struct ProjectTree: Equatable, Sendable {
    public var projects: [Project]
    public var idle: [Project]

    public struct Project: Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var folders: [Folder]
        public var counts: [Folder] { folders.filter { $0.stage != .later && $0.stage != .none } }
        var staged: Int { folders.reduce(0) { $0 + ($1.stage == .none ? 0 : $1.rows.count) } }
    }

    public struct Folder: Equatable, Sendable, Identifiable {
        public var project: String
        public var stage: Stage
        public var rows: [WorkspaceRow]
        public var id: String { Self.id(project, stage) }
        public static func id(_ project: String, _ stage: Stage) -> String { "\(project)\n\(stage.rawValue)" }
    }

    public enum Stage: String, CaseIterable, Sendable {
        case quick, grill, review, done, running, scheduled, later, none

        public var title: String {
            switch self {
            case .none: "No stage"
            case .later: "Parked"
            default: rawValue.prefix(1).uppercased() + rawValue.dropFirst()
            }
        }

        public var icon: String? {
            switch self {
            case .quick: "✋"
            case .grill: "🔥"
            case .review: "👀"
            case .done: "✅"
            case .running: "🏃"
            case .scheduled: "🕒"
            case .later: "💤"
            case .none: nil
            }
        }

        var startsOpen: Bool { [.quick, .grill, .review, .running, .scheduled].contains(self) }
    }

    public static let priorityKey = "\npriority"
    public static let recentKey = "\nrecent"
    public static let queueKey = "\nqueue"
    public static let nextKey = "\nnext"
    static let sections: Set<String> = [priorityKey, recentKey, queueKey, nextKey]

    public static let folderRows = 10

    public init(_ rows: [WorkspaceRow]) {
        func name(_ row: WorkspaceRow) -> String { row.project ?? "" }
        let rows = WorkspaceRow.once(rows)
        let ids = Dictionary(grouping: rows.filter { $0.projectID != nil && !name($0).isEmpty }, by: name).mapValues { Set($0.compactMap(\.projectID)) }
        let all = Dictionary(grouping: rows) { row in
            if row.projectID == nil, name(row) == "session" { return "" }
            return row.projectID ?? ids[name(row)].flatMap { $0.count == 1 ? $0.first : nil } ?? name(row)
        }
            .map { id, rows in
                let stages = Dictionary(grouping: rows, by: \.folder)
                let newest = rows.filter { !name($0).isEmpty }.max {
                    ($0.old ? 0 : 1, $0.readAt ?? .distantPast) < ($1.old ? 0 : 1, $1.readAt ?? .distantPast)
                }
                return Project(
                    id: id, name: newest.map(name) ?? "No project",
                    folders: Stage.allCases.compactMap { stage in
                        stages[stage].map { Folder(project: id, stage: stage, rows: $0.sorted { ProjectTree.key($0) < ProjectTree.key($1) }) }
                    })
            }
            .sorted { a, b in
                if a.id.isEmpty != b.id.isEmpty { return a.id.isEmpty }
                return (b.staged, a.name.lowercased(), a.id) < (a.staged, b.name.lowercased(), b.id)
            }
        projects = all.filter { $0.staged > 0 }
        idle = all.filter { $0.staged == 0 }
    }

    static func key(_ row: WorkspaceRow) -> (Int, Double, String, String) {
        let newest = (row.waitSince ?? row.waitingSince).map { -$0.timeIntervalSince1970 } ?? .infinity
        let (name, id) = (row.name ?? "", row.id)
        if row.isWaiting {
            let mark = switch row.priority { case .urgent: 0; case .high: 1; case nil: 2 }
            return (mark, newest, name, id)
        }
        switch row.stage {
        case "running": return (0, row.dueAt?.timeIntervalSince1970 ?? .infinity, name, id)
        case "done": return (0, newest, name, id)
        default: return (0, 0, name, id)
        }
    }
}

public struct ProjectFolds: Equatable, Sendable {
    public static let key = "projectsOpen"
    public private(set) var tapped: Set<String>
    private var brought: Set<String> = []

    public init(_ tapped: [String] = []) { self.tapped = Set(tapped) }

    public init(in defaults: UserDefaults) { self.init(defaults.stringArray(forKey: Self.key) ?? []) }
    public func keep(in defaults: UserDefaults) { defaults.set(tapped.sorted(), forKey: Self.key) }

    public func counts(_ project: ProjectTree.Project) -> [ProjectTree.Folder] { isOpen(project.id) ? [] : project.counts }

    public func isOpen(_ id: String) -> Bool { isHisOpen(id) || brought.contains(id) }
    public mutating func tap(_ id: String) {
        if brought.remove(id) == nil, tapped.remove(id) == nil { tapped.insert(id) }
    }

    private func isHisOpen(_ id: String) -> Bool {
        let stage = id.lastIndex(of: "\n").flatMap { ProjectTree.Stage(rawValue: String(id[id.index(after: $0)...])) }
        return (stage?.startsOpen ?? ProjectTree.sections.contains(id)) != tapped.contains(id)
    }

    public mutating func bring(_ ids: [String]) { brought.formUnion(ids.filter { !isHisOpen($0) }) }
}

public enum StartStep: Decodable, Equatable, Sendable {
    case picking
    case checking
    case starting(mac: String)

    static let oldSeconds: TimeInterval = 60

    enum CodingKeys: String, CodingKey { case kind, mac }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "picking": self = .picking
        case "checking": self = .checking
        case "starting": self = .starting(mac: try c.decode(String.self, forKey: .mac))
        case let kind: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "no step \(kind)")
        }
    }

    public var words: String {
        switch self {
        case .picking: "Picking a Mac"
        case .checking: "Checking the Mac"
        case .starting(let mac): "Starting on \(mac)"
        }
    }

    public var short: String? {
        if case .starting(let mac) = self { "On \(mac)" } else { nil }
    }
}

public struct StartedPress: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let workspace: String?
    public let host: String?
    public let name: String?
    public let projectID: String?
    public let createdAt: Date?
    public let step: StartStep?

    enum CodingKeys: String, CodingKey {
        case id, workspace, host, name, step
        case projectID = "project_id", createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        workspace = try? c.decodeIfPresent(String.self, forKey: .workspace)
        host = try? c.decodeIfPresent(String.self, forKey: .host)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        projectID = try? c.decodeIfPresent(String.self, forKey: .projectID)
        createdAt = Stamp.read(c, .createdAt)
        step = try? c.decodeIfPresent(StartStep.self, forKey: .step)
    }

    func row(projects: [Project]) -> WorkspaceRow {
        WorkspaceRow(id: workspace ?? id, name: name, project: projects.first { $0.id == projectID }?.name, host: host,
                     createdAt: createdAt, projectID: projectID)
    }
}

extension Status {
    public var openable: [WorkspaceRow]? {
        guard let rows = workspaces else { return nil }
        let listed = Set(rows.map(\.id))
        return rows + started.filter { $0.workspace.map { !listed.contains($0) } == true }.map { $0.row(projects: projects ?? []) }
    }
}

public struct RecentSession: Equatable, Sendable, Identifiable {
    public let row: WorkspaceRow
    public let at: Date?
    public let starting: Bool
    public var step: StartStep?
    public var id: String { row.id }
}

extension WorkspaceRow {
    public static func once(_ rows: [WorkspaceRow]) -> [WorkspaceRow] {
        func rank(_ row: WorkspaceRow) -> (Int, Int, Double) {
            (row.old ? 0 : 1, row.stage == nil ? 0 : 1, row.readAt?.timeIntervalSince1970 ?? 0)
        }
        var at: [String: Int] = [:]
        var out: [WorkspaceRow] = []
        for row in rows {
            if let i = at[row.id] {
                if rank(row) > rank(out[i]) { out[i] = row }
            } else {
                at[row.id] = out.count
                out.append(row)
            }
        }
        return out
    }

    public static let recentRows = 5, recentRowsOpened = 25

    public static func recent(_ status: Status?, outbox: [OutboxEntry] = [], most: Int = recentRows, now: Date) -> [RecentSession] {
        let quiet = Set(outbox.filter(\.isQuiet).map(\.id))
        let sent = quiet.union((status?.started ?? []).filter { quiet.contains($0.id) }.compactMap(\.workspace))
        return byRecent(status, outbox: outbox, made: 3 * 3600, now: now).filter { $0.at != nil && $0.row.priority == nil }.enumerated()
            .filter { $0.offset < most || sent.contains($0.element.id) }.map(\.element)
    }


    static func byRecent(_ status: Status?, outbox: [OutboxEntry] = [], made: TimeInterval = .infinity, now: Date) -> [RecentSession] {
        let rows = status?.workspaces ?? [], listed = Set(rows.map(\.id)), presses = status?.started ?? []
        let loud = Set(outbox.filter { !$0.isQuiet }.map(\.id)), told = Set(presses.map(\.id))
        let found: Set<String> = []
        let new = presses.filter { press in
            !loud.contains(press.id) && press.workspace.map { !listed.contains($0) } != false
        }
        let sent = outbox.filter { $0.isQuiet && !told.contains($0.id) && !found.contains($0.id) }
        let own = Set(sent.map(\.id)), starting = own.union(new.filter { $0.workspace == nil }.map(\.id))
        func ago(_ date: Date?) -> Date? { date.flatMap { now.timeIntervalSince($0) >= -300 ? $0 : nil } }
        let isNow = ago(status?.at).map { now.timeIntervalSince($0) < StartStep.oldSeconds } == true
        let steps = isNow ? Dictionary(new.compactMap { press in press.workspace == nil ? press.step.map { (press.id, $0) } : nil }, uniquingKeysWith: { $1 }) : [:]
        let typed = Dictionary(rows.compactMap { row in ago(row.promptedAt).map { (row.id, $0) } }, uniquingKeysWith: max)
        return once(rows + new.map { $0.row(projects: status?.projects ?? []) } + sent.map(\.row))
            .map { row in
                let new = ago(row.createdAt).flatMap { now.timeIntervalSince($0) < made ? $0 : nil }
                return RecentSession(row: row, at: typed[row.id] ?? new ?? (own.contains(row.id) ? now : nil), starting: starting.contains(row.id),
                                     step: steps[row.id])
            }
            .sorted { ($0.at ?? .distantPast, $0.id) > ($1.at ?? .distantPast, $1.id) }
    }

    public func tag(now: Date) -> RowTime? {
        if stage == "running" || stage == "peek" { return countdown(now: now) }
        if let step = stepTime(now: now) { return step }
        guard isWaiting || stage == "done" else { return nil }
        return (waitSince ?? waitingSince).flatMap { Age.text(now.timeIntervalSince($0)) }.map { RowTime(text: $0, tone: .waited) }
    }
}

extension ProjectTree {
    public struct Place: Equatable, Sendable {
        public var id: WorkspaceRow.ID
        public var folds: [String]
        public var whole: String?

        public func shows(in folds: ProjectFolds, whole: Set<String>) -> Bool {
            self.folds.allSatisfy(folds.isOpen) && (self.whole.map(whole.contains) ?? true)
        }
    }

    public static let idleKey = "/idle"

    public func place(of card: InboxItem) -> Place? {
        guard let id = card.row?.id ?? card.question?.ws else { return nil }
        for project in projects {
            for folder in project.folders {
                guard let i = folder.rows.firstIndex(where: { $0.id == id }) else { continue }
                return Place(id: id, folds: [project.id, folder.id], whole: i < Self.folderRows ? nil : folder.id)
            }
        }
        let resting = idle.contains { $0.folders.contains { $0.rows.contains { $0.id == id } } }
        return resting ? Place(id: id, folds: [Self.idleKey]) : nil
    }
}
