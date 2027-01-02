import Foundation

public struct WorkspaceRow: Decodable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String?
    public var project: String?
    public var projectID: String?
    public var host: String?
    public var hostID: String?
    public var stage: String?
    public var isFinished: Bool { stage == "review" || stage == "done" }
    public var dueAt: Date?
    public var peek = false
    public var scheduled = false
    public var folder: ProjectTree.Stage {
        guard let stage = stage.flatMap(ProjectTree.Stage.init) else { return .none }
        return stage == .running && scheduled ? .scheduled : stage
    }
    public var done: String?
    public var line: String?
    public var waitingSince: Date?
    public var waitSince: Date?
    public var stepBy: Date?
    public var question: String?
    public var page: Page?
    public var readAt: Date?
    public var hookAt: Date?
    public var old: Bool
    public var priority: Priority?

    public var createdAt: Date?
    public var promptedAt: Date?
    public var privatePage: PrivateRow?
    public var action: PreparedAction?
    public var pages: [PageRef]?
    public var privateList: [PrivatePage]?

    public enum Priority: String, Sendable {
        case urgent, high

        public var symbol: String { self == .urgent ? "exclamationmark.circle.fill" : "star.fill" }
        public var title: String { self == .urgent ? "Urgent" : "Important" }
    }

    public struct Page: Decodable, Equatable, Sendable {
        public var slug: String?
        public var url: String?

        public init(slug: String? = nil, url: String? = nil) {
            self.slug = slug
            self.url = url
        }

        enum CodingKeys: String, CodingKey { case slug, url }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            slug = try? c.decodeIfPresent(String.self, forKey: .slug)
            url = try? c.decodeIfPresent(String.self, forKey: .url)
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, name, project, host, stage, peek, scheduled, done, line, question, page, old, priority, action
        case hostID = "host_id", dueAt = "due_at", waitingSince = "waiting_since", readAt = "read_at", hookAt = "hook_at"
        case waitSince = "wait_since", stepBy = "step_by", createdAt = "created_at", projectID = "project_id"
        case promptedAt = "owner", privatePage = "private_page", pages, privateList = "private_list"
    }

    public init(id: String, name: String? = nil, project: String? = nil, host: String? = nil, hostID: String? = nil,
                stage: String? = nil, dueAt: Date? = nil, done: String? = nil, line: String? = nil,
                waitingSince: Date? = nil, question: String? = nil, page: Page? = nil, readAt: Date? = nil, hookAt: Date? = nil,
                old: Bool = false, waitSince: Date? = nil, priority: Priority? = nil,
                createdAt: Date? = nil, projectID: String? = nil, promptedAt: Date? = nil,
                privatePage: PrivateRow? = nil, action: PreparedAction? = nil, stepBy: Date? = nil) {
        self.id = id
        self.name = name
        self.project = project
        self.host = host
        self.hostID = hostID
        self.stage = stage
        self.dueAt = dueAt
        self.done = done
        self.line = line
        self.waitingSince = waitingSince
        self.question = question
        self.page = page
        self.readAt = readAt
        self.hookAt = hookAt
        self.old = old
        self.waitSince = waitSince
        self.stepBy = stepBy
        self.priority = priority
        self.createdAt = createdAt
        self.projectID = projectID
        self.promptedAt = promptedAt
        self.privatePage = privatePage
        self.action = action
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        project = try? c.decodeIfPresent(String.self, forKey: .project)
        host = try? c.decodeIfPresent(String.self, forKey: .host)
        hostID = try? c.decodeIfPresent(String.self, forKey: .hostID)
        stage = try? c.decodeIfPresent(String.self, forKey: .stage)
        dueAt = Stamp.read(c, .dueAt)
        peek = (try? c.decodeIfPresent(Bool.self, forKey: .peek)) ?? false
        scheduled = (try? c.decodeIfPresent(Bool.self, forKey: .scheduled)) ?? false
        done = try? c.decodeIfPresent(String.self, forKey: .done)
        line = (try? c.decodeIfPresent(String.self, forKey: .line)).flatMap { $0.isEmpty ? nil : $0 }
        waitingSince = Stamp.read(c, .waitingSince)
        question = try? c.decodeIfPresent(String.self, forKey: .question)
        readAt = Stamp.read(c, .readAt)
        hookAt = Stamp.read(c, .hookAt)
        old = (try? c.decodeIfPresent(Bool.self, forKey: .old)) ?? false
        waitSince = Stamp.read(c, .waitSince)
        stepBy = Stamp.read(c, .stepBy)
        priority = (try? c.decodeIfPresent(String.self, forKey: .priority)).flatMap(Priority.init)
        createdAt = Stamp.read(c, .createdAt)
        projectID = try? c.decodeIfPresent(String.self, forKey: .projectID)
        promptedAt = Stamp.read(c, .promptedAt)
        privatePage = PrivateRow.read(c, .privatePage)
        action = try? c.decodeIfPresent(PreparedAction.self, forKey: .action)
        pages = (try? c.decodeIfPresent([Lossy<PageRef>].self, forKey: .pages))?.compactMap(\.value)
        privateList = (try? c.decodeIfPresent([Lossy<PrivatePage>].self, forKey: .privateList))?.compactMap(\.value)
    }

    public static let waitingStages: Set<String> = ["quick", "grill", "review"]

    public static let pageStages: Set<String> = waitingStages

    public var isWaiting: Bool { stage.map(WorkspaceRow.waitingStages.contains) ?? false }

    public func countdown(now: Date) -> RowTime? {
        guard let dueAt, dueAt > now || isLate(now: now) else { return nil }
        return RowTime(due: dueAt, now: now)
    }

    public func stepTime(now: Date) -> RowTime? {
        guard isWaiting, let stepBy, stepBy > now else { return nil }
        return RowTime(step: stepBy, now: now)
    }

    public func isLate(now: Date) -> Bool {
        guard let dueAt, dueAt <= now else { return false }
        guard let read = hookAt ?? readAt else { return true }
        return now.timeIntervalSince(read) <= Queue.oldAfter
    }

    public var links: RowLinks {
        RowLinks(page: WorkspaceRow.pageStages.contains(stage ?? "") ? AppLink.page(page?.url) : nil,
                 session: AppLink.session(id), screen: AppLink.screen(host))
    }
}

