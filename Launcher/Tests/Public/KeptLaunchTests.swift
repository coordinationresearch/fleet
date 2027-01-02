import Foundation
import Testing
@testable import LauncherCore

/// The prompts of sessions that didn't start, or may have, each in a folder of the test's own.
@Suite struct KeptLaunchTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("launches-" + UUID().uuidString)
    private let shot = URL(fileURLWithPath: "/shots/a.png")

    private final class Reporter: LaunchReporter {
        var failures: [String] = []
        var skipped: [String] = []
        func launchStarted(_ plan: LaunchPlan, id: UUID) {}
        func launchNamed(_ plan: LaunchPlan, id: UUID, title: String) {}
        func launchSucceeded(_ plan: LaunchPlan, id: UUID, workspace: CreatedWorkspace, title: String) {}
        func launchFailed(_ plan: LaunchPlan, message: String) { failures.append(message) }
        func launchSkipped(_ plan: LaunchPlan, arguments: [String]) { skipped = arguments }
    }

    /// Holds the commands `hold` picks until the launcher that ran them is gone.
    nonisolated private final class Held: CommandRunner, @unchecked Sendable {
        let hold: @Sendable ([String]) -> Bool
        private let reached = AsyncStream<Void>.makeStream()
        init(_ hold: @escaping @Sendable ([String]) -> Bool) { self.hold = hold }

        func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async -> CommandResult {
            if hold([executable] + arguments) {
                reached.continuation.yield()
                try? await Task.sleep(for: .seconds(600))
            }
            return json("{}")
        }
        func isHolding() async { for await _ in reached.stream { return } }
    }

    nonisolated private final class Tries: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    private func store(pid: Int32 = 1, alive: Bool = false) -> KeptLaunches {
        KeptLaunches(drafts: Drafts(folder: dir), pid: pid, alive: { _ in alive })
    }

    private func model(_ runner: any CommandRunner) -> LauncherModel {
        let m = LauncherModel(paradev: Paradev(runner: runner, cli: "/cli", hosts: .deskAndShed))
        m.apply(projects: [garden])
        return m
    }

    /// What AppDelegate does with the list and a failure.
    private func join(_ m: LauncherModel, _ launches: KeptLaunches) {
        launches.changed = { m.apply(messages: launches.offered) }
        launches.failed = { one in if !one.mayHaveArrived { m.unsent(one.message(in: .deskAndShed)) } }
    }

    /// Return on "garden: fix the timer", as AppDelegate takes it.
    private func press(_ m: LauncherModel, _ launches: KeptLaunches, _ runner: any CommandRunner, dryRun: Bool = false,
                       reporter: Reporter? = nil) async throws {
        guard case .launch(let plan) = m.press(.enter) else { throw CancellationError() }
        let kept = m.kept(plan)
        m.reset()
        guard await launches.begin(kept) else { return }
        let launcher = Launcher(paradev: Paradev(runner: runner, cli: "/cli", hosts: .deskAndShed), namer: Namer(runner: runner, script: "/name.py"), dryRun: dryRun)
        launcher.launches = launches
        launcher.reporter = reporter
        await launcher.start(plan, keeping: kept.id)
    }

    private func typed(_ m: LauncherModel) {
        m.open()
        m.setQuery("garden: fix the timer")
        m.attach(screenshots: [(shot, "Screenshot a", nil)])
    }

    private var onDisk: [KeptMessage] { Drafts(folder: dir).load().messages }

    private func create(_ result: CommandResult) -> FakeRunner {
        FakeRunner { exe, _ in exe == "/cli" ? result : json(#"{"title":"T","branchName":"b"}"#) }
    }

    @Test func aRefusedLaunchComesBackWhole() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let runner = create(CommandResult(code: 1, stderr: "Error: Project is not set up on this host\n"))
        let m = model(runner), launches = store(), reporter = Reporter()
        join(m, launches)
        typed(m)
        try await press(m, launches, runner, reporter: reporter)
        #expect(reporter.failures.isEmpty)
        let one = try #require(launches.offered.first)
        #expect(one.toastTitle == "Couldn't start Garden")
        #expect(one.toast == "Error: Project is not set up on this host. Your prompt is in the launcher. Click to bring it back.")
        #expect(onDisk.map(\.text) == ["garden: fix the timer"] && onDisk.first?.files == [shot.path])

        m.open()
        #expect(m.query == "garden: fix the timer")
        #expect(m.attachments == [shot])
        #expect(m.notice == "Error: Project is not set up on this host.")
        m.attach(screenshots: [(shot, "Screenshot a", nil), (URL(fileURLWithPath: "/shots/b.png"), "Screenshot b", nil)])
        #expect(m.attachments == [shot])

        // Return starts it under the same file, which goes once the session is there.
        try await press(m, launches, create(json(#"{"workspace":{"id":"w5"}}"#)))
        #expect(onDisk.isEmpty && launches.offered.isEmpty && m.messages.isEmpty)
    }

    /// ParaDev may have made the workspace before each of these.
    @Test(arguments: [CommandResult(code: 15, timedOut: true), CommandResult(code: 0, stdout: Data("half".utf8)),
                      CommandResult(code: 1, stderr: "Error: fetch failed")])
    func aLaunchThatMayHaveStartedNeverComesBackByItself(_ result: CommandResult) async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let runner = create(result), m = model(runner), launches = store()
        join(m, launches)
        typed(m)
        try await press(m, launches, runner)
        m.open()
        #expect(m.query.isEmpty)
        #expect(m.rows.map(\.title) == ["Started Garden?"])
        #expect(m.keyHints.map(\.label) == ["bring back", "more"])
        #expect(m.press(.commandEnter) == .stay, "it has no thread to open")
        #expect(m.query == "garden: fix the timer" && m.attachments == [shot])
        #expect(m.notice?.hasSuffix("It may have started, so starting it again may make a second one.") == true)
        #expect(runner.calls.filter { $0.first == "/cli" }.count == 1)

        // A refusal of the second try says nothing of the first.
        try await press(m, launches, create(CommandResult(code: 1, stderr: "Error: No active organization")))
        #expect(launches.offered.map(\.title) == ["Started Garden?"])
    }

    /// A file of `megabytes` that takes no room on the disk.
    private func file(_ name: String, _ megabytes: UInt64) throws -> URL {
        let folder = dir.appendingPathComponent("files"), file = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: megabytes * 1024 * 1024)
        try handle.close()
        return file
    }

    private func start(_ files: [URL], on mac: Mac, _ runner: FakeRunner, _ reporter: Reporter = Reporter()) async -> CreatedWorkspace? {
        let launcher = Launcher(paradev: Paradev(runner: runner, cli: "/cli", hosts: .deskAndShed), namer: Namer(runner: runner, script: "/name.py"))
        launcher.reporter = reporter
        return await launcher.start(LaunchPlan(target: .scratch, prompt: "why is\nthis slow", agent: .claude, mac: mac, attachments: files))
    }

    private static let sent = "Library/Caches/paradev-launcher/sent/"
    private let rented = Mac(key: "L", label: "Loft", hostId: "f0", sshAlias: "loft", rented: true)

    @Test func aFileParaDevCantCarryStaysHereForTheAgentToFetch() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let shot = try file("a.png", 1), video = try file("Screen Recording 1.mov", 120), log = try file("b.log", 21)
        let runner = create(json(#"{"workspace":{"id":"w5"}}"#))
        #expect(await start([shot, video, log], on: .shed, runner)?.id == "w5")
        let calls = Array(runner.calls.dropFirst())  // the name
        #expect(calls.map { $0[0] } == ["/bin/mkdir", "/bin/cp", "/cli"], "nothing crosses the link before the session is there")
        let kept = try #require(calls[1].last), made = calls[2]
        #expect(calls[1].contains(video.path) && kept.hasPrefix(NSHomeDirectory() + "/" + Self.sent) && kept.hasSuffix("/Screen-Recording-1.mov"))
        let prompt = made[try #require(made.firstIndex(of: "--prompt")) + 1]
        #expect(prompt.hasPrefix("why is\nthis slow · Attached: desk-mac:" + kept.dropFirst(NSHomeDirectory().count + 1) + " (desk-mac: is another Mac."))
        #expect(made.suffix(5) == ["--attachment", shot.path, "--attachment", log.path, "--json"], "the rest fit, so they go as before")
    }

    @Test func aLargeFileForThisMacIsItsPath() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = try file("a.mov", 30), runner = create(json(#"{"workspace":{"id":"w5"}}"#))
        #expect(await start([video], on: .desk, runner) != nil)
        let calls = Array(runner.calls.dropFirst())
        #expect(calls.map { $0[0] } == ["/bin/mkdir", "/bin/cp", "/cli"])
        let prompt = calls[2][try #require(calls[2].firstIndex(of: "--prompt")) + 1]
        #expect(prompt.hasPrefix("why is\nthis slow · Attached: ~/" + Self.sent) && prompt.hasSuffix("/a.mov") && !calls[2].contains("--attachment"))
    }

    /// A dry run says the command a launch runs, but for the copies' folder, whose name is new each time.
    @Test func aDryRunNamesALargeFileAsALaunchDoes() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = [try file("a.png", 1), try file("a.mov", 30)]
        func plain(_ arguments: [String]) -> [String] {
            arguments.map { $0.replacing(/sent\/[0-9A-F-]{36}/, with: "sent/X") }
        }
        for mac in [Mac.desk, .shed, rented] {
            let runner = create(json(#"{"workspace":{"id":"w5"}}"#)), reporter = Reporter()
            let paradev = Paradev(runner: runner, cli: "/cli", hosts: .deskAndShed)
            let plan = LaunchPlan(target: .project(garden), prompt: "p", agent: .claude, mac: mac, attachments: files)
            let dry = Launcher(paradev: paradev, namer: Namer(runner: runner, script: "/name.py"), dryRun: true, suffix: { "s" })
            dry.reporter = reporter
            await dry.start(plan)
            #expect(!runner.calls.contains { ["/cli", "/bin/cp", "/bin/mkdir", "/usr/bin/scp", "/usr/bin/ssh"].contains($0[0]) })
            await Launcher(paradev: paradev, namer: Namer(runner: runner, script: "/name.py"), suffix: { "s" }).start(plan)
            let ran = try #require(runner.calls.last { $0[0] == "/cli" })
            #expect(plain(reporter.skipped) == plain(Array(ran.dropFirst())) && !reporter.skipped.contains(files[1].path))
        }
    }

    /// It can't reach the user's Macs, so the file goes there before the session does.
    @Test func aRentedMacIsSentItsLargeFile() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = try file("a.mov", 30), runner = create(json(#"{"workspace":{"id":"w5"}}"#))
        #expect(await start([video], on: rented, runner) != nil)
        let calls = Array(runner.calls.dropFirst())
        #expect(calls.map { $0[0] } == ["/usr/bin/ssh", "/usr/bin/scp", "/cli"])
        #expect(calls[1].last?.hasPrefix("loft:" + Self.sent) == true && calls[2].contains { $0.hasSuffix("/a.mov") && $0.contains("Attached: ~/") })
    }

    @Test func filesThatFitTogetherAreLeftToParaDev() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let two = try [file("a.mov", 11), file("b.mov", 11)], runner = create(json(#"{"workspace":{"id":"w5"}}"#))
        #expect(await start(two, on: .shed, runner) != nil)
        #expect(runner.calls.dropFirst().map { $0[0] } == ["/cli"])
        // With a third they don't fit, so the largest stays.
        let three = try two + [file("c.mov", 12)], more = create(json(#"{"workspace":{"id":"w5"}}"#))
        #expect(await start(three, on: .shed, more) != nil)
        #expect(more.calls.filter { $0[0] == "/bin/cp" }.map { $0.contains(three[2].path) } == [true])
    }

    @Test func aCopyThatFailsStartsNothingAndLeavesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = try file("a.mov", 30), reporter = Reporter()
        let runner = FakeRunner { exe, _ in exe == "/usr/bin/scp" ? CommandResult(code: 1) : json(#"{"title":"T","branchName":"b"}"#) }
        #expect(await start([video], on: rented, runner, reporter) == nil)
        #expect(reporter.failures == ["Couldn't copy a.mov to Loft"])
        #expect(!runner.calls.contains { $0[0] == "/cli" } && runner.calls.last?.last?.hasPrefix("rm -rf ") == true)
    }

    /// One that may have started may be reading its copy, so only a sure refusal takes it back.
    @Test(arguments: [("Error: No active organization", true), ("Error: fetch failed", false)])
    func theCopyGoesOnlyWhenNothingStarted(_ said: String, _ goes: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = try file("a.mov", 30), runner = create(CommandResult(code: 1, stderr: said))
        #expect(await start([video], on: .shed, runner) == nil)
        #expect(runner.calls.contains { $0[0] == "/bin/rm" } == goes)
        #expect(!runner.calls.contains { $0[0] == "/usr/bin/ssh" }, "nothing went to the other Mac, so it isn't asked")
    }

    /// Only a message with a file that crossed asks the other Mac to clear it.
    @Test func aMessagesCopiesAreClearedWhereTheyAre() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let shot = try file("a.png", 1), video = try file("a.mov", 100)
        for (files, asked) in [([video], ["/bin/rm"]), ([shot, video], ["/bin/rm", "/usr/bin/ssh"])] {
            let runner = FakeRunner { _, _ in json("{}") }
            await Paradev(runner: runner, cli: "/cli", hosts: .deskAndShed).removeCopies(Self.sent + "X", of: files, on: .shed)
            #expect(runner.calls.map { $0[0] } == asked)
        }
    }

    /// A slow link can give 20 kB a second.
    @Test func aSlowCopyThatMovesIsNotCutOff() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try Paradev.copyTime(file("a.mov", 30)) > 30 * 1024 * 1024 / 20_000)
    }

    /// A message to an open thread too: its small files are sent, and its large one is fetched.
    @Test func aMessagesLargeFileStaysHereToo() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let shot = try file("a.png", 1), video = try file("a.mov", 100), runner = FakeRunner { _, _ in json("{}") }
        let paths = try await Paradev(runner: runner, cli: "/cli", hosts: .deskAndShed).copy([shot, video], to: Self.sent + "X", on: .shed)
        #expect(paths == ["~/" + Self.sent + "X/a.png", "desk-mac:" + Self.sent + "X/a.mov"])
        #expect(runner.calls.map { $0[0] } == ["/bin/mkdir", "/usr/bin/ssh", "/usr/bin/scp", "/bin/cp"])
    }

    /// The next question's screenshot can be attached already when Return takes the row, and the old prompt mustn't replace it.
    @Test func aRowNeverReplacesAScreenshotJustTaken() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let runner = create(CommandResult(code: 15, timedOut: true)), m = model(runner), launches = store()
        join(m, launches)
        typed(m)
        try await press(m, launches, runner)
        let next = URL(fileURLWithPath: "/shots/b.png")
        m.open()
        m.attach(screenshots: [(next, "Screenshot b", nil)])
        #expect(m.press(.enter) == .stay)
        #expect(m.query.isEmpty && m.attachments == [next])
        #expect(m.notice == "Started Garden? → brings it back without the files here.")

        _ = m.press(.right)
        #expect(m.rows.first?.title == "Start again…")
        #expect(m.press(.enter) == .stay)
        #expect(m.query == "garden: fix the timer" && m.attachments == [shot])
    }

    /// A Return can come while an update restarts ParaDev, and the session still starts.
    @Test(arguments: ["Host service for this machine isn't running", "Host service manifest is stale (recorded PID is dead)"])
    func aReturnDuringARestartWaitsForParaDev(_ said: String) async throws {
        let down = CommandResult(code: 1, stderr: "Error: \(said)\nRun: paradev start"), tries = Tries()
        let runner = FakeRunner { _, _ in tries.next() < 3 ? down : json(#"{"workspace":{"id":"w5"}}"#) }
        var paradev = Paradev(runner: runner, cli: "/cli", hosts: .deskAndShed)
        paradev.restartRetry = .zero
        let plan = LaunchPlan(target: .project(garden), prompt: "fix the timer", agent: .claude, mac: .desk)
        let request = CreateRequest(plan: plan, names: Names(title: "T", branchName: "b"), suffix: "s")
        #expect(try await paradev.create(request).id == "w5")
        #expect(runner.calls.count == 3 && Set(runner.calls).count == 1, "the same session each time")

        let late = FakeRunner { _, _ in down }
        paradev.runner = late
        (paradev.restartRetry, paradev.restartWait) = (.milliseconds(20), .milliseconds(5))
        let error = await #expect(throws: ParadevError.self) { try await paradev.create(request) }
        #expect(error?.refused == true, "it surely didn't start")
        #expect(late.calls.count == 1, "nothing is asked past the wait")

        (paradev.restartRetry, paradev.restartWait) = (.seconds(60), .seconds(60))
        let waiting = Task { [paradev] in try await paradev.create(request) }
        waiting.cancel()
        let canceled = await #expect(throws: ParadevError.self) { try await waiting.value }
        #expect(canceled?.refused == true && late.calls.count == 2, "a canceled wait still says it didn't start")
    }

    /// Any other failure may have started one, so it's asked once.
    @Test func aFailureThatMayHaveStartedOneIsNotAskedAgain() async throws {
        let runner = FakeRunner { _, _ in CommandResult(code: 1, stderr: "Error: fetch failed") }
        var paradev = Paradev(runner: runner, cli: "/cli", hosts: .deskAndShed)
        paradev.restartRetry = .zero
        let plan = LaunchPlan(target: .project(garden), prompt: "fix the timer", agent: .claude, mac: .desk)
        await #expect(throws: ParadevError.self) {
            try await paradev.create(CreateRequest(plan: plan, names: Names(title: "T", branchName: "b"), suffix: "s"))
        }
        #expect(runner.calls.count == 1)
    }

    @Test func aCommandThatNeverRanStartedNothing() {
        #expect(Paradev.refused(CommandResult(code: -1, stderr: "could not start /cli: no such file")))
        #expect(!Paradev.refused(CommandResult(code: -1, stderr: "", timedOut: true)))
        #expect(!Paradev.refused(CommandResult(code: 1, stderr: "Error: No active organization today")))
    }

    /// The launcher ends while its session is named, or while ParaDev is asked.
    @Test(arguments: [true, false]) func aLaunchOutlivesItsLauncher(asked: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let runner = Held { $0.first == (asked ? "/cli" : "/usr/bin/python3") }
        let m = model(runner), first = store()
        typed(m)
        let pressing = Task { try await press(m, first, runner) }
        await runner.isHolding()

        let beside = store(pid: 2, alive: true)
        #expect(await beside.refresh())
        #expect(beside.offered.isEmpty, "its launcher still starts it")
        #expect(beside.files == [shot.path])

        let next = store(pid: 3), again = model(runner)
        join(again, next)
        await next.refresh()
        #expect(next.offered.map(\.title) == [asked ? "Started Garden?" : "Couldn't start Garden"])
        #expect(next.offered.map(\.why) == [asked ? "The launcher closed while the session was starting."
                                            : "The launcher closed before the session was started."])
        again.open()
        #expect(again.query.isEmpty)
        #expect(again.press(.enter) == .stay)
        #expect(again.query == "garden: fix the timer" && again.attachments == [shot])
        pressing.cancel()
        _ = await pressing.result  // before its folder goes
    }

    @Test func onlyYourAccountReadsAPromptAndNoneStays() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let ok = create(json(#"{"workspace":{"id":"w5"}}"#)), m = model(ok), launches = store()
        join(m, launches)
        for dryRun in [true, false] {
            typed(m)
            try await press(m, launches, ok, dryRun: dryRun)
            #expect(onDisk.isEmpty && launches.offered.isEmpty)
        }
        let failing = create(CommandResult(code: 1, stderr: "Error: No active organization"))
        typed(m)
        try await press(m, launches, failing)
        let one = try #require(launches.offered.first)
        let attributes = try FileManager.default.attributesOfItem(atPath: Drafts(folder: dir).file(one.id).path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        m.open()  // brings it back, once
        m.open(list: true)
        _ = m.press(.right)
        #expect(m.rows.map(\.title) == ["Start again…", "Discard the prompt"])
        #expect(m.press(.number(2)) == .discard(one))
        #expect(await launches.discard(one) == nil)
        #expect(onDisk.isEmpty && launches.offered.isEmpty)
    }

    /// Without the save that says ParaDev is asked, the file would later say that nothing was, so ParaDev isn't asked.
    @Test(arguments: [1, 2]) func aLaunchThatCantBeSavedStartsNothing(failing: Int) async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let saves = Saves()
        let drafts = Drafts(folder: dir, write: { data, url in
            guard saves.next() < failing else { throw POSIXError(.ENOSPC) }
            try Drafts.flush(data, url)
        })
        let runner = create(json(#"{"workspace":{"id":"w5"}}"#))
        let m = model(runner), launches = KeptLaunches(drafts: drafts, pid: 1, alive: { _ in false })
        join(m, launches)
        typed(m)
        try await press(m, launches, runner)
        #expect(!runner.calls.contains { $0.first == "/cli" })
        #expect(onDisk.map(\.state) == (failing == 1 ? [] : [.draft]))
        await launches.refresh()
        #expect(launches.offered.map(\.title) == ["Couldn't start Garden"], "its row stays without a file")
        #expect(launches.offered.first?.why == "It couldn't be saved on this Mac, so it wasn't started.")
    }

    /// Two launchers list the same prompt, and the user presses Return in both.
    @Test func onlyOneLauncherStartsAPromptAgain() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let refusing = create(CommandResult(code: 1, stderr: "Error: No active organization"))
        let m = model(refusing), one = store(pid: 1, alive: true)
        typed(m)
        try await press(m, one, refusing)
        let two = store(pid: 2, alive: true)
        await two.refresh()
        let kept = try #require(two.offered.first)
        var refused: [String] = []
        two.refused = { refused.append($0) }

        #expect(await one.begin(kept))
        #expect(await !two.begin(kept))
        #expect(refused == ["Another copy of the launcher is starting it now."])
        #expect(onDisk.map(\.pid) == [1] && two.offered.isEmpty)
        var edited = kept
        edited.text += " first"
        #expect(await !two.begin(edited))
        #expect(two.offered.map(\.text) == ["garden: fix the timer first"] && refused.count == 1, "the new words get a row")
        #expect(await two.discard(try #require(two.offered.first)) == nil)

        await one.done(kept.id)
        #expect(await !two.begin(kept))
        #expect(refused.last == "Another copy of the launcher started or discarded it meanwhile.")
        #expect(onDisk.isEmpty)
    }

    /// The other launcher's try may have started it, which this one's row didn't say.
    @Test(arguments: [(true, false, false), (true, true, false), (false, false, false), (false, true, false), (true, false, true)])
    func aPromptThatMayHaveStartedElsewhereSaysSoFirst(ended: Bool, read: Bool, discard: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let refusing = create(CommandResult(code: 1, stderr: "Error: No active organization"))
        let m = model(refusing), one = store(pid: 1, alive: true)
        let two = KeptLaunches(drafts: Drafts(folder: dir), pid: 2, alive: { [life] _ in life.other })
        var other: Bool { get { life.other } set { life.other = newValue } }
        typed(m)
        try await press(m, one, refusing)
        await two.refresh()
        let kept = try #require(two.offered.first)
        #expect(await one.begin(kept))
        if ended {
            // It ends while ParaDev is asked.
            _ = await one.creating(kept.id, LaunchPlan(target: .project(garden), prompt: "fix the timer", agent: .claude, mac: .desk))
            other = false
        } else {
            await one.fail(kept.id, "no answer", surely: false)
        }
        // The list changing under the field tells the user nothing.
        if read { await two.refresh() }
        if discard { #expect(await two.discard(kept) == Outbox.isChanged) }
        #expect(await !two.begin(kept))
        #expect(two.offered.map(\.title) == ["Started Garden?"])
        #expect(await two.begin(try #require(two.offered.first)))
    }

    @Test func aStaleRowDiscardsNoNewerWords() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let refusing = create(CommandResult(code: 1, stderr: "Error: No active organization"))
        let m = model(refusing), one = store(pid: 1), two = store(pid: 2)
        typed(m)
        try await press(m, one, refusing)
        await two.refresh()
        let row = try #require(two.offered.first)
        var edited = try #require(one.offered.first)
        edited.text += " first"
        #expect(await one.begin(edited))
        await one.fail(edited.id, "no", surely: true)
        #expect(await two.discard(row) == Outbox.isChanged)
        #expect(onDisk.map(\.text) == [edited.text] && two.offered.map(\.text) == [edited.text])
        #expect(await two.discard(try #require(two.offered.first)) == nil)
        #expect(onDisk.isEmpty)
    }

    /// The user discards a row while its save still waits.
    @Test func aLateSaveBringsNothingBack() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let saves = Saves()
        let drafts = Drafts(folder: dir, write: { data, url in
            switch saves.next() {
            case 1, 2: throw POSIXError(.ENOSPC)
            case 3: usleep(300_000)
            default: break
            }
            try Drafts.flush(data, url)
        })
        let m = model(create(json("{}"))), launches = KeptLaunches(drafts: drafts, pid: 1, alive: { _ in true })
        typed(m)
        guard case .launch(let plan) = m.press(.enter) else { throw CancellationError() }
        #expect(await !launches.begin(m.kept(plan)))
        let row = try #require(launches.offered.first)
        let saving = Task { await launches.refresh() }
        while saves.count < 3 { await Task.yield() }
        #expect(await launches.discard(row) == nil)
        _ = await saving.value
        #expect(onDisk.isEmpty && launches.offered.isEmpty)
    }

    /// The folder is read while a failure is saved.
    @Test func aReadDuringTheSaveKeepsTheRow() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let saves = Saves()
        let drafts = Drafts(folder: dir, write: { data, url in
            if saves.next() == 2 { usleep(400_000) }
            try Drafts.flush(data, url)
        })
        let m = model(create(json("{}"))), launches = KeptLaunches(drafts: drafts, pid: 1, alive: { _ in true })
        typed(m)
        guard case .launch(let plan) = m.press(.enter) else { throw CancellationError() }
        let one = m.kept(plan)
        #expect(await launches.begin(one))
        let failing = Task { await launches.fail(one.id, "no", surely: true) }
        while launches.offered.isEmpty { await Task.yield() }
        await launches.refresh()
        #expect(launches.offered.map(\.why) == ["no"])
        await failing.value
        await launches.refresh()
        #expect(launches.offered.map(\.why) == ["no"] && onDisk.map(\.why) == ["no"])
    }

    /// What the user picked in the → menu or lower in the list isn't in the prompt's words.
    @Test func aPromptBroughtBackStartsWhatWasPicked() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        for (query, back) in [("garden: fix the timer", "@Codex garden: fix the timer"), ("/Opus @Garden fix the timer", "@Codex @Garden fix the timer")] {
            let refusing = create(CommandResult(code: 1, stderr: "Error: No active organization"))
            let m = model(refusing), launches = store()
            join(m, launches)
            m.open()
            m.setQuery(query)
            _ = m.press(.right)
            let at = try #require(m.rows.firstIndex { $0.title.hasPrefix("Start with Codex") })
            guard case .launch(let plan) = m.press(.number(at + 1)) else { throw CancellationError() }
            #expect(plan.agent == .codex)
            let kept = m.kept(plan)
            #expect(kept.text == back)
            m.reset()
            #expect(await launches.begin(kept))
            await launches.fail(kept.id, "no", surely: true)
            m.open()
            #expect(m.press(.enter) == .launch(plan))
        }
        let m = model(create(json("{}")))
        m.open()
        m.setQuery("fix the timer")
        let scratch = try #require(m.rows.firstIndex { $0.title == "Scratch session" })
        guard case .launch(let plan) = m.press(.number(scratch + 1)) else { throw CancellationError() }
        let again = m.kept(plan).text
        m.setQuery(again)
        #expect(m.press(.enter) == .launch(plan), "\(again)")

        // The list's own first pick is named, since another project may lead it by then.
        m.open()
        m.setQuery("fix the garden timer")
        guard case .launch(let led) = m.press(.enter) else { throw CancellationError() }
        #expect(!led.detect && m.kept(led).text == "@Garden fix the garden timer")
    }

    @Test func aDetectedProjectIsNamedOnceParaDevIsAsked() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = model(create(json("{}"))), launches = store()
        m.open()
        m.setQuery("fix the timer")
        guard case .launch(let plan) = m.press(.enter), plan.detect else { throw CancellationError() }
        let one = m.kept(plan)
        #expect(await launches.begin(one))
        #expect(await launches.creating(one.id, LaunchPlan(target: .project(garden), prompt: plan.prompt, agent: .claude, mac: .desk)))
        await launches.fail(one.id, "no", surely: true)
        #expect(launches.offered.map(\.text) == ["@Garden fix the timer"] && launches.offered.map(\.name) == ["Garden"])
    }

    nonisolated private final class Saves: @unchecked Sendable {
        private let lock = NSLock()
        private var made = 0
        var count: Int { lock.withLock { made } }
        func next() -> Int { lock.withLock { made += 1; return made } }
    }

    /// Whether the other launcher still runs.
    nonisolated private final class Life: @unchecked Sendable {
        private let lock = NSLock()
        private var runs = true
        var other: Bool {
            get { lock.withLock { runs } }
            set { lock.withLock { runs = newValue } }
        }
    }
    private let life = Life()
}
