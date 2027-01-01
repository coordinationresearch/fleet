import Foundation

/// What answers for the sessions' questions: it lists them, and sends the user's answers. The launcher goes without
/// when it's nil: the queue then has each waiting session with no question on its row, and nothing here can answer one.
nonisolated public protocol Inbox: Sendable {
    func status() async throws -> InboxReading
    /// Sends the press. Returns nil when the Inbox took it, else why not.
    func act(_ answer: Answer) async -> ActRefusal?
    /// Sends a press on a Codex question, and says how it went by that press's id.
    func press(_ answer: Answer) async -> PressWord
    /// What became of a press, asked by its id, or nil while there's no word. It sends nothing.
    func check(_ press: String, question: String) async -> PressWord?
}

/// One reading of the Inbox.
nonisolated public struct InboxReading: Decodable, Sendable, Equatable {
    public var questions: [Ask]
    /// Each sorted session's type by row id ("hostId|ws"). Empty from a worker that doesn't sort them yet.
    public var types: [String: SessionType]
    /// The Inbox sends nothing now (its kill switch). A status that doesn't say counts as off.
    public var off: Bool

    public init(questions: [Ask], types: [String: SessionType] = [:], off: Bool = false) {
        self.questions = questions
        self.types = types
        self.off = off
    }

    public init(from decoder: any Decoder) throws {
        struct Lossy: Decodable { var value: Ask?
            init(from decoder: any Decoder) throws { value = try? Ask(from: decoder) }
        }
        // A row that doesn't read, or has no type or one this launcher doesn't know, has no mark; the rest keep theirs.
        struct Session: Decodable { var id: String?, type: SessionType?
            enum CodingKeys: String, CodingKey { case id, type, hostId = "host_id" }
            init(from decoder: any Decoder) throws {
                guard let c = try? decoder.container(keyedBy: CodingKeys.self),
                      let ws = try? c.decode(String.self, forKey: .id),
                      let host = try? c.decode(String.self, forKey: .hostId) else { return }
                id = host + "|" + ws
                type = try? c.decode(SessionType.self, forKey: .type)
            }
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        questions = ((try? c.decodeIfPresent([Lossy].self, forKey: .questions)) ?? []).compactMap(\.value)
        off = (try? c.decode(Bool.self, forKey: .off)) ?? true
        types = [:]
        for row in (try? c.decodeIfPresent([Session].self, forKey: .workspaces)) ?? [] {
            if let id = row.id, let type = row.type { types[id] = type }
        }
    }

    enum CodingKeys: String, CodingKey { case questions, workspaces, off }
}

/// The Inbox's word on one press on a Codex question, by the press's own id: `Inbox.press` answers with it, and a
/// question's `answer` in a reading is the one that says how the question stands. A press on Claude's question has none.
nonisolated public struct PressWord: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable {
        /// On its way to Codex.
        case asking
        /// In Codex's queue: it takes it next.
        case queued
        /// It may have got there. Fleet is still checking, and won't send it again.
        case unknown
        case sent
        /// It may have got there, and nobody will ever say. The question can be answered again.
        case unclear
        /// Codex never got it.
        case lost
        /// It was never sent, and why.
        case refused
        /// Never sent, since Codex isn't open there any more.
        case closed
    }

    public var press: String
    public var state: State
    /// What the user reads.
    public var line: String
    /// The reply's words as the Inbox has them, until it went in; nil on any other press.
    public var words: String?

    public init(press: String, state: State, line: String, words: String? = nil) {
        self.press = press
        self.state = state
        self.line = line
        self.words = words
    }

    enum CodingKeys: String, CodingKey { case press, state, line, reason, words }

    /// A state this launcher doesn't know reads as `unknown`: it may have been sent.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String? {
            guard let value = try? c.decodeIfPresent(String.self, forKey: key) else { return nil }
            let line = value.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return line.isEmpty ? nil : line
        }
        self.init(press: try c.decode(String.self, forKey: .press),
                  state: State(rawValue: try c.decode(String.self, forKey: .state)) ?? .unknown,
                  line: text(.line) ?? text(.reason) ?? "May have been sent. Look in the session",
                  words: (try? c.decodeIfPresent(String.self, forKey: .words)).flatMap { $0.isEmpty ? nil : $0 })
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(press, forKey: .press)
        try c.encode(state, forKey: .state)
        try c.encode(line, forKey: .line)
        try c.encodeIfPresent(words, forKey: .words)
    }

    /// Nothing is settled yet, so no other answer goes under it.
    public var isOpen: Bool { [.asking, .queued, .unknown].contains(state) }
    /// The question waits for an answer again, so the user gets the words back. After `unclear` the first may have arrived.
    public var givesBack: Bool { [.lost, .refused, .closed, .unclear].contains(state) }

    /// Why a press at a terminal didn't go in, or nil when it did.
    var refusal: ActRefusal? {
        guard ![.sent, .queued].contains(state) else { return nil }
        let said = "Not sent: "  // The terminal says that itself.
        let why = line.hasPrefix(said) ? String(line.dropFirst(said.count)) : line
        return ActRefusal(why, mayHaveArrived: ![.refused, .lost, .closed].contains(state))
    }

    /// A press the Inbox hasn't said anything of: it may have gone.
    static func unheard(_ press: String) -> PressWord {
        PressWord(press: press, state: .unknown, line: "May have been sent. Fleet is checking and won't send it again")
    }

    /// The Inbox has no record of a press it should have one of.
    static func noRecord(_ press: String) -> PressWord {
        PressWord(press: press, state: .unclear, line: "Fleet has no record of it, so look in the session before you answer again")
    }

    /// An id for a press, which the Inbox keeps it by.
    public static func newPress() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }
}

