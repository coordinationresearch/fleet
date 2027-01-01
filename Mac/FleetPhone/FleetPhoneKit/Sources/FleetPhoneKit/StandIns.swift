import Foundation

// The app only reads. The code it shares with its author's own app also handles questions to answer, presses waiting to be
// sent, and pages, so those types are here by name with no cases: the compiler then proves none can exist, and the code that
// handles them can't run. Never add a case.

/// A question a session asks, to answer from the phone.
public enum Question: Equatable, Sendable, Identifiable {
    public var id: String { switch self {} }
    public var workspace: String? { switch self {} }
    public var host: String? { switch self {} }
    public var ws: String? { switch self {} }
    public var hostID: String? { switch self {} }
    public var stage: String? { switch self {} }
    public var ask: String? { switch self {} }
    public var decision: String? { switch self {} }
    public var outbox: String? { switch self {} }
    public var score: Double? { switch self {} }
    public var waitingSince: Date? { switch self {} }
    public var actions: [Action] { switch self {} }
    public var isHeld: Bool { switch self {} }
    public var isSure: Bool { switch self {} }
}

/// The names of a question's buttons, which the list's order asks for. With no question there is none to press.
public enum Action: Sendable { case take, reply }

/// A line in the log of what became of a question.
public enum Entry: Equatable, Sendable {
    public var at: Date? { switch self {} }
    public var kind: String? { switch self {} }
    public var id: String? { switch self {} }
    public var decision: String? { switch self {} }
}

/// A new session on its way from the phone to a Mac.
public enum OutboxEntry: Equatable, Sendable, Identifiable {
    public var id: String { switch self {} }
    public var isQuiet: Bool { switch self {} }
    var row: WorkspaceRow { switch self {} }
}

/// Something a session has ready to open.
public enum PreparedAction: Decodable, Equatable, Sendable {
    public init(from decoder: Decoder) throws { throw none(decoder) }
}

/// One of a session's pages.
public enum PageRef: Decodable, Equatable, Sendable {
    public init(from decoder: Decoder) throws { throw none(decoder) }
}

public enum PrivatePage: Decodable, Equatable, Sendable {
    public init(from decoder: Decoder) throws { throw none(decoder) }
}

public enum PrivateRow: Equatable, Sendable {
    static func read<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> PrivateRow? { nil }
}

private func none(_ decoder: Decoder) -> DecodingError {
    .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "this app has none"))
}
