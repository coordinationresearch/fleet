import Foundation

/// The sessions as the iPhone's list reads them: `blockers.py --waiting`'s lists in the row keys of FleetPhoneKit's
/// `WorkspaceRow`. A row is a closed list of fields, so nothing else of a session can go out. The session's closing line,
/// its question, its pages, its branch, its worktree's path and its web address are never in it.
struct WaitingPart: Codable, Equatable, Sendable {
    var workspaces: [Row]
    /// The Macs whose list is missing or old with no row here to say so, so a short list never reads as the whole.
    var unread: [String]

    struct Row: Codable, Equatable, Sendable {
        var id: String
        /// The name without its mark, icon and countdown. Nil when it has none, and the phone says "A workspace".
        var name: String?
        var project: String?
        var projectID: String?
        var host: String
        /// The phone's words: quick, grill, review, running, done or later. Nil with no stage, or one this doesn't know.
        var stage: String?
        var peek: Bool
        var scheduled: Bool
        var priority: String?
        var waitSince: Double?
        var dueAt: Double?
        var createdAt: Double?
        /// When its Mac was last read, and whether the newest try at it failed.
        var readAt: Double
        var old: Bool

        enum CodingKeys: String, CodingKey {
            case id, name, project, projectID = "project_id", host, stage, peek, scheduled, priority
            case waitSince = "wait_since", dueAt = "due_at", createdAt = "created_at", readAt = "read_at", old
        }
    }

    /// `WaitingNow.lists`' Macs. A workspace with no id is left out: its tap would open nothing. One that moved while its
    /// old Mac can't be read is on both lists, and the newer reading's row stays.
    init(_ macs: [WaitingNow.MacWorkspaces]) {
        let all = macs.flatMap { mac -> [Row] in
            if let at = mac.at, let list = mac.workspaces {
                return list.compactMap { Row($0, host: mac.name, readAt: at, old: mac.held == true) }
            }
            return mac.last.map { last in last.workspaces.compactMap { Row($0, host: mac.name, readAt: last.at, old: true) } } ?? []
        }
        var newest: [String: Int] = [:]
        for (i, row) in all.enumerated() where newest[row.id].map({ row.readAt > all[$0].readAt }) ?? true { newest[row.id] = i }
        let rows = all.enumerated().filter { newest[$1.id] == $0 }.map(\.element)
        workspaces = rows
        let old = Set(rows.filter(\.old).map(\.host))
        unread = macs.filter { ($0.at == nil || $0.workspaces == nil || $0.held == true) && !old.contains($0.name) }.map(\.name)
    }
}

extension WaitingPart.Row {
    init?(_ w: WaitingNow.Workspace, host: String, readAt: Double, old: Bool) {
        guard let id = w.id, WaitingNow.Workspace.linkable(id) else { return nil }
        let stage: String? = switch w.stage {
        case "quick", "grill", "review", "running", "done": w.stage
        case "peek", "scheduled": "running"
        case "parked": "later"
        default: nil
        }
        self.init(id: id, name: w.title.flatMap { $0.isEmpty ? nil : $0 }, project: w.project, projectID: w.projectID, host: host,
                  stage: stage, peek: w.stage == "peek", scheduled: w.stage == "scheduled", priority: w.priority,
                  waitSince: w.since, dueAt: w.due, createdAt: w.created, readAt: readAt, old: old)
    }
}
