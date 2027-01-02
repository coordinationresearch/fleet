import Foundation
import Testing
@testable import LauncherCore

/// The launcher on a Mac with no hosts.json: one Mac, no ssh, and words for what ParaDev lacks.
@MainActor
@Suite struct OneMacTests {
    nonisolated static let signedOut = CommandResult(code: 1, stderr: "Error: Not logged in\nHint: Run: paradev auth login (or set PARADEV_API_KEY)\n")
    nonisolated static let gone = CommandResult(code: -1, stderr: "could not start /nowhere/paradev: The file doesn’t exist.")
    /// A plain install's `paradev` is a script that starts the app's own, which stays behind when the app goes.
    nonisolated static let appGone = CommandResult(code: 126, stderr: "/nowhere/paradev: line 2: /Applications/Paradev.app/paradev: No such file or directory\n")
    nonisolated static let garden = #"[{"id": "p-garden", "name": "Garden"}]"#
    nonisolated static let beds = #"[{"id": "w-beds", "name": "Raised beds", "projectId": "p-garden", "hostId": "h-mine", "updatedAt": "2026-12-30T10:00:00Z"}]"#

    /// A CLI that answers its two lists, and `ws create` with `create`.
    nonisolated static func cli(projects: CommandResult, workspaces: CommandResult, create: CommandResult = json("{}")) -> FakeRunner {
        FakeRunner { _, arguments in
            switch arguments.prefix(2) {
            case ["projects", "list"]: projects
            case ["ws", "list"]: arguments.contains("--archived") && workspaces.ok ? json("[]") : workspaces
            case ["ws", "create"]: create
            default: CommandResult(code: 1, stderr: "unexpected")
            }
        }
    }

    func launcher(_ runner: FakeRunner, hosts: Hosts = .one()) -> LauncherModel {
        let model = LauncherModel(paradev: Paradev(runner: runner, cli: "/nowhere/paradev", hosts: hosts),
                                  now: { ISO8601DateFormatter().date(from: "2026-12-30T12:00:00Z")! })
        model.open()
        return model
    }

    /// No ssh, and every call about this Mac.
    func staysHere(_ runner: FakeRunner) -> Bool {
        runner.calls.allSatisfy { $0[0] != "/usr/bin/ssh" && !$0.contains("--host") }
    }

    @Test func aRefreshOnOneMacEnds() async {
        // Listed twice, the Mac was two of the same key and the refresh crashed.
        let hosts = Hosts(here: .desk, other: .desk)
        #expect(hosts.all == [.desk] && hosts.other == nil && hosts.isOne)
        let runner = Self.cli(projects: json("[]"), workspaces: json("[]"))
        await launcher(runner, hosts: hosts).refresh()
        #expect(staysHere(runner))
    }

    @Test func oneMacIsTheDailyOneAndLearnsItsID() async throws {
        let hosts = Hosts.one(), copy = hosts.here
        #expect(hosts.all == [hosts.here] && hosts.here.role == "daily" && hosts.here.hostId.isEmpty)
        // Before it knows its ID, only what was kept without one is surely its own: another may be for a Mac hosts.json listed.
        #expect(hosts.isLearning && hosts.mac(hostId: "") == copy && hosts.mac(hostId: "h-mine") == nil)
        let runner = Self.cli(projects: json(Self.garden), workspaces: json(Self.beds)), model = launcher(runner, hosts: hosts)
        await model.refresh()
        #expect(!hosts.isLearning && copy.hostId == "h-mine" && hosts.mac(hostId: "h-mine") == copy && hosts.mac(hostId: "h-other") == nil)
        #expect(model.workspaces[copy]?.map(\.id) == ["w-beds"])
        #expect(model.setup == nil && !model.showsList && staysHere(runner))
        #expect(Hosts.one().here != copy)
    }

    @Test func aMacFromHostsJSONKeepsItsID() async throws {
        let paradev = Paradev(runner: Self.cli(projects: json("[]"), workspaces: json(Self.beds)), hosts: .deskAndShed)
        _ = try await paradev.workspaces(on: .desk)
        #expect(paradev.here.hostId == Mac.desk.hostId && !paradev.here.isOnly)
    }

