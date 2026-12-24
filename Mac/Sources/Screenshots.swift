#if DEBUG
import AppKit
import SwiftUI

/// `Fleet Dev --screenshots <dir>` draws the README's pictures offscreen and quits. scripts/screenshots.py runs it
/// in a made-up home folder, so no real account, Mac, battery, project or workspace shows.
@MainActor
enum Screenshots {
    static var directory: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--screenshots"), args.indices.contains(i + 1) else { return nil }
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
            write(view, to: dir.appendingPathComponent("\(name).png"))
            write(view, to: parts.appendingPathComponent("pop-\(name).png"), clear: true)
        }
        await store.refreshUsage()
        await store.refreshSpend()

        let macs = MacsStore(reading: reading)
        macs.selected = reading.macs.first?.key
        if let first = reading.macs.first { await macs.readLong(first) }
        popover(MacsView(store: macs, scrolls: false).environment(\.folds, Self.macs), "macs")

        let battery = demoBattery(now: .now)
        popover(BatteryView(store: battery, macs: macs).environment(\.folds, Self.battery), "battery")

        guard let pipeline = demoPipeline(now: .now) else {
            FileHandle.standardError.write(Data("No pipeline/ readings in \(Readers.home.path): run scripts/screenshots.py\n".utf8))
            exit(1)
        }
        popover(PipelineView(store: pipeline, scrolls: false).environment(\.folds, Self.pipeline), "pipeline")
        // With the live reading, as App.swift hands it over, so the Spend card shows as it does in the app.
        popover(QuotasView(store: store, live: pipeline.live, scrolls: false).environment(\.cardsOpen, Self.quotasCards), "quotas")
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

    /// A laptop on battery at 62%, after a day mostly on the charger.
    private static func demoBattery(now: Date) -> BatteryStore {
        let r = BatteryReading(pct: 62, external: false, charging: false, full: false, remainingMAh: 4890, maxMAh: 7883, designMAh: 8579,
                               cycles: 128, volts: 11.9, amps: -2.4, celsius: 30.2, macMinutes: 205, adapter: nil, telemetryW: nil,
                               notChargingReason: nil)
        let t = now.timeIntervalSince1970
        let recent = (0...36).map { i -> BatterySample in
            let wobble = Double(i % 3) - 1
            return BatterySample(t: t - Double(36 - i) * 10, pct: r.pct, draw: r.drawW + wobble, batt: r.batteryW - wobble, ac: false)
        }
        // Off the charger for the last 3 hours, from 100% down to 62%, so the 2-hour graph reads as one stretch.
        var day: [BatterySample] = []
        for m in stride(from: 1440, to: 0, by: -1) {
            let x = Double(m)
            let onBattery = m <= 180 || (m > 780 && m < 860)
            let draw: Double = onBattery ? 30 + 5 * sin(x / 23) + 2 * sin(x / 5) : 40 + 25 * max(0, sin(x / 170)) + Double(m % 4)
            let pct = m <= 180 ? 62 + 38 * x / 180 : 100
            day.append(BatterySample(t: t - x * 60, pct: Int(pct), draw: draw, batt: onBattery ? -draw : 0, ac: !onBattery))
        }
        // 90 days at 10-minute steps for the week and the 30- and 90-day ranges: workdays heavier than weekends.
        var long: [BatterySample] = []
        for s in stride(from: 90 * 144, to: 144, by: -1) {
            let at = t - Double(s) * 600
            let hour = Calendar.current.component(.hour, from: Date(timeIntervalSince1970: at))
            let weekday = Calendar.current.component(.weekday, from: Date(timeIntervalSince1970: at))
            let work = (9...19).contains(hour) ? (weekday == 1 || weekday == 7 ? 0.4 : 1.0) : 0.15
            let draw = 12 + 40 * work + 6 * sin(Double(s) / 7)
            let off = work > 0.5 && hour % 5 == 0
            long.append(BatterySample(t: at, pct: off ? 70 + hour % 3 * 8 : 96, draw: draw, batt: off ? -draw : 0, ac: !off))
        }
        let week = BatteryMath.hours(long.filter { $0.t > t - 7 * 86400 } + day)
        let days = BatteryMath.hours(long + day, size: 86400)
        let users = [("swift-frontend", 92.0), ("WindowServer", 41.0), ("node", 38.0), ("Safari", 17.0), ("Claude Code", 9.5)]
            .enumerated().map { EnergyUser(pid: 1000 + $0.offset, command: $0.element.0, power: $0.element.1) }
        return BatteryStore(reading: r, recent: recent, day: day, users: users, now: now, week: week, days: days)
    }

    /// Draws the view in a window that never comes on screen, at 2x, so AppKit's controls draw too.
    private static func write(_ view: some View, to url: URL, clear: Bool = false) {
        let host = NSHostingView(rootView: view.background(clear ? Color.clear : Color(nsColor: .windowBackgroundColor)))
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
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
