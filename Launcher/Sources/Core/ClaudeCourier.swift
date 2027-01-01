import Foundation

/// Types to a Claude on this Mac through ParaDev's CLI alone. It never sends to Codex, whose messages need a queue.
///
/// It looks at the conversation, the box and the conversation again, types into an empty box, looks at all of it again, and
/// presses Enter only when the box shows exactly the message and Enter would send that. A look too old to go by is taken
/// again. One gap stays before the text and one before Enter, each as long as one command takes to start: a question Claude
/// asks in that time gets the key.
struct ClaudeCourier: Courier {
    var sessions = ClaudeSessions()
    /// How long a look may take and still count.
    var fresh: Duration = .seconds(2)
    /// How long Claude gets to draw the typed text, and to take it after Enter.
    var draws: Duration = .seconds(3)
    var pause: Duration = .milliseconds(100)

    var keys: (any KeyedSends)? { nil }

    /// Claude shows a longer paste as "[Pasted text #1]" (2.1.358), and then nobody can say what's in its box.
    nonisolated static let longest = 800

    nonisolated static let far = "Fleet can only send to a Claude on this Mac; open the thread instead."
    nonisolated static let hasText = "Its input box has text or a question open; open it instead"
    nonisolated static let slow = "This Mac is too slow now to send it safely. Try again."
    nonisolated static let shell = "Claude would run it as a shell command."
    nonisolated static let backslash = "Claude takes Return after a \\ as a new line. Take the \\ off the end."
    nonisolated static let control = "It has a tab or another control character, which Claude's input box would take as a key."
    nonisolated static let long = "It's over \(longest) characters with its files' paths, too long to check in Claude's input box; open the thread and paste it."
    nonisolated static let menu = "Claude's menu would run something else than what's written."
    nonisolated static let inBox = "It wasn't sent, and its text is in the input box there."

    /// The terminals being typed in, since two messages for one would mix in its box.
    private static var typing: Set<String> = []

    func conversation(for one: KeptMessage, _ agent: ThreadAgent, _ terminal: String, on mac: Mac, with paradev: Paradev) async throws -> String {
        guard mac == paradev.here else { throw ParadevError(Self.far) }
        return try await sessions.conversation(for: one, in: terminal)
    }

    /// Why Claude's box would take it as something else than a message, or can't show all of it.
    static func refusal(_ text: String) -> String? {
        if text.isEmpty { return "There's nothing to send." }
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return control }
        if text.hasPrefix("!") { return shell }
        if text.hasSuffix("\\") { return backslash }
        return text.utf16.count > longest ? long : nil
    }

    func type(_ message: ThreadMessage, to terminal: String, holding lock: FileHandle?, with paradev: Paradev,
              still: () async throws -> Void) async throws {
        guard message.mac == paradev.here else { throw ParadevError(Self.far) }
        let files = await SamePicture.removeCopies(from: message.attachments, unchecked: message.unchecked)
        let text = Paradev.messageText(message.text, paths: try await paradev.copy(files, to: nil, on: message.mac))
            .trimmingCharacters(in: .whitespaces)
        if let refusal = Self.refusal(text) { throw ParadevError(refusal) }
        while !Self.typing.insert(terminal).inserted { try await Task.sleep(for: pause) }
        defer { Self.typing.remove(terminal) }

        let there = Terminal(paradev: paradev, typist: lock.map(paradev.runner.holding) ?? paradev.runner,
                             place: ["--workspace", message.workspaceId] + message.mac.hostArguments(from: paradev.here) + ["--terminal", terminal])
        if try await look(there, still, { $0.empty }) == .redraw {
            // ParaDev's copy of a background terminal's screen can lose the box until Claude draws it again. A draft
            // in it survives Ctrl+L, and the next look shows it.
            _ = await there.press("--keys", "ctrl+l")
            try await Task.sleep(for: paradev.repaintWait)
            guard try await look(there, still, { $0.empty }) == .fits else { throw ParadevError(Self.hasText) }
        }

        let staged = await there.press("--text=" + text, "--no-submit")
        do {
            guard staged.ok else { throw ParadevError(staged.reason) }
            let ready = { (box: ClaudeBox) in box.holds(text) && box.runs(text) }
            guard await waits(there, ready), try await look(there, still, ready) == .fits else {
                throw ParadevError("The thread changed as it was typed.")
            }
        } catch {
            // No Enter went from here. Only when its words aren't in the box could someone have pressed it there.
            let box = await there.screen()?.box
            if let box, box.shows(text) {
                throw ParadevError(KeptMessage.sentence(box.runs(text) ? error.localizedDescription : Self.menu) + " " + Self.inBox)
            }
            // A command that failed counts too: ParaDev's CLI can lose its connection after the words went in.
            throw UnconfirmedSend(reason: "its text left the box or can't be seen, with no Enter from here: \(error.localizedDescription)")
        }

        let entered = await there.press("--keys", "enter")
        guard entered.ok else { throw UnconfirmedSend(reason: entered.reason) }
        guard await waits(there, { $0.took(text) }) else { throw UnconfirmedSend(reason: "its box didn't let go of the text after Enter") }
        // A command such as /clear goes to another conversation itself.
        if text.hasPrefix("/") { return }
        // An empty box says nothing of this conversation when another came meanwhile.
        do { try await still() } catch { throw UnconfirmedSend(reason: "after Enter: \(error.localizedDescription)") }
    }

    private enum Look { case fits, redraw }

    /// Looks at the conversation and at the box, right before a key. Throws unless both are as they have to be. The
    /// conversation is looked at on both sides of the box, or a /clear meanwhile would pass the new one's box for the old one's.
    private func look(_ there: Terminal, _ still: () async throws -> Void, _ fits: (ClaudeBox) -> Bool) async throws -> Look {
        for _ in 0..<3 {
            let began = ContinuousClock.now  // goes on while the Mac sleeps
            try await still()
            let screen = try await there.read()
            try await still()
            let found: Look
            if let box = screen.box, fits(box) {
                found = .fits
            } else if screen.lost {
                found = .redraw
            } else {
                throw ParadevError(Self.hasText)
            }
            if ContinuousClock.now - began < fresh { return found }
        }
        throw ParadevError(Self.slow)
    }

    /// Whether the box gets as `fits` wants it: ParaDev's CLI answers before Claude draws.
    private func waits(_ there: Terminal, _ fits: (ClaudeBox) -> Bool) async -> Bool {
        let end = ContinuousClock.now + draws
        while true {
            if let box = await there.screen()?.box, fits(box) { return true }
            guard ContinuousClock.now < end, (try? await Task.sleep(for: pause)) != nil else { return false }
        }
    }
}

/// One terminal, through ParaDev's CLI.
private struct Terminal {
    let paradev: Paradev
    /// Runs what types, with the message's lock.
    let typist: any CommandRunner
    let place: [String]

    func read() async throws -> ClaudeBox.Screen {
        let result = await paradev.runner.run(paradev.cli, ["terminals", "read"] + place + ["--max-lines", "40", "--json"], timeout: 10)
        guard result.ok else { throw ParadevError(result.reason) }
        guard let screen = ClaudeBox.Screen(result.stdout) else { throw ParadevError("Paradev didn't show its screen.") }
        return screen
    }

    func screen() async -> ClaudeBox.Screen? { try? await read() }

    /// Everything this courier types goes through here. A short time, so a key can't go long after the look before it.
    func press(_ keys: String...) async -> CommandResult {
        await typist.run(paradev.cli, ["terminals", "send"] + place + keys, timeout: 5)
    }
}