/// One press on a Codex question, kept until it's known to be in, with the reply's words.
nonisolated public struct KeptPress: Codable, Sendable, Hashable {
    public var press: String
    public var question: String
    /// The queue row's id, "hostId|ws".
    public var row: String
    public var workspace: String
    /// Empty for Take rec, which has no words to lose.
    public var text: String
    /// The files that went with a reply.
    public var files: [String]?
    /// What the Inbox last said of it; nil until it has said anything.
    public var word: PressWord?

    public init(press: String, question: String, row: String, workspace: String, text: String = "", files: [URL] = [],
                word: PressWord? = nil) {
        self.files = files.isEmpty ? nil : files.map(\.path)
        self.press = press
        self.question = question
        self.row = row
        self.workspace = workspace
        self.text = text
        self.word = word
    }

    /// What the clipboard gets: the words, and where the files are on this Mac.
    public var copy: String { files.map { Paradev.codexText(text, paths: $0) } ?? text }

    /// The words are back with the user, because this press didn't go in or may not have.
    public var isBack: Bool { !text.isEmpty && word?.givesBack == true }
}

/// Up to three answers Fleet suggests to one question, as the Inbox's row and the terminals' board have them.
nonisolated public struct Suggestions: Codable, Hashable, Sendable {
    public struct Item: Codable, Hashable, Sendable {
        /// Its place, 1 to 3, which is also its key.
        public var n: Int
        public var text: String
        /// Whether one press may send it. Off, it only opens for editing.
        public var sends: Bool
        /// The Inbox's place for it, when `beside` moved it up. The board doesn't have it.
        var was: Int?

        private enum CodingKeys: String, CodingKey { case n, text, sends }

        public init(n: Int, text: String, sends: Bool = true) { (self.n, self.text, self.sends) = (n, text, sends) }
    }

    /// The one a reply came from. `edited`: it was open for editing, changed or not.
    public struct Pick: Equatable, Sendable {
        public var set: String
        public var n: Int
        public var edited: Bool

        public init(set: String, n: Int, edited: Bool) { (self.set, self.n, self.edited) = (set, n, edited) }
    }

    /// The Inbox's id for the answers drawn up together.
    public var set: String
    public var items: [Item]

    public init(set: String, items: [Item]) { (self.set, self.items) = (set, items) }

    /// The Inbox checks each one, so anything else in there is a shape this launcher doesn't know, and then it has none.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        (set, items) = (try c.decode(String.self, forKey: .set), try c.decode([Item].self, forKey: .items))
        let whole = !set.isEmpty && !items.isEmpty && Set(items.map(\.n)).count == items.count && items.allSatisfy {
            (1...3).contains($0.n) && !$0.text.isEmpty && $0.text == $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard whole else { throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "not suggested answers")) }
    }

    /// Those that fit beside the agent's recommendation, or nil. A bare yes never does: ⌥↩ there sends the recommendation's own
    /// words, and agents take a bare yes as a yes to all of it, also to a half the question didn't ask about. The ones after it
    /// move up a place, so the keys have no gap.
    var beside: Suggestions? {
        var kept = items.filter {
            !["yes", "yeah", "yep", "y"].contains($0.text.lowercased().filter { !$0.isWhitespace && !".,!".contains($0) })
        }
        for (i, item) in kept.enumerated() where item.n != i + 1 { (kept[i].n, kept[i].was) = (i + 1, item.n) }
        return kept.isEmpty ? nil : Suggestions(set: set, items: kept)
    }
}
