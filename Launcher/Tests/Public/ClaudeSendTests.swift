import Foundation
import Testing
@testable import LauncherCore

/// A thread on the desk's Mac with an agent in its terminal: a made-up ParaDev CLI in front of a made-up input box.
nonisolated private final class Pane: @unchecked Sendable {
    private let lock = NSLock()
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("claude-send-\(UUID().uuidString)")
    static let first = "11111111-1111-4111-8111-111111111111", second = "22222222-2222-4222-8222-222222222222"
    static let started = Date(timeIntervalSince1970: 1_800_000_000)

    /// What's in the box, what its Claude got, and every key pressed.
    var box = "", got: [String] = [], keys: [String] = []
    /// The rows right above the box.
    var menu = ""
    /// What the screen shows in place of the box.
    var instead: String?
    var agent = "claude", version = "2.1.358", session = first
    var since: Date?
    var programs: [ClaudeSessions.Program] = []
    /// Runs before each command, with its arguments, and answers in its place when it says something.
    var before: (Pane, [String]) -> CommandResult? = { _, _ in nil }
    /// Runs after each command that worked.
    var after: (Pane, [String]) -> CommandResult? = { _, _ in nil }

    init() {
        programs = [program(41)]
        write()
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    func program(_ pid: Int32, terminal: String = "t", workspace: String = "w", name: String = "/opt/bin/claude") -> ClaudeSessions.Program {
        ClaudeSessions.Program(pid: pid, born: Self.started, arguments: [name],
                               environment: ["SUPERSET_TERMINAL_ID": terminal, "SUPERSET_WORKSPACE_ID": workspace])
    }

    func record(_ pid: Int32) -> URL { home.appendingPathComponent(".claude/sessions/\(pid).json") }

    /// Claude's own record, as it is now.
    func write(_ pid: Int32 = 41, started: Date = started) {
        var record: [String: Any] = ["pid": pid, "sessionId": session, "version": version, "startedAt": started.timeIntervalSince1970 * 1000]
        if let since { record["sessionSince"] = since.timeIntervalSince1970 * 1000 }
        try! FileManager.default.createDirectory(at: self.record(pid).deletingLastPathComponent(), withIntermediateDirectories: true)
        try! JSONSerialization.data(withJSONObject: record).write(to: self.record(pid))
    }

    /// A /clear: the same Claude, in a new conversation.
    func clear() {
        (session, since, box) = (Self.second, Self.started.addingTimeInterval(500), "")
        write()
    }

    static let rule = String(repeating: "─", count: 60)
    static let status = "  ➜  garden git:(main)\n  ⏵⏵ auto mode on (shift+tab to cycle)"

    var screen: String { "⏺ Done.\n\n" + (instead ?? "\(menu)\(Self.rule)\n❯\u{a0}\(box)\n\(Self.rule)\n\(Self.status)") }

    var sends: ClaudeSessions { ClaudeSessions(home: home, inFront: { [self] in lock.withLock { programs } }, again: .zero) }

    var runner: FakeRunner {
        FakeRunner { [self] _, arguments in
            lock.withLock {
                if let answer = before(self, arguments) { return answer }
                let result = answer(arguments)
                return after(self, arguments) ?? result
            }
        }
    }

    private func answer(_ arguments: [String]) -> CommandResult {
        switch arguments.prefix(2) {
        case ["snapshot", "--workspace"]:
            return json(#"{"workspaces":[{"terminals":[{"id":"t","agent":{"id":"\#(agent)"}}]}]}"#)
        case ["terminals", "read"]:
            return CommandResult(code: 0, stdout: try! JSONSerialization.data(withJSONObject: ["text": screen]))
        case ["terminals", "send"]:
            if let text = arguments.first(where: { $0.hasPrefix("--text=") }) {
                keys.append("text")
                box += text.dropFirst(7)
            } else if arguments.last == "enter" {
                keys.append("enter")
                got.append(box)
                box = ""
            } else {
                keys.append(arguments.last ?? "")
                instead = nil
            }
            return json("{}")
        default:
            return CommandResult(code: 1, stderr: "unexpected")
        }
    }
}

nonisolated private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

nonisolated private func isRead(_ arguments: [String]) -> Bool { arguments.prefix(2) == ["terminals", "read"] }
nonisolated private func isText(_ arguments: [String]) -> Bool { arguments.contains { $0.hasPrefix("--text=") } }
nonisolated private func isEnter(_ arguments: [String]) -> Bool { arguments.last == "enter" }

/// A message to a Claude on this Mac, as the public launcher sends it.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ClaudeSendTests {
    fileprivate let thread = Pane()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claude-send-\(UUID().uuidString)")

    fileprivate func outbox(_ change: (inout ClaudeCourier) -> Void = { _ in }) -> Outbox {
        var courier = ClaudeCourier(sessions: thread.sends, draws: .milliseconds(60), pause: .milliseconds(5))
        change(&courier)
        var paradev = Paradev(runner: thread.runner, cli: "/p", hosts: .deskAndShed)
        (paradev.courier, paradev.repaintWait) = (courier, .zero)
        let box = Outbox(paradev: paradev, drafts: Drafts(folder: dir), now: { Pane.started.addingTimeInterval(100) }, pid: 1, alive: { _ in true })
        box.pause = { _ in }
        box.follows = false
        return box
    }

    func message(_ text: String = "water the beds", on mac: Mac = .desk) -> ThreadMessage {
        ThreadMessage(workspaceId: "w", name: "Raised beds", mac: mac, text: text)
    }

    func press(_ box: Outbox, _ message: ThreadMessage) async -> Outbox.Outcome? {
        var message = message
        message.warned = box.offered.first { $0.id == message.id }?.mayHaveArrived ?? false
        guard case .saved(let id) = await box.save(message) else { return nil }
        return await box.send(id, message)
    }

    /// Why it's "Not sent", or nil when it's something else.
    func refusal(_ outcome: Outbox.Outcome?) -> String? {
        guard case .kept(let one)? = outcome, !one.mayHaveArrived, one.state == .stopped else { return nil }
        return one.why
    }

    func unsure(_ outcome: Outbox.Outcome?) -> Bool {
        guard case .kept(let one)? = outcome else { return false }
        return one.mayHaveArrived && one.state == .unsure
    }

    var untouched: Bool { thread.keys.isEmpty && thread.got.isEmpty }

    // MARK: The right conversation

    @Test func itArrivesOnce() async {
        let box = outbox()
        #expect(await press(box, message()) == .sent)
        #expect(thread.got == ["water the beds"] && thread.keys == ["text", "enter"])
        #expect(box.offered.isEmpty)
    }

    @Test func linesAndFilesGoAsOneLine() async throws {
        let file = dir.appendingPathComponent("plan.txt")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("beds".utf8).write(to: file)
        let one = ThreadMessage(workspaceId: "w", name: "Raised beds", mac: .desk, text: "see this\nand that", attachments: [file])
        #expect(await press(outbox(), one) == .sent)
        #expect(thread.got == ["see this and that · Attached: \(file.path)"])
    }

    @Test func aRetryAfterClearIsRefused() async {
        thread.instead = "Do you want to proceed?\n❯ 1. Yes\n  2. No"
        let box = outbox(), one = message()
        #expect(refusal(await press(box, one)) == ClaudeCourier.hasText)
        thread.instead = nil
        thread.clear()
        #expect(refusal(await press(box, one)) == KeptMessage.elsewhere)
        #expect(untouched)
    }

    @Test func aConversationThatCameAfterReturnIsRefused() async {
        thread.clear()
        #expect(refusal(await press(outbox(), message())) == KeptMessage.left)
        #expect(untouched)
    }

    @Test func aClearBeforeReturnIsFine() async {
        (thread.session, thread.since) = (Pane.second, Pane.started.addingTimeInterval(50))
        thread.write()
        #expect(await press(outbox(), message()) == .sent)
    }

    @Test func noRecordSendsNothing() async throws {
        try FileManager.default.removeItem(at: thread.record(41))
        #expect(refusal(await press(outbox(), message())) == KeptMessage.unnamed)
        try Data("{".utf8).write(to: thread.record(41))
        #expect(refusal(await press(outbox(), message("again"))) == KeptMessage.unnamed)
        #expect(untouched)
    }

    /// Its record didn't read at first, and by the second try a shell was in front.
    @Test func aClaudeThatLeftTheFrontBeforeTheSecondTryGetsNothing() async throws {
        let whole = try Data(contentsOf: thread.record(41)), looks = Counter()
        try Data("{".utf8).write(to: thread.record(41))
        let box = outbox { [thread] courier in
            courier.sessions.inFront = {
                guard looks.next() > 1 else { return thread.programs }
                try whole.write(to: thread.record(41))
                return []
            }
        }
        #expect(refusal(await press(box, message())) == ClaudeSessions.ended)
        #expect(looks.count == 2 && untouched)
    }

    /// Only one with no `sessionSince` at all is an ordinary record of a Claude that stayed in its first conversation.
    @Test(arguments: [#""sessionSince":null"#, #""sessionSince":true"#, #""sessionSince":"today""#, #""sessionSince":1e999"#, #""startedAt":null"#])
    func aRecordThatDoesntSaySinceWhenSendsNothing(_ change: String) async throws {
        let fields = [#""pid":41"#, #""sessionId":"\#(Pane.first)""#, #""version":"2.1.358""#]
            + (change.contains("startedAt") ? [] : [#""startedAt":\#(Int(Pane.started.timeIntervalSince1970) * 1000)"#])
        try Data("{\((fields + [change]).joined(separator: ","))}".utf8).write(to: thread.record(41))
        #expect(refusal(await press(outbox(), message())) == KeptMessage.unnamed)
        #expect(untouched)
        if change.contains("startedAt") { return }
        try Data("{\(fields.joined(separator: ","))}".utf8).write(to: thread.record(41))
        #expect(await press(outbox(), message("again")) == .sent)
    }

    @Test func aRecordAnEarlierProgramLeftCountsForNothing() async {
        thread.write(started: Pane.started.addingTimeInterval(-3600))
        #expect(refusal(await press(outbox(), message())) == KeptMessage.unnamed)
        #expect(untouched)
    }

    @Test func anOldClaudeCodeIsRefused() async {
        thread.version = "2.1.346"
        thread.write()
        #expect(refusal(await press(outbox(), message())) == ClaudeSessions.tooOld)
        #expect(untouched)
    }

    @Test func aRecordInItsOwnConfigFolderIsRead() async throws {
        let own = thread.home.appendingPathComponent("own")
        try FileManager.default.createDirectory(at: own.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: thread.record(41), to: own.appendingPathComponent("sessions/41.json"))
        thread.programs[0].environment["CLAUDE_CONFIG_DIR"] = own.path
        #expect(await press(outbox(), message()) == .sent)
    }

    @Test func twoClaudesInTheTerminalGetNothing() async {
        thread.programs.append(thread.program(42))
        thread.write(42)
        #expect(refusal(await press(outbox(), message())) == ClaudeSessions.two)
        #expect(untouched)
    }

    @Test func anotherTerminalsClaudeDoesntCount() async {
        thread.programs = [thread.program(42, terminal: "t9"), thread.program(43, name: "/bin/zsh")]
        #expect(refusal(await press(outbox(), message())) == ClaudeSessions.ended)
        thread.programs.append(thread.program(41))
        #expect(await press(outbox(), message("again")) == .sent)
    }

    @Test func aProgramThatCantBeReadIsNotTakenForNone() async {
        thread.programs = [ClaudeSessions.Program(pid: 41, born: Pane.started, arguments: nil)]
        #expect(refusal(await press(outbox(), message())) == KeptMessage.unnamed)
    }

    @Test func aTerminalInAnotherWorkspaceIsRefused() async {
        thread.programs = [thread.program(41, workspace: "w9")]
        #expect(refusal(await press(outbox(), message())) == ClaudeSessions.otherWorkspace)
        #expect(untouched)
    }

    @Test func anotherMacsClaudeIsRefused() async {
        #expect(refusal(await press(outbox(), message(on: .shed))) == ClaudeCourier.far)
        #expect(untouched)
    }

    // MARK: The box

    @Test func textInTheBoxStays() async {
        thread.box = "my own draft"
        #expect(refusal(await press(outbox(), message())) == ClaudeCourier.hasText)
        #expect(untouched && thread.box == "my own draft")
    }

    @Test func aDialogGetsNothing() async {
        thread.instead = "\(Pane.rule)\nDo you want to proceed?\n❯ 1. Yes\n  2. No"
        #expect(refusal(await press(outbox(), message())) == ClaudeCourier.hasText)
        #expect(untouched)
    }

    @Test func aLostBoxIsDrawnAgainOnce() async {
        thread.instead = Pane.status
        #expect(await press(outbox(), message()) == .sent)
        #expect(thread.keys == ["ctrl+l", "text", "enter"])
    }

    @Test func aDraftInALostBoxStays() async {
        (thread.instead, thread.box) = (Pane.status, "my own draft")
        #expect(refusal(await press(outbox(), message())) == ClaudeCourier.hasText)
        #expect(thread.keys == ["ctrl+l"] && thread.box == "my own draft")
    }

    @Test(arguments: [("path\\", ClaudeCourier.backslash), ("!ls", ClaudeCourier.shell), ("a\tb", ClaudeCourier.control),
                      ("a\u{1b}[A", ClaudeCourier.control), (String(repeating: "a", count: 801), ClaudeCourier.long)])
    func whatTheBoxWouldTakeAsSomethingElseIsRefused(_ text: String, _ why: String) async {
        #expect(refusal(await press(outbox(), message(text))) == why)
        #expect(untouched)
    }

    @Test func theLongestTextFits() { #expect(ClaudeCourier.refusal(String(repeating: "a", count: 800)) == nil) }

    // MARK: Claude's menu

    nonisolated static let context = "  ❯ /context          Show what fills the context\n    /doctor           Health-check your setup\n"
    nonisolated static let co = "  ❯ /coop             Counts the hens in the coop, with every\n                      egg of the day\n    /copy             Copy the last response\n"

    /// The menu comes with the text, as Claude draws it.
    func draws(_ menu: String) {
        thread.after = { thread, arguments in
            if isText(arguments) { thread.menu = menu }
            if isEnter(arguments) { thread.menu = "" }
            return nil
        }
    }

    @Test(arguments: [("/context", context), ("/reset", "  ❯ /clear (reset)    Start a new session\n"),
                      ("/compact the beds", ""), ("/zzqq", "  No commands match \"/zzqq\"\n"),
                      ("see /co", "    /coop             Counts the hens\n    /copy             Copy the last response\n"),
                      ("/context", "❯ /co\n\n" + context), ("/compact the beds", "  ❯ npm test\n\n✻ Baked for 11s\n")])
    func aCommandAsWrittenGoes(_ text: String, _ menu: String) async {
        draws(menu)
        #expect(await press(outbox(), message(text)) == .sent)
        #expect(thread.got == [text] && thread.keys == ["text", "enter"])
    }

    @Test(arguments: [("/co", co), ("/contex", context), ("/CONTEXT", context), ("/doctor", context), ("/clea", "  ❯ /clear (reset)    Start a new session\n"),
                      ("/add-dir /Us", "  ❯ usr/     directory\n    Users/   directory\n")])
    func aMenuOnAnotherCommandGetsNoEnter(_ text: String, _ menu: String) async {
        draws(menu)
        #expect(refusal(await press(outbox(), message(text))) == ClaudeCourier.menu + " " + ClaudeCourier.inBox)
        #expect(thread.keys == ["text"] && thread.got.isEmpty && thread.box == text)
    }

    /// Between the two looks, too.
    @Test func aMenuThatComesLateGetsNoEnter() async {
        var reads = 0
        thread.after = { thread, arguments in
            if isText(arguments) { reads = 0 }
            if isRead(arguments) { reads += 1 }
            if reads == 1, !thread.box.isEmpty { thread.menu = Self.co }
            return nil
        }
        #expect(refusal(await press(outbox(), message("/co"))) == ClaudeCourier.menu + " " + ClaudeCourier.inBox)
        #expect(thread.keys == ["text"])
    }

    // MARK: What changes on the way

    @Test func aClearWhileTheBoxIsReadStopsIt() async {
        // The read gives the new conversation's empty box.
        thread.before = { thread, arguments in
            if isRead(arguments), thread.session == Pane.first { thread.clear() }
            return nil
        }
        #expect(refusal(await press(outbox(), message())) == KeptMessage.elsewhere)
        #expect(untouched)
    }

    @Test func aClearWhileTheTextIsReadGetsNoEnter() async {
        var reads = 0
        thread.before = { thread, arguments in
            guard isRead(arguments), !thread.box.isEmpty else { return nil }
            reads += 1
            if reads == 2 {  // the look right before Enter
                let text = thread.box
                thread.clear()
                thread.box = text
            }
            return nil
        }
        let why = refusal(await press(outbox(), message()))
        #expect(why?.hasPrefix(KeptMessage.elsewhere) == true && why?.hasSuffix(ClaudeCourier.inBox) == true)
        #expect(thread.keys == ["text"] && thread.got.isEmpty)
    }

    @Test func aClearBeforeTheTextStopsIt() async {
        var reads = 0
        thread.before = { thread, arguments in
            // The first look is slow, so it's taken again, and by then the conversation is another.
            guard isRead(arguments) else { return nil }
            reads += 1
            usleep(120_000)
            if reads == 1 { thread.clear() }
            return nil
        }
        #expect(refusal(await press(outbox { $0.fresh = .milliseconds(100) }, message())) == KeptMessage.elsewhere)
        #expect(untouched)
    }

    @Test func aClearAfterTheTextGetsNoEnter() async {
        thread.after = { thread, arguments in
            if isText(arguments) {
                let text = thread.box
                thread.clear()
                thread.box = text
            }
            return nil
        }
        let why = refusal(await press(outbox(), message()))
        #expect(why?.hasPrefix(KeptMessage.elsewhere) == true && why?.hasSuffix(ClaudeCourier.inBox) == true)
        #expect(thread.keys == ["text"] && thread.got.isEmpty)
    }

    @Test func wordsTypedBesideItGetNoEnter() async {
        thread.after = { thread, arguments in
            if isText(arguments) { thread.box += " and mine" }
            return nil
        }
        #expect(refusal(await press(outbox(), message()))?.hasSuffix(ClaudeCourier.inBox) == true)
        #expect(thread.keys == ["text"])
    }

    @Test func aDialogOverTheTextGetsNoEnter() async {
        thread.after = { thread, arguments in
            if isText(arguments) { thread.instead = "Do you want to proceed?\n❯ 1. Yes\n  2. No" }
            return nil
        }
        #expect(unsure(await press(outbox(), message())), "its text can't be seen, so nobody can say")
        #expect(thread.keys == ["text"])
    }

    @Test func textThatLeftTheBoxMayHaveBeenSent() async {
        thread.after = { thread, arguments in
            if isText(arguments) { thread.box = "" }
            return nil
        }
        #expect(unsure(await press(outbox(), message())))
        #expect(thread.keys == ["text"])
    }

    /// The words may have gone in before it failed, and the user may have pressed Enter there before the look after it.
    @Test func aFailedTextWithAnEmptyBoxMayHaveBeenSent() async {
        thread.before = { _, arguments in isText(arguments) ? CommandResult(code: 1, stderr: "read ECONNRESET") : nil }
        let box = outbox(), one = message()
        #expect(unsure(await press(box, one)))
        #expect(box.offered.first { $0.id == one.id }?.mayHaveArrived == true, "the retry carries the warning")
        #expect(untouched)
    }

    @Test func aLostAnswerToTheTextGetsNoEnter() async {
        thread.after = { _, arguments in isText(arguments) ? CommandResult(code: 1, stderr: "timed out") : nil }
        let box = outbox(), one = message()
        #expect(refusal(await press(box, one))?.hasSuffix(ClaudeCourier.inBox) == true)
        thread.after = { _, _ in nil }
        #expect(refusal(await press(box, one)) == ClaudeCourier.hasText, "what's in the box isn't typed twice")
        #expect(thread.keys == ["text"])
    }

    @Test func aLostAnswerToEnterIsAQuestion() async {
        thread.after = { _, arguments in isEnter(arguments) ? CommandResult(code: 1, stderr: "timed out") : nil }
        let box = outbox(), one = message()
        #expect(unsure(await press(box, one)))
        #expect(thread.got == ["water the beds"])
        for _ in 0..<5 { await box.check() }
        #expect(thread.got.count == 1, "it never sends again by itself")
    }

    @Test func aTextThatStaysAfterEnterIsAQuestion() async {
        thread.after = { thread, arguments in
            if isEnter(arguments) { thread.box = thread.got.removeLast() }
            return nil
        }
        #expect(unsure(await press(outbox(), message())))
        #expect(thread.keys == ["text", "enter"])
    }

    @Test func anotherConversationAfterEnterIsAQuestion() async {
        thread.after = { thread, arguments in
            if isEnter(arguments) { thread.clear() }
            return nil
        }
        #expect(unsure(await press(outbox(), message())))
    }

    @Test func aCommandThatGoesToAnotherConversationWasSent() async {
        thread.after = { thread, arguments in
            if isEnter(arguments) { thread.clear() }
            return nil
        }
        guard case .sent? = await press(outbox(), message("/clear")) else { return #expect(Bool(false), "it's sent") }
        #expect(thread.got == ["/clear"])
    }

    @Test func aWorkingClaudeQueuesIt() async {
        thread.after = { thread, arguments in
            if isEnter(arguments) { thread.box = "Press up to edit queued messages" }
            return nil
        }
        #expect(await press(outbox(), message()) == .sent)
    }

    @Test func looksThatTakeTooLongTypeNothing() async {
        #expect(refusal(await press(outbox { $0.fresh = .zero }, message())) == ClaudeCourier.slow)
        #expect(untouched)
    }

    @Test func twoMessagesForOneTerminalGoInTurn() async {
        let box = outbox()
        async let a = press(box, message("water the beds")), b = press(box, message("then the pots"))
        #expect(await [a, b] == [.sent, .sent])
        #expect(thread.keys == ["text", "enter", "text", "enter"])
        #expect(Set(thread.got) == ["water the beds", "then the pots"])
    }

    // MARK: Codex

    @Test func aCodexThreadOpensWithItsWordsKept() async {
        thread.agent = "codex"
        let box = outbox(), one = message()
        guard case .opens(let kept)? = await press(box, one) else { return #expect(Bool(false), "it opens") }
        #expect(kept.text == one.text && kept.why == Outbox.codexOpens && !kept.mayHaveArrived)
        #expect(box.offered.map(\.id) == [one.id])
        guard case .opens? = await press(box, one) else { return #expect(Bool(false), "again") }
        thread.agent = "none"
        guard case .opens? = await press(box, one) else { return #expect(Bool(false), "with its Codex gone") }
        #expect(untouched)
    }

    /// Another build of the launcher shares the folder, and its Codex messages have keys.
    @Test func aKeyThisBuildCantAskAboutIsLeftAlone() async throws {
        let drafts = Drafts(folder: dir)
        var one = KeptMessage(message(), at: Pane.started, pid: 7)
        (one.agent, one.terminal, one.keys, one.state) = (.codex, "t", [Pane.started], .queued)
        try drafts.create(one)
        let box = outbox()
        await box.tend()
        for _ in 0..<3 { await box.check() }
        #expect(drafts.load().messages.map(\.state) == [.queued])
        #expect(untouched)
    }
}

@Suite struct ClaudeSessionsTests {
    @Test func macOSSaysWhatAProgramWasStartedWith() throws {
        let mine = try #require(ClaudeSessions.launch(getpid()))
        #expect(mine.arguments == CommandLine.arguments)
        #expect(mine.environment["HOME"] == ProcessInfo.processInfo.environment["HOME"])
        #expect(ClaudeSessions.launch(-5) == nil)
        for program in try ClaudeSessions.programs() { #expect(program.pid > 0 && program.born < Date.now.addingTimeInterval(1)) }
    }
}