    @Test(arguments: [(gone, Setup.notInstalled), (appGone, .notInstalled), (signedOut, .signedOut)])
    func whatParaDevLacksShowsUnderTheEmptyField(_ answer: CommandResult, _ setup: Setup) async {
        let runner = Self.cli(projects: answer, workspaces: answer), model = launcher(runner)
        await model.refresh()
        #expect(model.setup == setup && model.setupShown == setup && model.showsList && model.rows.isEmpty)
        // Jump to says why too, and not that this Mac didn't answer.
        model.open(list: true)
        _ = model.press(.tab)
        #expect(model.level == .jump && model.setupShown == setup && model.emptyText == nil)
        #expect(staysHere(runner))
    }

    /// One that stands alone takes the section title's place; over rows it goes under the title.
    @Test func whatIsMissingStandsAloneOnlyWithoutRows() async {
        let out = launcher(Self.cli(projects: Self.signedOut, workspaces: Self.signedOut))
        await out.refresh()
        #expect(out.alone == .setup(.signedOut))
        let (model, _) = gardener(Box(nil))
        await model.refresh()
        #expect(model.alone == nil)
        _ = model.press(.down)
        #expect(model.setupShown == .noHook && model.alone == nil)
        let (two, _) = gardener(Box(nil), hosts: .deskAndShed)
        await two.refresh()
        _ = two.press(.tab)
        two.setQuery("zzxq")
        await two.waitForJump()
        #expect(two.rows.isEmpty && two.alone == nil, "with more Macs the title says it")
    }

