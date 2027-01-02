#if DEBUG
import AppKit
import Network
import SwiftUI

/// `Fleet Dev --screenshots <dir>` draws the README's pictures offscreen and quits. scripts/screenshots.py runs it
/// in a made-up home folder, so no real account, Mac, battery, project or workspace shows.
@MainActor
enum Screenshots {
    static var directory: URL? { folder(after: "--screenshots") ?? updatesDirectory ?? macsDirectory ?? pairingDirectory }
    /// `--snapshot-macs <dir> --fixture <json>` draws the Macs popover and its item from one saved reading, in dark and light.
    private static var macsDirectory: URL? { folder(after: "--snapshot-macs") }
    /// `--snapshot-updates <dir>` draws the update row instead (scripts/screenshots.py --updates).
    private static var updatesDirectory: URL? { folder(after: "--snapshot-updates") }
    /// `--snapshot-pairing <dir> -phoneLink` draws "Pair an iPhone": each popover's footer, and the window in every state.
    private static var pairingDirectory: URL? { folder(after: "--snapshot-pairing") }
    private static func folder(after flag: String) -> URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    /// Sections open or closed against their defaults, so the four popovers end at about the same height in fleet.jpg.
    /// FLEET_SHOTS_FLIP overrides them, for trying others.
    static var macs: Folds { folds("Macs", ["Controls": true]) }
    static var pipeline: Folds { folds("Pipeline", ["Working": false, "Workspaces": true]) }
    static var battery: Folds { folds("Battery", ["Energy": false]) }
    /// Quotas' one closed card, Pace band, opens with every other card.
    static var quotasCards: Bool { flips("quotas", [:])["Pace band"] == true }
    private static func folds(_ popover: String, _ standard: [String: Bool]) -> Folds {
        Folds(Dictionary(uniqueKeysWithValues: flips(popover.lowercased(), standard).map { ("\(popover)/\($0.key)", $0.value) }))
    }
    private static func flips(_ name: String, _ standard: [String: Bool]) -> [String: Bool] {
        guard let all = ProcessInfo.processInfo.environment["FLEET_SHOTS_FLIP"] else { return standard }
        // "macs=CPU,Memory;pipeline=-Working": a name opens its section, and one after a minus closes it.
        for part in all.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2, kv[0] == Substring(name) else { continue }
            return Dictionary(kv[1].split(separator: ",").map { $0.hasPrefix("-") ? (String($0.dropFirst()), false) : (String($0), true) },
                              uniquingKeysWith: { $1 })
        }
        return standard
    }

    static func run(store: QuotasStore, to dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if macsDirectory != nil { return drawMacs(to: dir) }
        if pairingDirectory != nil { return drawPairing(to: dir) }
        let fixture = Readers.home.appendingPathComponent("macs.json")
        guard let data = try? Data(contentsOf: fixture), let reading = try? JSONDecoder().decode(MacsReading.self, from: data) else {
            FileHandle.standardError.write(Data("No macs.json in \(Readers.home.path): run scripts/screenshots.py\n".utf8))
            exit(1)
        }
        // Each popover twice: on the window color, and on a clear background for scripts/compose.swift, or a web page
        // (scripts/screenshots.py --clear), to set on glass.
        let parts = dir.appendingPathComponent("parts")
        try? FileManager.default.createDirectory(at: parts, withIntermediateDirectories: true)
        func popover(_ view: some View, _ name: String) {
            if updatesDirectory != nil { return updateRow(under: view, name, to: dir) }
            write(view, to: dir.appendingPathComponent("\(name).png"))
            write(view, to: parts.appendingPathComponent("pop-\(name).png"), clear: true)
        }
        await store.refreshUsage()
        await store.refreshSpend()

        let macs = MacsStore(reading: reading)
        macs.selected = reading.macs.first?.key
        if let first = reading.macs.first { await macs.readLong(first) }
        // The other Macs' records are files here (scripts/screenshots.py), so no picture waits on ssh to a made-up Mac.
        let minutes = Readers.home.appendingPathComponent("macs-minutes")
        for mac in reading.macs.dropFirst() {
            await macs.readLong(mac, minuteRows: { ssh, _ in
                (try? String(contentsOf: minutes.appendingPathComponent("\(ssh).jsonl"), encoding: .utf8)).map(LoadHistory.parse)
            }, hourlyRows: { _, _ in [] })
        }
        popover(MacsView(store: macs, scrolls: false).environment(\.folds, Self.macs), "macs")

        guard let battery = demoBattery(now: .now) else {
            FileHandle.standardError.write(Data("No battery.json in \(Readers.home.path): run scripts/screenshots.py\n".utf8))
            exit(1)
        }
        popover(BatteryView(store: battery, macs: macs).environment(\.folds, Self.battery), "battery")

        guard let pipeline = demoPipeline(now: .now) else {
            FileHandle.standardError.write(Data("No pipeline/ readings in \(Readers.home.path): run scripts/screenshots.py\n".utf8))
            exit(1)
        }
        popover(PipelineView(store: pipeline, scrolls: false).environment(\.folds, Self.pipeline), "pipeline")
        // With the live reading, as App.swift hands it over, so the Spend card shows as it does in the app.
        popover(QuotasView(store: store, live: pipeline.live, scrolls: false).environment(\.cardsOpen, Self.quotasCards), "quotas")
        if updatesDirectory != nil { return longFooters(reading, to: dir) }
        let pipelineItem = PipelineItemController.image(pipeline.reading, macs: pipeline.live.series?.macs, waiting: pipeline.waitingNow)

        // In the menu bar's order, left to right.
        let bar = HStack(spacing: 14) {
            Image(nsImage: pipelineItem)
            Image(nsImage: MacsItemController.image(reading))
            Image(nsImage: StatusItemController.image(claude: store.claude, others: store.others, expected: store.expected, burn: StatusItemController.pace(store)))
            Image(nsImage: BatteryItemController.image(battery.reading, minutes: battery.minutesLeft?.minutes, limit: battery.limitState))
        }
        write(bar.padding(.horizontal, 12).padding(.vertical, 5), to: dir.appendingPathComponent("menubar.png"))
        write(bar.padding(.horizontal, 12).padding(.vertical, 5), to: parts.appendingPathComponent("menubar.png"), clear: true)
        LauncherSwitch.shared.draw(LauncherApp(in: .main)?.name, .on)
        for light in [false, true] {
            write(LauncherRow().frame(width: 380).padding(14), to: dir.appendingPathComponent("launcher-switch-\(light ? "light" : "dark").png"), light: light)
        }
        LauncherSwitch.shared.draw(nil)
        // Each item alone, on a clear background, for scripts/compose.swift to set in a menu bar over a wallpaper.
        let items: [(String, NSImage)] = [
            ("pipeline", pipelineItem),
            ("macs", MacsItemController.image(reading)),
            ("quotas", StatusItemController.image(claude: store.claude, others: store.others, expected: store.expected, burn: StatusItemController.pace(store))),
            ("battery", BatteryItemController.image(battery.reading, minutes: battery.minutesLeft?.minutes, limit: battery.limitState)),
        ]
        for (name, image) in items {
            write(Image(nsImage: image), to: parts.appendingPathComponent("item-\(name).png"), clear: true)
        }
        NSApp.terminate(nil)
    }

    /// The saved reading as it reads now, 45 seconds and 12 minutes after the last good read, and a Mac with no tools. The
    /// 10 minutes behind it are invented from its own numbers.
    private static func drawMacs(to dir: URL) {
        guard let url = folder(after: "--fixture"), let data = try? Data(contentsOf: url),
              let reading = try? JSONDecoder().decode(MacsReading.self, from: data) else {
            FileHandle.standardError.write(Data("--snapshot-macs needs --fixture <a saved reading>\n".utf8))
            exit(1)
        }
        let now = Date.now
        func store(readAgo: TimeInterval, missed: String? = nil) -> MacsStore {
            let s = MacsStore(), at = now.addingTimeInterval(-readAgo)
            for i in stride(from: 60, through: 0, by: -1) {
                let wave = sin(Double(i) / 6) * 9 + sin(Double(i) / 2.3) * 4
                let macs = reading.macs.map { mac in
                    var m = mac
                    if let user = mac.readings?.cpu?.user { m.readings?.cpu?.user = max(1, user + wave) }
                    if let load = mac.readings?.cpu?.load { m.readings?.cpu?.load = load.map { max(0.2, $0 + wave / 6) } }
                    if let app = mac.readings?.memory?.app { m.readings?.memory?.app = app + wave * 5e7 }
                    return m
                }
                s.noteLive(macs, at: at.addingTimeInterval(-10 * Double(i)))
            }
            s.show(reading, at: at)
            if let missed { s.missed(missed, now: now) }
            return s
        }
        let tools = "Needs Xcode's command line tools. In Terminal: xcode-select --install"
        let bare = MacsStore()
        bare.missed(tools)
        for (name, s) in [("alone", store(readAgo: 4)), ("alone-missed", store(readAgo: 45, missed: "Couldn't read this Mac")),
                          ("alone-unknown", store(readAgo: 720, missed: "Couldn't read this Mac")), ("alone-no-tools", bare)] {
            for light in [false, true] {
                let end = light ? "-light.png" : ".png"
                write(MacsView(store: s, scrolls: false), to: dir.appendingPathComponent(name + "-popover" + end), light: light)
                write(MacsView(store: s, scrolls: false, expandAll: true), to: dir.appendingPathComponent(name + "-open-popover" + end), light: light)
                write(Image(nsImage: MacsItemController.image(s.reading)).padding(6), to: dir.appendingPathComponent(name + "-menubar" + end), light: light)
            }
        }
        NSApp.terminate(nil)
    }

    /// Nothing here listens or pairs, and every name is made up.
    private static func drawPairing(to dir: URL) {
        let now = Date.now
        func draw(_ view: some View, _ name: String) {
            for light in [false, true] { write(view, to: dir.appendingPathComponent(name + (light ? "-light.png" : ".png")), light: light) }
        }
        let quotas = QuotasStore(), pipeline = PipelineStore(), macs = MacsStore(), battery = BatteryStore.remote()
        let sub = #"{"at": "", "merges": {}, "queue": {"stopped": false, "batch": null, "waiting": []}, "agents": {}, "load": {}, "cloud": []}"#
        var p = pipeline.state
        p.reading = try? JSONDecoder().decode(PipelineReading.self, from: Data(sub.utf8))
        p.updatedAt = now
        pipeline.apply(p)
        var q = quotas.state
        q.updatedAt = now
        quotas.apply(q)
        var b = battery.state
        b.updatedAt = now
        battery.apply(b)
        macs.show(MacsReading(macs: [], elapsed: 1.2), at: now)
        draw(QuotasView(store: quotas, live: pipeline.live, scrolls: false), "footer-quotas")
        draw(PipelineView(store: pipeline, scrolls: false), "footer-pipeline")
        draw(MacsView(store: macs, scrolls: false), "footer-macs")
        draw(BatteryView(store: battery, macs: macs), "footer-battery")

        let code = PhoneCode(name: "Atlas", port: PhoneWire.port, addresses: ["atlas.local", "192.168.1.20", "100.64.0.7"],
                             pin: Data((0..<32).map { _ in .random(in: 0...255) }), key: .random())
        let showing = PhonePairing.Step.showing(text: (try? code?.text) ?? "", ends: now.addingTimeInterval(105))
        func phone(_ name: String, daysAgo: Double) -> PairedPhone {
            PairedPhone(id: .random(), name: name, paired: now.addingTimeInterval(-86_400 * daysAgo), parts: Set(PhonePart.allCases), check: Data())
        }
        let sam = phone("Sam's iPhone", daysAgo: 12), spare = phone("Kitchen iPhone", daysAgo: 1)
        func page(_ name: String, _ step: PhonePairing.Step, _ phones: [PairedPhone] = [], problem: PhoneListener.Problem? = nil, kept: String? = nil,
                  removing: PhoneID? = nil) {
            let pairing = PhonePairing(allowed: false)
            pairing.draw(step, .init(listening: true, phones: phones, problem: problem, kept: kept))
            draw(PairPhonePage(pairing: pairing, removing: removing, scrolls: false), name)
        }
        page("window-code", showing)
        page("window-two-paired", showing, [sam, spare])
        page("window-remove", showing, [sam, spare], removing: sam.id)
        page("window-pairing", .connecting)
        page("window-paired", .paired(spare.name, spare.id), [sam, spare])
        page("window-removed", .removed, [sam])
        page("window-ended", .ended)
        page("window-unfinished", .unfinished)
        let problems: [(String, any Error)] = [
            ("port-taken", PhoneListener.Problem.portTaken), ("network", PhoneListener.Problem.network(PhoneListener.words(.posix(.ENETDOWN)))),
            ("no-address", PhoneListener.Problem.noAddress), ("not-saved", PhoneListener.Problem.notSaved), ("not-allowed", PhoneListener.Problem.notAllowed),
            ("keychain", PhoneKeychain.Failure(status: -25308)),
        ]
        for (name, problem) in problems { page("problem-" + name, .failed(PhoneTrouble(problem))) }
        page("problem-removal-not-saved", showing, [spare], kept: sam.name)
        page("problem-port-taken-paired", .paired(spare.name, spare.id), [sam, spare], problem: .portTaken)
        NSApp.terminate(nil)
    }

    /// A popover with the update row and without it, in light and dark.
    private static func updateRow(under view: some View, _ name: String, to dir: URL) {
        for (row, version) in [("row", ReadyVersion(version: "0.7.0", build: "6")), ("no-row", nil)] {
            Updates.shared.draw(version)
            for light in [false, true] {
                write(view, to: dir.appendingPathComponent("\(name)-\(row)-\(light ? "light" : "dark").png"), light: light)
            }
            guard name == "pipeline" else { continue }
            // The launcher's row in each state, over the update row and alone.
            for state in LauncherState.allCases {
                LauncherSwitch.shared.draw(LauncherApp(in: .main)?.name, state)
                for light in [false, true] {
                    write(view, to: dir.appendingPathComponent("launcher-\(state)-\(row)-\(light ? "light" : "dark").png"), light: light)
                }
            }
            LauncherSwitch.shared.draw(nil)
        }
    }

    /// The row over the longest footer, the Macs' when it says what went wrong, at its own width and at the Battery
    /// popover's, the narrowest. Then the Battery popover before it has read anything.
    private static func longFooters(_ reading: MacsReading, to dir: URL) {
        let macs = MacsStore()
        macs.apply(MacsStore.State(reading: reading, updatedAt: .now, problem: "Needs Xcode's command line tools. In Terminal: xcode-select --install",
                                   screenFailures: [:]))
        macs.selected = reading.macs.first?.key
        let view = MacsView(store: macs, scrolls: false).environment(\.folds, Self.macs)
        updateRow(under: view, "macs-long-footer", to: dir)
        updateRow(under: view.environment(\.popoverWiden, 360.0 / 440), "narrowest-long-footer", to: dir)
        let unread = BatteryStore(log: nil, archive: nil, alerts: nil, limits: nil, defaults: nil, saver: nil, awake: nil)
        updateRow(under: BatteryView(store: unread, macs: macs), "battery-unread", to: dir)
        NSApp.terminate(nil)
    }

    /// The Pipeline from the readings scripts/screenshots.py wrote in pipeline/, each as its script prints it: fleet.py,
    /// merges.py, flow.py, blockers.py (--fleet and --waiting), and live.py and starts.py on each Mac. Nil without them.
    private static func demoPipeline(now: Date) -> PipelineStore? {
        let dir = Readers.home.appendingPathComponent("pipeline")
        func data(_ name: String) -> Data? { try? Data(contentsOf: dir.appendingPathComponent(name)) }
        func read<T: Decodable>(_ name: String, as type: T.Type) -> T? { data(name).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
        func each<T: Decodable>(_ prefix: String, as type: T.Type) -> [T] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            return names.filter { $0.hasPrefix(prefix) }.sorted().compactMap { read($0, as: T.self) }
        }
        guard let reading = read("fleet.json", as: PipelineReading.self) else { return nil }
        let store = PipelineStore()
        let series = LiveSeries.merge(each("live-", as: LiveReading.self), cloud: [])
        store.apply(PipelineStore.State(reading: reading, updatedAt: now.addingTimeInterval(-40), problem: nil,
                                        blockers: read("blockers.json", as: BlockersReading.self), blockersAt: now.addingTimeInterval(-300),
                                        blockersFailed: false, live: LiveStore.State(series: series, pace: nil, day: [], readAt: now.addingTimeInterval(-10))))
        let readings = each("starts-", as: SessionReading.self)
        let starts = SessionStart.canonical(SessionReading.merge(readings, hosts: Host.all()))
        let at = now.addingTimeInterval(-120)
        store.apply(PipelineStore.HistoryState(history: read("merges.json", as: MergeHistory.self), historyAt: at, historyFailed: false,
                                               flow: read("flow.json", as: FlowReading.self), flowAt: at, flowFailed: false,
                                               sessions: SessionHours.from(starts, now: now), sessionDays: SessionDays.from(starts, now: now),
                                               starts: starts, sessionsAt: at, sessionMacs: readings.map(\.host), sessionsFailed: false))
        let waiting = data("waiting.json")
        store.showWaiting(WaitingNow.parse(waiting))
        store.showWorkspaces(WaitingNow.lists(waiting))
        return store
    }

    /// The laptop's battery from the battery.json scripts/screenshots.py wrote. Nil without it.
    private static func demoBattery(now: Date) -> BatteryStore? {
        struct Demo: Decodable {
            struct User: Decodable { var name: String; var power: Double }
            var reading: BatteryReading
            var recent: [BatterySample], day: [BatterySample], long: [BatterySample]
            var users: [User]
        }
        guard let data = try? Data(contentsOf: Readers.home.appendingPathComponent("battery.json")),
              let d = try? JSONDecoder().decode(Demo.self, from: data) else { return nil }
        let week = BatteryMath.hours(d.long.filter { $0.t > now.timeIntervalSince1970 - 7 * 86400 } + d.day)
        let days = BatteryMath.hours(d.long + d.day, size: 86400)
        let users = d.users.enumerated().map { EnergyUser(pid: 1000 + $0.offset, command: $0.element.name, power: $0.element.power) }
        return BatteryStore(reading: d.reading, recent: d.recent, day: d.day, users: users, now: now, week: week, days: days)
    }

    /// Draws the view in a window that never comes on screen, at 2x, so AppKit's controls draw too.
    /// Counts as the active window, as an open popover does, so a switch that's on is drawn in color.
    private final class ActiveWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        /// What AppKit asks before it colors a switch.
        @objc func hasKeyAppearance() -> Bool { true }
    }

    private static func write(_ view: some View, to url: URL, clear: Bool = false, light: Bool = false) {
        let host = NSHostingView(rootView: view.background(clear ? Color.clear : Color(nsColor: .windowBackgroundColor)))
        let size = host.fittingSize
        let window = ActiveWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: .now + 0.8)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif
