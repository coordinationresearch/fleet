#if os(macOS)
import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI


@main
struct QuotasApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // A menu bar app: LSUIElement hides the Dock icon. The Settings scene
        // exists so the app has a main menu for ⌘R, ⌘W, and ⌘Q.
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appTermination) {
                    Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                        .keyboardShortcut("w")
                    Button("Quit Fleet") { NSApp.terminate(nil) }
                        .keyboardShortcut("q")
                }
                CommandMenu("Usage") {
                    Button("Refresh") { Task { await appDelegate.store.refreshUsage(); await appDelegate.store.refreshSpend() } }
                        .keyboardShortcut("r")
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    // Lazy, so a pipeline snapshot never reads the usage history on the Desktop.
    lazy var store = QuotasStore()
    private var statusItem: StatusItemController?
    private let popover = RestingPopover()
    /// The sections he opened or closed, in every popover.
    private let folds = Folds(in: .standard)
    let pipeline = PipelineStore()
    private var pipelineItem: PipelineItemController?
    private var live: LiveStore { pipeline.live }
    private let pipelinePopover = RestingPopover()
    let macs = MacsStore()
    private var macsItem: MacsItemController?
    private let macsPopover = RestingPopover()
    lazy var battery = BatteryStore()
    private var batteryItem: BatteryItemController?
    private let batteryPopover = RestingPopover()
    private var hotKeys: [HotKey] = []
    private lazy var alerts = Alerts()

    /// Held for the life of the copy that shows the menu bar items; the kernel lets go of it when that copy exits.
    private static var instanceLock: Int32 = -1

    /// Whether another copy of this bundle holds the live app's lock after 5 s: an install's `pkill` then `open` can
    /// start the new copy while the old one is still exiting. A lock, not a process list, so two copies starting
    /// together can't both quit, and snapshot runs, which never take it, never count. It lives in ~/.local/state,
    /// which no cache cleanup empties; a lock that can't be taken for another reason lets the launch go ahead.
    static func anotherCopyRuns() -> Bool {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/fleet")
        let path = dir.appendingPathComponent("\(Bundle.main.bundleIdentifier ?? "fleet").instance.lock").path
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { Darwin.close(fd); return false }
            if ProcessInfo.processInfo.systemUptime >= deadline { Darwin.close(fd); return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        instanceLock = fd
        return false
    }


    func applicationDidFinishLaunching(_ notification: Notification) {
        // On 2026-12-17 an agent ran `Fleet --version` over SSH to read the build; with no such flag it started a
        // second Fleet, whose items sat beside the first for 8 hours.
        if CommandLine.arguments.contains("--version") {
            print("Fleet \(Bundle.main.object(forInfoDictionaryKey: "FleetCommit") as? String ?? "unknown")")
            exit(0)
        }
        TimeRange.migrateSaved()
        #if DEBUG
        // As the unit tests' host, start nothing: no menu bar items, no reads of the Desktop.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        if let dir = Screenshots.directory {
            Task { await Screenshots.run(store: store, to: dir) }
            return
        }
        #endif
        // After the snapshot runs and the test host, which may run beside a live copy.
        if Self.anotherCopyRuns() {
            NSLog("Fleet: another copy of %@ runs; quitting", Bundle.main.bundleIdentifier ?? "?")
            exit(0)
        }
        // Created first, so it starts rightmost; its autosave name keeps it wherever the user drags it.
        if BatteryStore.present {
            batteryItem = BatteryItemController(store: battery, target: self, action: #selector(toggleBattery))
            batteryPopover.behavior = .transient
            batteryPopover.delegate = self
            batteryPopover.contentViewController = NSHostingController(rootView: BatteryView(store: battery, macs: macs).environment(\.folds, folds))
            battery.start()
            macs.onHereEnergy = { [battery] groups in battery.noteEnergy(groups) }
        }
        statusItem = StatusItemController(store: store, target: self, action: #selector(togglePopover))
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: QuotasView(store: store, live: live).environment(\.folds, folds))
        QuotasHistoryWindow.shared.beforeShow = { [weak self] in self?.closePopovers() }
        Updates.shared.beforeShow = { [weak self] in self?.closePopovers() }
        Updates.shared.start()
        LauncherSwitch.shared.start()
        store.start()
        // Created third, so it sits left of the usage item.
        macsItem = MacsItemController(store: macs, target: self, action: #selector(toggleMacs))
        macsPopover.behavior = .transient
        macsPopover.delegate = self
        macsPopover.contentViewController = NSHostingController(rootView: MacsView(store: macs).environment(\.folds, folds))
        macs.start()
        // Created last, so it sits leftmost, left of the Macs item.
        pipelineItem = PipelineItemController(store: pipeline, target: self, action: #selector(togglePipeline))
        pipelinePopover.behavior = .transient
        pipelinePopover.delegate = self
        pipelinePopover.contentViewController = NSHostingController(rootView: PipelineView(store: pipeline).environment(\.folds, folds))
        pipeline.live.subs = { [unowned self] in max(self.store.claude.count, 1) }
        pipeline.start()
        #if DEBUG || FLEET_PUBLIC
        PairPhoneWindow.shared.beforeShow = { [weak self] in self?.closePopovers() }
        PhonePairing.shared.start(usage: store, pipeline: pipeline, macs: macs, battery: BatteryStore.present ? battery : nil)
        #endif
        hotKeys = [
            HotKey(keyCode: kVK_ANSI_RightBracket, modifiers: cmdKey | controlKey) { [weak self] in self?.togglePopover() },
            HotKey(keyCode: kVK_ANSI_LeftBracket, modifiers: cmdKey | controlKey) { [weak self] in self?.toggleMacs() },
            HotKey(keyCode: kVK_ANSI_Minus, modifiers: cmdKey | controlKey) { [weak self] in self?.toggleBattery() },
        ]
        hotKeys.append(HotKey(keyCode: kVK_ANSI_I, modifiers: cmdKey | controlKey) { [weak self] in self?.togglePipeline() })
        #if !DEBUG
        // Start at login, like the menu bar apps it sits beside.
        // The login item remembers the app's path, so when the app moves (Quotas.app became
        // Fleet.app), register again from here instead of trusting the old entry.
        let path = Bundle.main.bundlePath
        if UserDefaults.standard.string(forKey: "loginItemPath") != path {
            try? SMAppService.mainApp.unregister()
            if (try? SMAppService.mainApp.register()) != nil { UserDefaults.standard.set(path, forKey: "loginItemPath") }
        } else if SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
        #endif
    }


    /// Opens the Macs popover unless it's open already.
    private func showMacs() {
        guard open !== macsPopover, let button = macsItem?.button else { return }
        toggle(macsPopover, from: button) { [macs] in macs.popoverOpened() }
    }

    @objc private func toggleBattery(_ sender: Any? = nil) {
        guard let button = batteryItem?.button else { return }
        toggle(batteryPopover, from: button, clicked: sender != nil) { [battery] in battery.popoverOpened() }
    }

    @objc private func toggleMacs(_ sender: Any? = nil) {
        guard let button = macsItem?.button else { return }
        // The popover opens on All Macs wherever the click lands (docs/plans/fleet-overview.md); its rows pick a machine.
        toggle(macsPopover, from: button, clicked: sender != nil) { [macs] in macs.popoverOpened() }
    }

    @objc private func togglePipeline(_ sender: Any? = nil) {
        guard let button = pipelineItem?.button else { return }
        toggle(pipelinePopover, from: button, clicked: sender != nil) { [pipeline] in
            if (pipeline.updatedAt.map { Date.now.timeIntervalSince($0) } ?? .infinity) > 60 { Task { await pipeline.refresh() } }
            Task { await pipeline.readSessions(ifOlderThan: 120) }
        }
    }

    /// Closes every popover at once, for a window that opens over them.
    private func closePopovers() {
        // The window takes focus, so closing them hands it back to no other app.
        previous = nil
        for p in [popover, pipelinePopover, macsPopover, batteryPopover] where p.isShown { p.close() }
    }

    @objc private func togglePopover(_ sender: Any? = nil) {
        guard let button = statusItem?.button else { return }
        toggle(popover, from: button, clicked: sender != nil) { [store] in store.refreshIfStale() }
    }

    /// The popover open now, not counting one animating closed, which still reports isShown.
    private weak var open: RestingPopover?
    /// The app that was in front before a popover opened, to hand focus back when it closes.
    private var previous: NSRunningApplication?

    /// The popover that closed last, and the uptime when it began to.
    private var closed: (popover: NSPopover, at: TimeInterval)?

    /// Whether a click's action belongs to the press that closed the popover: it runs within half a second of the close.
    nonisolated static func sameClick(closed: TimeInterval, now: TimeInterval) -> Bool { now - closed < 0.5 }

    /// Opens one popover, or closes it with its animation if it's the one open.
    /// Switching closes the others at once, without animating, so a shortcut can
    /// go straight from one to another. `clicked` is the menu bar item's own action, not a shortcut.
    private func toggle(_ target: RestingPopover, from button: NSStatusBarButton, clicked: Bool = false, beforeShow: () -> Void) {
        if open === target {
            target.performClose(nil)
            return
        }
        // The press can close the transient popover itself and still run this action, which would open it again.
        // Only the item's own action counts, never a shortcut. Fleet's own clock decides: asked for the time of the last
        // press, macOS made a click that should open the popover look like the one that closed it (docs/facts.md).
        if clicked, let closed, closed.popover === target,
           Self.sameClick(closed: closed.at, now: ProcessInfo.processInfo.systemUptime) {
            return
        }
        for p in [popover, pipelinePopover, macsPopover, batteryPopover] where p.isShown {
            p.animates = false
            p.close()
            p.animates = true
        }
        target.wake()
        beforeShow()
        if let front = NSWorkspace.shared.frontmostApplication, front != .current { previous = front }
        NSApp.activate()
        // Size to the content before showing: AppKit places the popover on screen by the size it
        // has at show time, and a hosting view that grows afterwards ran off the right edge.
        if let view = target.contentViewController?.view {
            view.layoutSubtreeIfNeeded()
            let size = view.fittingSize
            if size.width > 0, size.height > 0 { target.contentSize = size }
        }
        target.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        target.contentViewController?.view.window?.makeKey()
        open = target
    }


    func popoverWillClose(_ notification: Notification) {
        PopoverKeys.shared.reset()
        if let p = notification.object as? NSPopover {
            closed = (p, ProcessInfo.processInfo.systemUptime)
            (p as? RestingPopover)?.endTyping()
            if p === open { open = nil }
        }
        if (notification.object as? NSPopover) === batteryPopover { battery.popoverClosed() }
        if (notification.object as? NSPopover) === macsPopover { macs.popoverClosed() }
    }


    func applicationWillTerminate(_ notification: Notification) { LauncherSwitch.shared.quitNow() }

    /// Hands focus back to the app that was in front, once no popover is left open. A switch
    /// between popovers shows the next one before this runs, and a click into another app has
    /// already made that app active, so neither is overridden.
    func popoverDidClose(_ notification: Notification) {
        (notification.object as? RestingPopover)?.restLater()
        DispatchQueue.main.async { [self] in
            guard [popover, pipelinePopover, macsPopover, batteryPopover].allSatisfy({ !$0.isShown }), NSApp.isActive,
                  let app = previous, !app.isTerminated else { return }
            previous = nil
            NSApp.yieldActivation(to: app)
            app.activate()
        }
    }

}
#endif