public struct RowTime: Equatable, Sendable {
    public enum Tone: Sendable { case onTime, soon, late, waited }

    public var text: String
    public var tone: Tone
    public var isStep = false

    public init(text: String, tone: Tone) {
        self.text = text
        self.tone = tone
    }

    init(step by: Date, now: Date) {
        self.init(text: Self.left(by.timeIntervalSince(now)), tone: .soon)
        isStep = true
    }

    init(due: Date, now: Date) {
        let left = due.timeIntervalSince(now)
        if left > 0 {
            self.init(text: Self.left(left), tone: left <= 5 * 60 ? .soon : .onTime)
        } else {
            self.init(text: Age.text(-left).map { $0 + " late" } ?? "due now", tone: .late)
        }
    }

    public var words: String {
        switch tone {
        case .onTime, .soon: text + " left"
        case .late: text
        case .waited: "waited " + text
        }
    }

    private static func left(_ seconds: TimeInterval) -> String {
        guard seconds / 60 < Double(Int.max / 2) else { return "" }
        var m = Int((seconds / 60).rounded(.up))
        if m > 10, m < 60 { m = (m + 4) / 5 * 5 }
        if m > 90 * 60 { return "\((m + 720) / 1440)d" }
        return m < 60 ? "\(m)m" : Age.hours(Double(m), .up) + "h"
    }
}

public struct RowLinks: Equatable, Sendable {
    public var page: URL?
    public var session: URL?
    public var screen: URL?

    public init(page: URL? = nil, session: URL? = nil, screen: URL? = nil) {
        self.page = page
        self.session = session
        self.screen = screen
    }
}

public enum AppLink {
    public static let paradevScheme = "paradev"

    public static func session(_ workspace: String?) -> URL? {
        guard let id = workspace, id.range(of: #"^[A-Za-z0-9_-]{1,128}$"#, options: .regularExpression) != nil else {
            return nil
        }
        var c = URLComponents()
        c.scheme = paradevScheme
        c.host = "v2-workspace"
        c.path = "/" + id
        return c.url
    }

    public static func screen(_ mac: String?) -> URL? {
        return nil
    }

    public static func page(_ address: String?) -> URL? {
        guard let address, let url = URL(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    public static func web(_ address: String?) -> URL? {
        guard let address, let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased()),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

public struct SessionTarget: Equatable, Sendable, Identifiable {
    public let ws: String
    public var name: String
    public var host: String?

    public var id: String { ws }
    public var link: URL? { AppLink.session(ws) }

    public init?(ws: String?, name: String?, host: String? = nil) {
        guard let ws, AppLink.session(ws) != nil else { return nil }
        self.ws = ws
        self.name = name.flatMap { $0.isEmpty ? nil : $0 } ?? "Session"
        self.host = host
    }

    public init?(_ row: WorkspaceRow) { self.init(ws: row.id, name: row.name, host: row.host) }

    public init?(mac: String, name: String, in rows: [WorkspaceRow]) {
        func words(_ text: String?) -> [Substring]? { text?.split(whereSeparator: \.isWhitespace) }
        let found = rows.filter { $0.host == mac && words($0.name) == words(name) }
        guard found.count == 1 else { return nil }
        self.init(found[0])
    }

    public struct Facts: Equatable, Sendable {
        public var host: String?
        public var icon: String?
        public var stage: String?
        public var time: String?

        public var line: String { [host, stage, time].compactMap { $0 }.joined(separator: " · ") }
    }

    public func parts(_ row: WorkspaceRow?, halted: Bool = false, now: Date) -> Facts {
        func said(_ text: String?) -> String? { text?.isEmpty == false ? text : nil }
        let host = said(row?.host ?? host)
        if let row, isStopped(row, halted: halted) { return Facts(host: host, stage: "Stopped") }
        let stage = row.flatMap { $0.folder == .none ? $0.stage.map { $0.prefix(1).uppercased() + $0.dropFirst() } : $0.folder.title }
        let counts = row?.stage == "running" || row?.stage == "peek"
        let time = counts ? row?.countdown(now: now)?.words : row?.stepTime(now: now)?.words ?? row?.waitingSince.flatMap { Age.text(now.timeIntervalSince($0)) }
        return Facts(host: host, icon: row?.stageIcon, stage: said(stage), time: said(time))
    }

    public func facts(_ row: WorkspaceRow?, halted: Bool = false, now: Date) -> String { parts(row, halted: halted, now: now).line }

    public func isStopped(_ row: WorkspaceRow, halted: Bool) -> Bool { row.stage == "running" && halted && row.scheduled != true }
}

extension WorkspaceRow {
    public var stageIcon: String? { folder.icon.map { peek && stage == "running" ? "🔍" : $0 } }
}
