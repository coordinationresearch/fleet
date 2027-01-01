import Foundation

/// How the outbox's messages get to an agent. A build has one: the parts that need a program of its own say no with a nil.
protocol Courier: Sendable {
    /// Which conversation is open in that terminal, when the message may go there: the one it's for, or for a message that
    /// names none, one that was open when you pressed Return. Throws, in words you read, on anything but a clear yes.
    func conversation(for one: KeptMessage, _ agent: ThreadAgent, _ terminal: String, on mac: Mac, with paradev: Paradev) async throws -> String

    /// Types it to Claude and presses Enter, once. `still` throws when the terminal has another conversation than the
    /// message's, and runs before each look at the box. Each command that types has `lock` as its input. An
    /// `UnconfirmedSend` means that Claude may have it, and any other error that it surely doesn't.
    func type(_ message: ThreadMessage, to terminal: String, holding lock: FileHandle?, with paradev: Paradev,
              still: () async throws -> Void) async throws

    /// Sends to Codex by a key, once for each. nil when nothing here can, and then its thread opens instead.
    var keys: (any KeyedSends)? { get }
}

/// Sends that a message's Mac remembers by their key, so asking twice sends once. nil is no answer.
protocol KeyedSends: Sendable {
    /// Sends the message's newest key. `first` is for the one ask of a key made by the save right before it.
    func send(_ one: KeptMessage, to agent: ThreadAgent, first: Bool, on mac: Mac, with paradev: Paradev) async -> KeyAnswer?
    /// What became of its nth key. It sends nothing, and a key that Mac never saw can't send from then on.
    func settle(_ one: KeptMessage, key n: Int, on mac: Mac, with paradev: Paradev) async -> KeyAnswer?
}

/// What a Mac said about one key.
nonisolated struct KeyAnswer: Sendable {
    /// "sent", "arrived", "queued", "lost", "refused" or "unknown".
    var word: String
    /// As you read it.
    var why: String
    var session: String?
    /// It surely sent nothing, and the key can still be asked with.
    var unused: Bool
    /// The key never got to that Mac.
    var neverCame: Bool
}
