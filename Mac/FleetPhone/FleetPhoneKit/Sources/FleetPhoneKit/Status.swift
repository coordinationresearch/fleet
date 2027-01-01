import Foundation

/// One reading of your Macs: every session with its stage, and how many wait on you. Every field is optional, unknown ones
/// are ignored, and a time may come as epoch seconds or ISO 8601.
public struct Status: Decodable, Equatable, Sendable {
    /// When the Mac made this reading.
    public var at: Date?
    /// Every session on the Macs; nil when the reading has none to give.
    public var workspaces: [WorkspaceRow]?
    public var projects: [Project]?
    /// The sessions in Quick, Grill and Review; nil when the Mac can't say.
    public var waitingCount: Int?
    /// When the oldest Mac in that count was last read.
    public var waitingAt: Date?

    /// The sessions in this reading, one that two Macs list only once.
    public var sessionCount: Int? { workspaces.map { Set($0.map(\.id)).count } }

    /// This app reads only, so nothing below ever holds anything (StandIns.swift).
    public var questions: [Question] { [] }
    public var waiting: [Question] { [] }
    public var log: [Entry] { [] }
    public var started: [StartedPress] { [] }

    public init(at: Date? = nil, workspaces: [WorkspaceRow]? = nil, projects: [Project]? = nil, waitingCount: Int? = nil, waitingAt: Date? = nil) {
        (self.at, self.workspaces, self.projects, self.waitingCount, self.waitingAt) = (at, workspaces, projects, waitingCount, waitingAt)
    }

    enum CodingKeys: String, CodingKey {
        case at, workspaces, projects
        case waitingCount = "waiting", waitingAt = "waiting_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = Stamp.read(c, .at)
        workspaces = (try? c.decodeIfPresent([Lossy<WorkspaceRow>].self, forKey: .workspaces))?.compactMap(\.value)
        projects = (try? c.decodeIfPresent([Lossy<Project>].self, forKey: .projects))?.compactMap(\.value)
        waitingCount = try? c.decodeIfPresent(Int.self, forKey: .waitingCount)
        waitingAt = Stamp.read(c, .waitingAt)
    }

    public static func decode(_ data: Data) throws -> Status { try JSONDecoder().decode(Status.self, from: data) }
}
