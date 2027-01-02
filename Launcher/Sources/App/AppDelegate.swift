import AppKit
import ApplicationServices
import Carbon.HIToolbox
import LauncherCore
import ServiceManagement
import UserNotifications
import os

nonisolated let log = Logger(subsystem: AppID.installed, category: "app")

/// Launch arguments:
/// --dry-run    name sessions but log the create call instead of running it
/// --show       open the panel at launch
/// --query <t>  with --show, prefill the field
/// --snapshot <dir>  draw the panel's states into PNGs and quit (Snapshot.swift)
/// --typing <text>  with --snapshot, type it with live projects and the real model, drawing 10 frames a second
/// --queue-fixture <json>  with --snapshot, draw a made-up queue instead of live data (QueueFixture)
/// --urgent-fixture <json>  with --snapshot, draw only the urgent card's states from made-up waits (UrgentFixture)
/// --messages-fixture <json>  with --snapshot, draw only kept messages' rows and toasts from a made-up queue (MessagesFixture)
/// --show-card <json>  show the live card and nothing else: an urgent fixture's first important wait, then all of them,
///              then its first two urgent ones, which the important ones join for a few seconds; a row opens nothing, and
///              the app quits once the urgent rows are gone
/// --rules-socket <path>  answer ParaDev Fleet's overlay (LaunchRules.swift) at this path, on any Mac, for a check. The
///              terminals' board goes to <path>-answers/board.json, and a Take sent there is a real one
/// --rules-fixture <json>  with --rules-socket, route by made-up loads and projects and mark placed sessions in a
///              folder beside the socket (RulesFixture). It writes no board and sends no answer
/// --time-openings <n>  open and close the panel n times, print each opening's time, and quit: 1 when the middle one's
///              processor time is over OpenTimes.workBudget. With --queue-fixture <json>, over that queue instead of live data;
///              with --list, opened on the queue. It takes the screen, so run it on a
///              worker.
/// --test-hotkey  open with Shortcuts.test instead of the installed app's shortcuts; an ad hoc build always does
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: LauncherModel!
    let images = ProjectImageCache()
    var launcher: Launcher!
    var panel: PanelController!
    var toaster: Toaster!
    let own: (any AppParts)? = nil
    var paradev: Paradev!
    /// Sends messages, and keeps the ones that need you (Outbox.swift).
    var outbox: Outbox!
    /// Keeps the prompt of each session you start until it's there (KeptLaunches.swift).
    private let launches = KeptLaunches()
    var hotkeys: [Hotkey] = []
    private var refreshTimer: Timer?
    private var termination: DispatchSourceSignal?
    private var quitting: Task<Void, Never>?
    private var screenshots: ScreenshotFinder!
    /// One priority change per workspace at a time, the last pick winning.
    private var priorities: PriorityChanges!
    /// Counts the panel's openings, so a screenshot search stops when the panel reopens.
    private var openings = 0
    /// Pinned priority's waits, on the daily Mac only (Urgent.swift).
    var intake: UrgentIntake?
    private var inboxWatch: DispatchSourceFileSystemObject?
    /// The urgent card, ⌃⌥L and ⌃⌥⌫, on the daily Mac only (UrgentCard.swift).
    var card: UrgentCardPanel?
    /// This Mac's copy of the reach dials (Reach.swift).
    let reach = ReachFile { log.error("\($0, privacy: .public)") }
    /// What ParaDev Fleet's New Workspace overlay asks (LaunchRules.swift), on the daily Mac or with --rules-socket.
    var rules: RulesSocket?
    private var rulesPath: String?
    private var rulesFixture: RulesFixture?
    private var rulesFailure: String?
    /// `defaults write … rulesGuess -bool false` stops the project suggestion, the one call that costs money.
    private let rulesMemory = LaunchRules.Memory(guesses: UserDefaults.standard.object(forKey: "rulesGuess") as? Bool != false)

    static let toggleNotification = Notification.Name(AppID.installed + ".toggle")
    /// The app's name, which the project file gives it.
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Launcher"

    func applicationWillTerminate(_ notification: Notification) { own?.quit() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = ProcessInfo.processInfo.arguments
        let dryRun = arguments.contains("--dry-run")
        let runner = ProcessRunner()
        let hosts = Hosts.current()
        let adHoc = AppID.isAdHoc
        Hotkey.testKeysOnly = adHoc && UrgentIntake.runs(on: hosts)
        var configured = Paradev(runner: runner, hosts: hosts) { link in
            let start = ContinuousClock.now
            try await NSWorkspace.shared.open(link, configuration: NSWorkspace.OpenConfiguration())
            log.notice("Opened \(link.path, privacy: .public) in \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms")
        }
        own?.configure(&configured)
        configured.app = {
            ParadevApp.inUse(running: Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)),
                             forkInstalled: Self.forkInstalled)
        }
        let paradev = configured
        self.paradev = paradev
        let hook = StageHook(runner: runner, here: hosts.here, installed: { StageHook.find() })
        let rulesArgument = arguments.firstIndex(of: "--rules-socket").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        if let at = arguments.firstIndex(of: "--rules-fixture"), arguments.indices.contains(at + 1), rulesArgument != nil {
            guard let data = FileManager.default.contents(atPath: arguments[at + 1]),
                  let fixture = try? JSONDecoder().decode(RulesFixture.self, from: data) else {
                FileHandle.standardError.write(Data("No launch rules fixture in \(arguments[at + 1])\n".utf8))
                exit(1)
            }
            rulesFixture = fixture
        }
        let detector: any ProjectDetector = rulesFixture?.detector ?? GatewayDetector()
        model = LauncherModel(paradev: paradev, detector: detector, inbox: own?.inbox(runner: runner, hosts: hosts),
                              // Only the daily Mac keeps the pinned-priority board, so only it reads the hook's facts.
                              hook: UrgentIntake.runs(on: hosts) || own?.readsFacts == true ? hook : nil, finder: GatewayThreadFinder(), transcripts: hook,
                              pictures: VisionReader())
        own?.modelMade(in: self, runner: runner, hosts: hosts)
        model.readDefaults()
        priorities = PriorityChanges(hook: hook)
        if let at = arguments.firstIndex(of: "--snapshot"), arguments.indices.contains(at + 1) {
            let dir = URL(fileURLWithPath: arguments[at + 1])
            if let urgent = arguments.firstIndex(of: "--urgent-fixture"), arguments.indices.contains(urgent + 1) {
                let fixture = URL(fileURLWithPath: arguments[urgent + 1])
                let own = own
                Task { Snapshot.runCard(fixture: fixture, hosts: hosts, to: dir, own: own) }
                return
            }
            if own?.snapshot(in: self, to: dir) == true { return }
            if let at = arguments.firstIndex(of: "--messages-fixture"), arguments.indices.contains(at + 1) {
                let fixture = URL(fileURLWithPath: arguments[at + 1])
                let (model, images) = (model!, images)
                Task { Snapshot.runMessages(model: model, images: images, fixture: fixture, to: dir) }
                return
            }
            if let at = arguments.firstIndex(of: "--typing"), arguments.indices.contains(at + 1) {
                let (model, images, text) = (model!, images, arguments[at + 1])
                Task { await Snapshot.typing(text, model: model, images: images, to: dir) }
                return
            }
            let fixture = arguments.firstIndex(of: "--queue-fixture").flatMap {
                arguments.indices.contains($0 + 1) ? URL(fileURLWithPath: arguments[$0 + 1]) : nil
            }
            let (model, images, own) = (model!, images, own)
            Task { await Snapshot.run(model: model, images: images, to: dir, fixture: fixture, own: own) }
            return
        }
        if let at = arguments.firstIndex(of: "--show-card"), arguments.indices.contains(at + 1) {
            showCard(fixture: URL(fileURLWithPath: arguments[at + 1]), hosts: hosts)
            return
        }
        launcher = Launcher(paradev: paradev, namer: own?.namer(runner: runner) ?? Namer(runner: runner, script: nil), dryRun: dryRun)
        toaster = Toaster(launcher: launcher, model: model)
        toaster.picture = { [images] in images.images[$0] }
        if own?.rehearse(in: self, hosts: hosts) == true { return }
        launcher.reporter = toaster
        own?.keepAnswers(in: self)
        panel = PanelController(model: model, images: images) { [weak self] effect in self?.perform(effect) }
        toaster.openWorkspace = { [weak self] id, mac in
            guard let self else { return }
            try await self.panel.keepingDraft { try await self.launcher.open(workspace: id, on: mac) }
        }
        // ⌃⌥⌫ changes hands now rather than at the card's next poll.
        panel.keysMoved = { [weak self] in self?.card?.holdDismissKey() }
        screenshots = ScreenshotFinder()
        if let at = arguments.firstIndex(of: "--time-openings") {
            guard arguments.indices.contains(at + 1), let count = Int(arguments[at + 1]), count > 0 else {
                FileHandle.standardError.write(Data("--time-openings needs how many times to open the panel\n".utf8))
                exit(2)
            }
            let fixture = arguments.firstIndex(of: "--queue-fixture").flatMap {
                arguments.indices.contains($0 + 1) ? URL(fileURLWithPath: arguments[$0 + 1]) : nil
            }
            Task { await timeOpenings(count, fixture: fixture, list: arguments.contains("--list")) }
            return
        }
        startOutbox()
        // One at a time, since each save reads the file and writes it back.
        let openTimes = OpenTimes(), saving = DispatchQueue(label: "openings", qos: .utility)
        panel.opened = { time in
            log.notice("Panel opened in \(time.total) ms: \(time.waited) before the press was taken, \(time.built) to build")
            saving.async {
                do { try openTimes.add(time) } catch { log.error("Opening not saved: \(error.localizedDescription, privacy: .public)") }
            }
        }
        NSApp.mainMenu = Self.menu()

        // An ad hoc build can run beside the installed app, so it never takes that app's shortcuts.
        let testKey = adHoc || arguments.contains("--test-hotkey")
        for (name, key, modifiers) in testKey ? [Shortcuts.test] : Shortcuts.opening {
            let hotkey = Hotkey(keyCode: UInt32(key), modifiers: UInt32(modifiers), isTestKey: testKey) { [weak self] in self?.toggle() }
            if hotkey.status != noErr { log.error("Couldn't register \(name, privacy: .public): \(hotkey.status)") }
            hotkeys.append(hotkey)
        }
        // `notifyutil`-style trigger for tests and scripts:
        // swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(.init("<bundle ID>.toggle"), object: nil, deliverImmediately: true)'
        DistributedNotificationCenter.default().addObserver(forName: Self.toggleNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.toggle() }
        }

        let daily = UrgentIntake.runs(on: hosts)
        own?.starting(in: self, hosts: hosts)
        if daily { startIntake(hosts: hosts) }
        own?.started(in: self, runner: runner, hosts: hosts)
        if rulesArgument != nil || (daily && UserDefaults.standard.object(forKey: "rulesSocket") as? Bool != false) {
            rulesPath = rulesArgument ?? LaunchRules.socketPath
            rulesFixture?.apply(to: model)
            if rulesFixture == nil { own?.startTakes(in: self, beside: rulesArgument) }
            startRules()
        }
        refresh()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.startRules()
                self?.refresh()
            }
        }
        if daily { own?.followOpenWorkspace(in: self) }
        log.notice("Started on \(hosts.here.label, privacy: .public), \(hosts.other.map { "sending to " + $0.label } ?? "the only Mac", privacy: .public)\(dryRun ? " in dry-run mode" : "", privacy: .public)")

        if arguments.contains("--show") {
            let query = arguments.firstIndex(of: "--query").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            show(query: query ?? "")
        }
    }

    /// `--show-card`: the card on a Mac that keeps no board, to look at or record. It saves what's seen in a folder of
    /// its own.
    private func showCard(fixture: URL, hosts: Hosts) {
        let made = FileManager.default.contents(atPath: fixture.path).flatMap { try? JSONDecoder().decode(UrgentFixture.self, from: $0) }
        guard let made, case let urgent = made.waits(hosts: hosts, now: .now), !urgent.isEmpty else {
            FileHandle.standardError.write(Data("No urgent waits to show in \(fixture.path)\n".utf8))
            exit(1)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("show-card-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // What a press opens goes to the output instead.
        let card = UrgentCardPanel(stateDir: dir, open: { wait in
            FileHandle.standardOutput.write(Data("Would open \(wait.name)\n".utf8))
            return true
        }, launcherTakesKeys: { false })
        card.rehearsing = true
        self.card = card
        let sound = reach.read().sound, important = made.important(hosts: hosts, now: .now)
        func post(_ waits: [UrgentBoard.Wait], again: Bool) {
            for wait in waits { card.queue.post(ToastItem(wait: wait, again: again, sound: sound, now: .now)) }
        }
        func show(_ delay: Double, _ step: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: step) }
        let last = important.isEmpty ? 0.0 : 24
        if !important.isEmpty {
            card.update(important)
            show(1) { post(Array(important.prefix(1)), again: false) }
            show(12) { post(important, again: true) }
            show(last + 3) { post(important.map { var wait = $0; wait.since += 1; return wait }, again: false) }
        }
        show(last) {
            card.gone = { NSApp.terminate(nil) }
            card.update(urgent.prefix(2) + important)
        }
    }


    /// `--time-openings`: opens and closes the panel as a press does, with a reading between, as each minute brings one.
    private func timeOpenings(_ count: Int, fixture: URL?, list: Bool) async {
        func read() async {
            guard let fixture else {
                await model.refresh()
                model.readDefaults()
                images.update(model.images)
                return panel.prepare()
            }
            guard let data = FileManager.default.contents(atPath: fixture.path),
                  let made = try? JSONDecoder().decode(QueueFixture.self, from: data) else {
                FileHandle.standardError.write(Data("Couldn't read the queue fixture at \(fixture.path)\n".utf8))
                exit(1)
            }
            let reading = made.reading(hosts: model.hosts, now: .now)
            for (mac, list) in reading.workspaces { model.apply(workspaces: list, on: mac) }
            model.apply(inbox: reading.inbox)
            panel.prepare()
        }
        var times: [OpenTime] = []
        panel.opened = { times.append($0) }
        for turn in 1...count {
            await read()
            try? await Task.sleep(for: .seconds(2))
            panel.show(query: "", list: list)
            for _ in 0..<100 where times.count < turn { try? await Task.sleep(for: .milliseconds(100)) }
            guard let time = times.last, times.count == turn else {
                print("opening \(turn): no frame in 10 s")
                exit(1)
            }
            print("opening \(turn): \(time.total) ms, built in \(time.built) with \(time.work) of work, \(model.rows.count) rows")
            try? await Task.sleep(for: .milliseconds(500))
            // Typed text and its rows, so the next opening starts from what a used panel leaves.
            model.setQuery("fix the timer")
            try? await Task.sleep(for: .milliseconds(400))
            panel.hide()
        }
        let median = OpenTimes.median(times)!, worst = times.map(\.total).max()!, work = OpenTimes.median(times, \.work)!
        print("median \(median) ms, worst \(worst) ms; median work \(work) ms, budget \(OpenTimes.workBudget) ms")
        exit(work > OpenTimes.workBudget ? 1 : 0)
    }

    private func toggle() {
        if panel.isVisible {
            panel.hide()
        } else {
            show(query: "")
            refresh()
        }
    }

    /// Opens the panel, then attaches screenshots taken in the last few minutes.
    /// A screenshot whose thumbnail still shows reaches the save folder about five
    /// seconds later, so the panel keeps looking for eight seconds while it's open.
    private func show(query: String) {
        panel.show(query: query, pressed: Hotkey.pressed)
        openings += 1
        let opening = openings
        let model = model!
        Task {
            for second in 0...8 {
                if second > 0 { try? await Task.sleep(for: .seconds(1)) }
                guard openings == opening, second == 0 || panel.isVisible else { return }
                let skipping = model.usedScreenshots.union(model.screenshots.values.map(\.name))
                let found = await screenshots.recent(skipping: skipping)
                guard openings == opening, !found.isEmpty else { continue }
                log.notice("Attached \(found.count) recent screenshots")
                model.attach(screenshots: found)
            }
        }
    }

    func refresh(again: Bool = false) {
        // A fixture's readings are the only ones.
        if rulesFixture != nil { return }
        own?.refreshing(in: self)
        if let outbox { Task { [launches] in _ = await (outbox.refresh(), launches.refresh()) } }
        Task {
            await model.refresh(again: again)
            model.readDefaults()
            images.update(model.images)
            panel.prepare()
            intake?.reconciled(began: model.refreshedAt)
            own?.reconciled(began: model.refreshedAt)
        }
    }

    /// The important waits' queue, on the card.
    private func wire(_ queue: ToastQueue, to intake: UrgentIntake) {
        queue.active = { ActiveWorkspace.read() }
        queue.recheck = { [weak intake] in await intake?.recheck() }
        // It asks for the fresh read the waits need.
        queue.returned = { [weak intake] in intake?.returned() }
        queue.drew = { [weak intake] in intake?.drew($0) }
        queue.seen = { [weak intake] in intake?.seen($0) }
        queue.recalled = { [weak intake] in intake?.recalled($0) }
        intake.post = { [weak queue] in queue?.post($0) }
        intake.takeDown = { [weak queue] in queue?.takeDown($0) }
    }

    /// Takes the stage hook's notices from the inbox as they land, applies the leftovers, and reads each Mac's `ws list`
    /// and the hook's facts into the board.
    private func startIntake(hosts: Hosts) {
        let intake = UrgentIntake(macs: hosts.all)
        self.intake = intake
        intake.report = { log.notice("\($0, privacy: .public)") }
        if !AXIsProcessTrusted() {
            log.error("No Accessibility grant: the card's urgent and important (⭐) rows show even for the workspace the user is in")
        }
        let card = UrgentCardPanel(stateDir: intake.state, open: { [weak self] wait in await self?.openWait(wait.key, hosts: hosts) ?? false },
                                   launcherTakesKeys: { [weak self] in self?.panel.takesKeys ?? false })
        self.card = card
        card.on = { [reach] in reach.read().card }
        join(card)
        wire(card.queue, to: intake)
        intake.dials = { [reach] in reach.read() }
        intake.waitsChanged = { [weak card] waits in card?.update(waits) }
        card.drew = { [weak intake] rows in intake?.carded(rows) }
        intake.wantsList = { [weak self] in self?.refresh(again: true) }
        intake.replied = { [weak self] key, at in
            if let self { own?.replied(key, at: at, in: self) }
        }
        let model = model!
        model.hostRead = { [weak intake, weak self] mac, list, facts, started in
            intake?.read(mac, list: list, facts: facts, started: started)
            self?.own?.read(mac, list: list, facts: facts, started: started)
        }
        intake.inbox.prepare()
        let fd = open(intake.inbox.dir.path, O_EVTONLY | O_CLOEXEC)
        if fd >= 0 {
            let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write], queue: .main)
            watch.setEventHandler { [weak intake] in MainActor.assumeIsolated { _ = intake?.drain() } }
            watch.setCancelHandler { close(fd) }
            watch.resume()
            inboxWatch = watch
        } else {
            // Each reconcile still drains it, every 60 s.
            log.error("Couldn't watch the pinned-priority inbox: \(String(cString: strerror(errno)), privacy: .public)")
        }
        intake.drain()
        log.notice("Taking pinned-priority notices at \(intake.inbox.dir.path, privacy: .public)")
    }

    /// The card and the toast keep out of each other's way and share ⌃⌥L, which the card holds.
    func join(_ card: UrgentCardPanel) {
        let toaster = toaster!
        toaster.card = { [weak card] in card?.frame }
        toaster.hint = { [weak card] in card?.toastHint }
        card.moved = { [weak toaster] in toaster?.cardMoved() }
        card.drawn = { [weak toaster] in toaster?.hintMayHaveChanged() }
        card.toast = { [weak toaster] in toaster?.takesKey ?? false }
        card.openToast = { [weak toaster] in toaster?.openByKey() }
    }

    private static var forkInstalled: Bool { Bundle(path: ParadevApp.forkInstallPath)?.bundleIdentifier == ParadevApp.fork.bundleId }

    /// Serves the launch rules, unless they're served already or off. The refresh timer tries again, since an install can
    /// start this launcher before the old one has let go of the socket.
    private func startRules() {
        guard let rulesPath else { return }
        // Any program this user runs can ask here for screenshots, so only while the app that needs it is there.
        guard rulesPath != LaunchRules.socketPath || FileManager.default.fileExists(atPath: ParadevApp.forkInstallPath) && Self.forkInstalled else {
            rules?.stop()
            return rules = nil
        }
        guard rules == nil else { return }
        let server = RulesSocket(path: rulesPath) { [weak self] line in
            await self?.answerRules(line) ?? Data()
        }
        do {
            try server.start()
            rules = server
            rulesFailure = nil
            own?.serving(in: self)
            log.notice("Serving the launch rules at \(rulesPath, privacy: .public)")
        } catch {
            let failure = String(describing: error)
            if failure != rulesFailure { log.error("Couldn't serve the launch rules: \(failure, privacy: .public)") }
            rulesFailure = failure
        }
    }

    private func answerRules(_ request: Data) async -> Data {
        let start = ContinuousClock.now
        let placedDir = rulesFixture == nil ? paradev.placedDir : (rulesPath ?? "") + "-placed"
        let doors = own?.doors(in: self)
        let (reply, line) = await LaunchRules.respond(request, model: model, memory: rulesMemory, placedDir: placedDir, fresh: { [weak self] in
            self?.freshenRules()
        }, recent: { [weak self] skipping in
            await self?.screenshots.recent(skipping: skipping) ?? []
        }, open: doors?.open, send: doors?.send, hide: doors?.hide, hold: doors?.hold, take: rulesFixture == nil ? doors?.take : nil)
        log.notice("Launch rules \(line, privacy: .public) in \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms")
        return reply
    }

    /// This Mac's load and cap as they are now; the other Macs' come from the last refresh, and an old one starts another.
    private func freshenRules() {
        if let rulesFixture { return rulesFixture.apply(to: model) }
        model.readLoad()
        if model.refreshedAt.map({ Date.now.timeIntervalSince($0) > LaunchRules.refreshAfter }) ?? true { refresh() }
    }

    /// Opens a wait's workspace from the card, ⌃⌥L or a ping's toast, on the Mac it lives on. True once it opened. A saved wait
    /// whose Mac left hosts.json doesn't open: the row stays.
    @discardableResult
    func openWait(_ key: UrgentBoard.Key, hosts: Hosts) async -> Bool {
        guard let mac = hosts.mac(hostId: key.host) else {
            if hosts.isLearning {
                toaster.show(error: "Not opened: ParaDev hasn't listed this Mac's workspaces yet")
                return false
            }
            log.error("Marked \(key.ws, privacy: .public)'s Mac \(key.host, privacy: .public) isn't in hosts.json")
            toaster.show(error: "Not opened: its Mac isn't in hosts.json")
            return false
        }
        log.notice("Opening marked \(key.ws, privacy: .public) on \(mac.label, privacy: .public)")
        do {
            try await panel.keepingDraft { try await launcher.open(workspace: key.ws, on: mac) }
            return true
        } catch {
            toaster.show(error: error.localizedDescription)
            return false
        }
    }

    /// Reads the messages the last run kept, and looks after them.
    private func startOutbox() {
        let outbox = Outbox(paradev: paradev), model = model!
        self.outbox = outbox
        outbox.report = { log.error("\($0, privacy: .public)") }
        let show = { [launches] (ends: [UUID: Outbox.End]) in
            model.apply(messages: (outbox.offered + launches.offered).sorted { $0.at > $1.at }, ends: ends)
        }
        outbox.changed = { show($1) }
        launches.report = outbox.report
        launches.changed = { show([:]) }
        launches.failed = { [weak self] one in
            guard let self else { return }
            // One that may have started waits in the list, as a message does.
            if !one.mayHaveArrived { model.unsent(one.message(in: self.paradev.hosts)) }
            self.kept(one)
        }
        launches.refused = { [weak self] why in
            log.notice("A session's prompt wasn't started again: \(why, privacy: .public)")
            self?.toaster.show(error: "Not started. " + why)
        }
        launcher.launches = launches
        outbox.asking = { [weak self] in self?.toaster.sending($0) }
        outbox.news = { [weak self] news in
            guard let self else { return }
            switch news {
            case .arrived(let one):
                log.notice("Message to \(one.workspaceId, privacy: .public) had arrived")
                self.toaster.arrived(one.message(in: self.paradev.hosts))
            case .queued(let one):
                log.notice("Message to \(one.workspaceId, privacy: .public) waits in Codex's queue")
                self.toaster.waiting(one.message(in: self.paradev.hosts))
            case .kept(let one):
                self.kept(one)
            }
        }
        Task {
            // A message that didn't read may still need its files.
            let whole = await (outbox.refresh(), launches.refresh())
            guard whole.0, whole.1 else { return log.error("Old attachments stay, since a kept message didn't read") }
            let files = outbox.files.union(launches.files).union(model.pressed.flatMap { $0.files ?? [] })
            DispatchQueue.global(qos: .utility).async { Attachments.prune(keeping: files) }
        }
    }

    private func kept(_ one: KeptMessage) {
        if one.launch {
            log.error("\(one.title, privacy: .public) \(one.problem ?? "no reason", privacy: .public)")
        } else {
            log.notice("Message to \(one.workspaceId, privacy: .public) kept, \(one.mayHaveArrived ? "maybe sent" : "not sent", privacy: .public): \(one.problem ?? "no reason", privacy: .public)")
        }
        toaster.kept(one, on: one.mac(in: paradev.hosts)) { [weak self] in
            guard let self else { return }
            if self.model.keptDraft { self.show(query: "") }
            guard self.model.takesBack(one, open: self.panel.isVisible) else { return }
            self.show(query: "")
            self.model.bringBack(one.id)
        }
    }

    /// The panel closes once the message is on disk, and keeps the text when it can't be. What the session's Mac says
    /// comes later, as a toast.
    private func send(_ message: ThreadMessage) {
        model.saveStarted()  // before the task starts, so a second Return can't send it twice
        let showing = panel.generation, model = model!, outbox = outbox!
        let slow = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled, panel.generation == showing { model.saveSlow() }
        }
        Task {
            let saving = await outbox.save(message)
            slow.cancel()
            // Esc or another app may have closed it, and the user may have opened it again since.
            let open = panel.isVisible && panel.generation == showing
            switch saving {
            case .saved(let id):
                if open { panel.hide(restoringFocus: true) }
                model.saved(message, open: open)
                sent(message, await outbox.send(id, message))
            case .ended(let why):
                log.notice("Message to \(message.workspaceId, privacy: .public) not sent again: \(why, privacy: .public)")
                if open { model.ended(message, why: why) }
            case .underway:
                log.notice("Message to \(message.workspaceId, privacy: .public) is still being sent, so this Return did nothing")
                if open { model.underway(message) }
            case .failed(let id, let why):
                log.error("Message to \(message.workspaceId, privacy: .public) wasn't sent: \(why, privacy: .public)")
                if open {
                    model.unsaved(message, as: id, why: why)
                } else if let one = model.messages.first(where: { $0.id == id }) {
                    model.unsent(one.message(in: paradev.hosts))
                    kept(one)
                }
            case .warned(let id, let why):
                log.notice("Message to \(message.workspaceId, privacy: .public) not sent again: it may have arrived")
                if open {
                    model.unsaved(message, as: id, why: why, warned: true)
                } else if let one = model.messages.first(where: { $0.id == id }) {
                    kept(one)
                }
            }
        }
    }

    /// The sidebar's Recent has the session at once. A miss only makes it minutes late, so it's logged, not shown.
    func noteRecent(_ id: String) async {
        if let why = await paradev.wrote(workspace: id) {
            log.error("Recent wasn't told of \(id, privacy: .public): \(why, privacy: .public)")
        }
    }

    private func sent(_ message: ThreadMessage, _ outcome: Outbox.Outcome) {
        let to = message.workspaceId
        switch outcome {
        case .sent:
            log.notice("Message sent to \(to, privacy: .public) on \(message.mac.label, privacy: .public)")
            toaster.sent(message)
            Task { await noteRecent(to) }
        case .arrived:
            log.notice("Message to \(to, privacy: .public) had arrived, so it wasn't sent again")
            toaster.arrived(message)
        case .queued:
            log.notice("Message to \(to, privacy: .public) waits in Codex's queue, so it wasn't sent again")
            toaster.waiting(message)
        case .gone:
            log.notice("Message to \(to, privacy: .public) was taken by another launcher")
            toaster.show(error: "Another copy of the launcher sent, discarded, or is sending your message to \(message.name).")
        case .kept(let one):
            // One that may have arrived waits in the list. Only one that surely didn't comes back by itself.
            if !one.mayHaveArrived { model.unsent(one.message(in: paradev.hosts)) }
            kept(one)
        case .opens(let one):
            if !one.mayHaveArrived { model.unsent(one.message(in: paradev.hosts)) }
            kept(one)
            Task {
                do { try await launcher.open(workspace: to, on: message.mac) } catch { toaster.show(error: error.localizedDescription) }
            }
        }
    }

    private func perform(_ effect: Effect) {
        switch effect {
        case .stay:
            break
        case .close:
            panel.hide(restoringFocus: true)
        case .launch(let plan):
            let kept = model.kept(plan)  // the panel's close clears the field
            panel.fly { [toaster] prompt, covered in toaster?.fly(plan, id: kept.id, from: prompt, covered: covered) }
            Task {
                var plan = plan
                guard await launches.begin(kept) else { return }
                if plan.detect {
                    toaster.finding(plan, id: kept.id)
                    plan = await model.resolve(plan)
                }
                if let made = await launcher.start(plan, keeping: kept.id) { await noteRecent(made.id) }
            }
        case .open(let id, let mac):
            panel.hide(restoringFocus: false)
            Task {
                do { try await launcher.open(workspace: id, on: mac) } catch { toaster.show(error: error.localizedDescription) }
            }
        case .restore(let id, let mac):
            panel.hide(restoringFocus: false)
            Task {
                do {
                    try await launcher.restore(workspace: id, on: mac)
                    log.notice("Restored \(id, privacy: .public) on \(mac.label, privacy: .public)")
                } catch { toaster.show(error: error.localizedDescription) }
                refresh()
            }
        case .openPage(let id, let slug, let mac):
            panel.hide(restoringFocus: false)
            Task {
                do {
                    try await launcher.open(workspace: id, on: mac)
                    try await paradev.openPage(workspace: id, slug: slug)
                } catch { toaster.show(error: error.localizedDescription) }
            }
        case .priority(let id, let level, let mac):
            // The panel stays open on the queue; the row moves once the hook has renamed it. A pick made while one
            // runs for this workspace waits for it (PriorityChanges).
            let model = model!, priorities = priorities!
            Task {
                await priorities.set(level, workspace: id, on: mac) { level, mac, outcome in
                    switch outcome {
                    case .failed(let reason):
                        log.notice("priority \(Priority.word(level), privacy: .public) on \(id, privacy: .public) at \(mac.label, privacy: .public) failed: \(reason, privacy: .public)")
                        self.toaster.show(error: "Priority not set: \(reason)")
                        // A timeout may still have renamed it: a reading from before the call can't stand, and one
                        // more follows, as after a rename.
                        model.mayHaveChanged(mac)
                    case .renamed(let name, let tags):
                        log.notice("priority \(Priority.word(level), privacy: .public) on \(id, privacy: .public) at \(mac.label, privacy: .public): set")
                        model.renamed(workspace: id, on: mac, name: name, tags: tags)
                    }
                    self.refresh()
                }
            }
        case .message(let message):
            send(message)
        case .discard(let row):
            let showing = panel.generation
            Task {
                guard let why = row.launch ? await launches.discard(row) : await outbox.discard(row) else { return }
                if panel.generation == showing { model.discardFailed(why) } else { toaster.show(error: "Your \(row.launch ? "prompt" : "message") couldn't be discarded: \(why)") }
            }
        case .copy(let kept):
            NSPasteboard.general.clearContents()
            model.copied(kept, NSPasteboard.general.setString(kept.copy, forType: .string))
        case .openAction, .call, .endCall:
            own?.perform(effect, in: self)
        case .answer(let answer) where answer.press != nil:
            // On a Codex question, which only the Inbox has.
            own?.perform(effect, in: self)
        case .answer(let answer):
            // The panel stays open for the next one; the row has already left the queue.
            let model = model!, to = model.workspaceId(of: answer)
            Task {
                let placed: Answer
                do {
                    placed = try await paradev.placing(answer)
                } catch {
                    model.finished(answer, refusal: ActRefusal(error.localizedDescription))
                    return toaster.refused(answer, reason: error.localizedDescription)
                }
                let refusal = await model.send(placed, again: true)
                log.notice("\(answer.action.rawValue, privacy: .public) on \(answer.workspace, privacy: .public): \(refusal?.outcome ?? "sent", privacy: .public)")
                if let refusal { toaster.refused(answer, reason: refusal.reason) } else if let to { Task { await noteRecent(to) } }
                refresh()
            }
        }
    }

    /// An Edit menu, so ⌘V, ⌘C, ⌘A, and ⌘Z reach the field. macOS adds Start
    /// Dictation and Emoji & Symbols to a menu titled Edit on its own.
    private static func menu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

}