    /// Only ParaDev's own terminals have `paradev` on their PATH.
    @Test func theCommandIsFoundWhereParaDevPutsIt() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("paradev-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(Paradev.find(in: home.path) == home.path + "/.paradev/bin/paradev")
        let old = home.appendingPathComponent(".superset/bin")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: old.path + "/paradev", contents: Data(), attributes: [.posixPermissions: 0o755]))
        #expect(Paradev.find(in: home.path) == old.path + "/paradev")
        #expect(Setup.signedOut.command?.hasPrefix("~/") == true && Setup.signedOut.command?.hasSuffix("/bin/paradev auth login") == true)
        #expect(Setup.notInstalled.command == nil && Setup.noHook.command == nil)
    }

    /// Signed out between the two lists: the projects read, and the threads can't.
    @Test func aWorkspaceListThatIsRefusedSaysWhyToo() async {
        for projects in [Self.garden, "[]"] {
            let model = launcher(Self.cli(projects: json(projects), workspaces: Self.signedOut))
            await model.refresh()
            #expect(model.setup == .signedOut)
        }
    }

    @Test func oneUnreadableRowHidesNoID() async throws {
        let rows = #"[{"id": "w-odd", "name": "Odd", "hostId": 7}, {"id": "w-beds", "name": "Raised beds", "hostId": "h-mine"}]"#
        let paradev = Paradev(runner: Self.cli(projects: json("[]"), workspaces: json(rows)), hosts: .one())
        #expect(try await paradev.workspaces(on: paradev.here).count == 2 && paradev.here.hostId == "h-mine")
    }

    @Test func noProjectsStillStartsAScratchSession() async {
        let runner = Self.cli(projects: json("[]"), workspaces: json("[]")), model = launcher(runner)
        #expect(model.setup == nil)
        await model.refresh()
        #expect(model.setup == .noProjects && model.showsList)
        model.setQuery("sketch a planter")
        guard case .launch(let plan)? = model.press(.enter) else { return #expect(Bool(false), "Return started nothing") }
        #expect(plan.target == .scratch && plan.mac == model.here)
        model.open(list: true)
        _ = model.press(.tab)
        #expect(model.setupShown == nil)
    }

    @Test func aLaterAnswerReplacesTheLast() async {
        let answer = Box(Self.signedOut)
        let runner = FakeRunner { _, arguments in arguments.first == "projects" ? answer.value : json("[]") }, model = launcher(runner)
        await model.refresh()
        #expect(model.setup == .signedOut)
        // One that says nothing about the sign-in leaves it unknown.
        answer.value = CommandResult(code: 1, stderr: "Error: timed out")
        await model.refresh()
        #expect(model.setup == nil)
        answer.value = json(Self.garden)
        await model.refresh()
        #expect(model.setup == nil && model.projects.map(\.name) == ["Garden"])
    }

    @Test(arguments: [(gone, "ParaDev isn't installed"), (signedOut, "ParaDev isn't signed in. In Terminal, run \(Paradev.shown(Paradev.defaultCLI)) auth login")])
    func aStartThatHitsItIsRefused(_ answer: CommandResult, _ line: String) async throws {
        let paradev = Paradev(runner: Self.cli(projects: answer, workspaces: answer, create: answer), cli: "/nowhere/paradev", hosts: .one())
        let plan = LaunchPlan(target: .scratch, prompt: "sketch a planter", agent: .claude, mac: paradev.here)
        let error = await #expect(throws: ParadevError.self) {
            try await paradev.create(CreateRequest(plan: plan, names: Names(title: "Planter", branchName: "planter"), suffix: "a1"))
        }
        #expect(error?.refused == true && error?.message == line)
    }

    @Test func withoutTheHookNoPythonRuns() async {
        // /usr/bin/python3 opens macOS's prompt for developer tools on a Mac without them.
        let runner = FakeRunner { _, _ in json("{}") }, hosts = Hosts.one()
        let hook = StageHook(runner: runner, here: hosts.here, installed: { nil })
        #expect(await hook.facts(on: hosts.here, ids: ["w-beds"]) == nil)
        #expect(await hook.prompts(on: hosts.here) == nil)
        #expect(await hook.set(.urgent, workspace: "w-beds", on: hosts.here) == .failed("the stage hook isn't installed on this Mac"))
        #expect(runner.calls.isEmpty)
        // Another Mac answers for itself.
        _ = await hook.facts(on: .shed, ids: [])
        #expect(runner.calls.count == 1)
    }

    @Test func theHookIsFoundWhereFleetInstallsIt() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hook-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        func install(_ path: String) throws {
            let file = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        #expect(StageHook.find(in: home.path) == nil)
        try install(StageHook.fleetScript)
        #expect(StageHook.find(in: home.path) == ".claude/hooks/fleet/session-stage.py")
        try install(StageHook.script)
        #expect(StageHook.find(in: home.path) == ".claude/hooks/session-stage.py", "one at the first place goes first")
        // Another Mac is asked at the first place, whatever this one has.
        let hook = StageHook(runner: FakeRunner { _, _ in json("{}") }, here: .desk, installed: { StageHook.fleetScript })
        #expect(hook.factsCommand(ids: ["w-beds"], on: .desk).1 == [NSHomeDirectory() + "/.claude/hooks/fleet/session-stage.py", "facts", "w-beds"])
        #expect(hook.factsCommand(ids: ["w-beds"], on: .shed).1.last == "/usr/bin/python3 .claude/hooks/session-stage.py facts w-beds")
    }

    /// Garden's launcher, whose hook is at `path` when there is one.
    func gardener(_ path: Box<String?>, hosts: Hosts = .one(), workspaces: String = beds, projects: String = garden) -> (LauncherModel, FakeRunner) {
        let lists = Self.cli(projects: json(projects), workspaces: json(workspaces))
        let runner = FakeRunner { exe, arguments in
            exe == "/usr/bin/python3" && arguments.last == "prompts" ? json(#"{"v": 1, "rows": {"w-beds": "Fix the greenhouse vents"}}"#)
                : lists.answer(exe, arguments)
        }
        let model = LauncherModel(paradev: Paradev(runner: runner, cli: "/nowhere/paradev", hosts: hosts),
                                  now: { ISO8601DateFormatter().date(from: "2026-12-30T12:00:00Z")! },
                                  transcripts: StageHook(runner: runner, here: hosts.here, installed: { path.value }))
        model.open()
        return (model, runner)
    }

    @Test func withoutTheHookDownSaysWhereTheQueueComesFrom() async {
        let path = Box<String?>(nil), (model, runner) = gardener(path)
        await model.refresh()
        #expect(model.setupShown == nil && !model.showsList, "at rest it says nothing")
        _ = model.press(.down)
        #expect(model.setupShown == .noHook && model.setup == nil && !model.rows.isEmpty)
        #expect(Setup.noHook.line.contains("stage hook") && Setup.noHook.link?.url.fragment == "stage-hook-see-what-each-session-waits-on")
        // It's about the queue, so not once the user types.
        model.setQuery("water the beds")
        #expect(model.setupShown == nil)
        guard case .launch? = model.press(.enter) else { return #expect(Bool(false), "Return started nothing") }
        #expect(!runner.calls.contains { $0[0] == "/usr/bin/python3" })
        path.value = StageHook.fleetScript
        model.open(list: true)
        #expect(model.setupShown == nil)
    }

    @Test func theHooksLineGivesWayToAQueueAndToWhatParaDevLacks() async {
        // Its stages stay in the names after the hook is taken out.
        let staged = #"[{"id": "w-beds", "name": "👀 🌱 Raised beds", "projectId": "p-garden", "hostId": "h-mine"}]"#
        let (left, _) = gardener(Box(nil), workspaces: staged)
        await left.refresh()
        _ = left.press(.down)
        #expect(left.showsQueue && left.setupShown == nil)
        let (empty, _) = gardener(Box(nil), projects: "[]")
        await empty.refresh()
        #expect(empty.setupShown == .noProjects)
        _ = empty.press(.down)
        #expect(empty.setupShown == .noHook)
        let runner = Self.cli(projects: Self.signedOut, workspaces: Self.signedOut), hosts = Hosts.one()
        let out = LauncherModel(paradev: Paradev(runner: runner, hosts: hosts),
                                transcripts: StageHook(runner: runner, here: hosts.here, installed: { nil }))
        out.open(list: true)
        await out.refresh()
        #expect(out.setupShown == .signedOut)
        // With a second Mac, its hook may have the queue.
        let (two, _) = gardener(Box(nil), hosts: .deskAndShed, workspaces: "[]")
        two.open(list: true)
        await two.refresh()
        #expect(two.setupShown == nil)
    }

    @Test func aMissingHookIsNotAMacThatDidNotAnswer() async throws {
        let path = Box<String?>(nil), (model, runner) = gardener(path)
        await model.refresh()
        func search(_ words: String) async {
            model.open()
            _ = model.press(.tab)
            model.setQuery(words)
            await model.waitForJump()
        }
        await search("zzxq")
        #expect(model.rows.isEmpty && model.sectionTitle == "No thread fits" && model.emptyText == nil && model.alone == .noThread)
        #expect(!runner.calls.contains { $0[0] == "/usr/bin/python3" })
        // Names are still found, and once the hook is there so are the words said in a thread.
        await search("raised")
        #expect(model.rows.map(\.title) == ["Raised beds"])
        path.value = StageHook.fleetScript
        await search("greenhouse")
        for _ in 0..<200 where model.rows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.rows.map(\.title) == ["Raised beds"])
    }

    @Test func aHookThatFailsStillSaysSo() async throws {
        let hosts = Hosts.one(), lists = Self.cli(projects: json(Self.garden), workspaces: json(Self.beds))
        let runner = FakeRunner { exe, arguments in exe == "/usr/bin/python3" ? CommandResult(code: 1) : lists.answer(exe, arguments) }
        let model = LauncherModel(paradev: Paradev(runner: runner, hosts: hosts), transcripts: StageHook(runner: runner, here: hosts.here))
        model.open()
        await model.refresh()
        _ = model.press(.tab)
        model.setQuery("zzxq")
        await model.waitForJump()
        let line = "No answer from \(hosts.here.label), so threads there may be missing"
        for _ in 0..<200 where model.emptyText != line { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.emptyText == line)
    }

    /// What the public hook prints for a marked workspace (hooks/tests/test_stage_public.py) is all a card needs.
    @Test func theHooksFactsAloneMakeACard() async throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("facts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: state) }
        let at = ISO8601DateFormatter().date(from: "2026-12-30T12:00:00Z")!, hosts = Hosts.one()
        let stop = at.timeIntervalSince1970 - 90
        let facts = """
            {"v": 1, "at": \(at.timeIntervalSince1970), "rows": [{"ws": "w-beds", "priority": "urgent", "name": "🌱 Raised beds",
             "said_at": \(stop), "kind": "stop", "stage": "quick", "line": "Quick: plant them today?", "mine": \(stop - 600),
             "blocked": false, "due": null, "auto": null}]}
            """
        let marked = #"[{"id": "w-beds", "name": "🚨 ✋ 🌱 Raised beds", "projectId": "p-garden", "hostId": "h-mine"}]"#
        let lists = Self.cli(projects: json(Self.garden), workspaces: json(marked))
        let runner = FakeRunner { exe, arguments in exe == "/usr/bin/python3" ? json(facts) : lists.answer(exe, arguments) }
        let hook = StageHook(runner: runner, here: hosts.here, installed: { StageHook.fleetScript })
        let model = LauncherModel(paradev: Paradev(runner: runner, hosts: hosts), now: { at }, hook: hook, transcripts: hook)
        let intake = UrgentIntake(macs: hosts.all, state: state, now: { at })
        var waits: [UrgentBoard.Wait] = []
        intake.waitsChanged = { waits = $0 }
        model.hostRead = { intake.read($0, list: $1, facts: $2, started: $3) }
        #expect(UrgentIntake.runs(on: hosts))
        await model.refresh()
        #expect(waits.map(\.key) == [.init(host: "h-mine", ws: "w-beds")])
        #expect(runner.calls.contains(["/usr/bin/python3", NSHomeDirectory() + "/.claude/hooks/fleet/session-stage.py", "facts"]))
        #expect(staysHere(runner))
    }

    @Test func aBusyMacIsNotAMissingParaDev() async {
        // The command is there, and macOS couldn't start one more program.
        let busy = CommandResult(code: -1, stderr: "could not start /bin/ls: Resource temporarily unavailable")
        let paradev = Paradev(runner: Self.cli(projects: busy, workspaces: busy), cli: "/bin/ls", hosts: .one())
        #expect(paradev.failure(busy).setup == nil && paradev.failure(busy).refused)
    }

    @Test func nothingOffersAMacToPick() async throws {
        let runner = Self.cli(projects: json(Self.garden), workspaces: json(Self.beds)), model = launcher(runner)
        await model.refresh()
        #expect(model.launchMacs.isEmpty && model.loads.isEmpty && model.cap == nil)
        model.setQuery("@")
        #expect(model.sectionTitle == "Pick a project or agent")
        #expect(!model.rows.contains { $0.id.hasPrefix("complete-mac-") })
        model.setQuery("/")
        #expect(model.sectionTitle == "Pick a model or priority")
        #expect(!model.rows.contains { $0.id.hasPrefix("complete-mac-") })
        model.setQuery("@Garden water the beds")
        _ = model.press(.right)
        #expect(model.rows.map(\.title) == ["Start on this Mac", "Start with Codex on this Mac", "Open Raised beds"])
        #expect(model.rows[0].detail.isEmpty)
    }

    @Test func twoMacsSayNothingNew() async {
        let runner = Self.cli(projects: Self.signedOut, workspaces: Self.signedOut), model = launcher(runner, hosts: .deskAndShed)
        await model.refresh()
        #expect(model.setup == nil && !model.showsList)
        #expect(model.loads[.desk] != nil && runner.calls.contains { $0[0] == "/usr/bin/ssh" })
    }

    nonisolated final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var held: Value
        init(_ value: Value) { held = value }
        var value: Value { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
    }
}
