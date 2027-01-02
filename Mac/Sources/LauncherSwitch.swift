#if os(macOS)
import AppKit
import Darwin
import SwiftUI

/// What the launcher's row says beside its name.
enum LauncherState: String, CaseIterable, Sendable {
    case off = "Off"
    /// Opening it, which takes a few seconds the first time macOS checks it.
    case starting = "Starting…"
    case on = "On"
    /// It ended by itself twice, so Fleet left it closed.
    case stopped = "Stopped"
    /// A launcher from another app holds the one lock they share.
    case another = "Another launcher is running"
}

/// What the switch asks of macOS, so the tests can stand in for it.
@MainActor
struct LauncherDoors {
    /// Opens it, and returns its process ID, or nil when it didn't open.
    var open: @MainActor () async -> pid_t?
    /// Returns once the process ends, or at once when the task is cancelled.
    var ended: @MainActor (pid_t) async -> Void
    /// Quits every one of this launcher that runs, whoever opened it, and returns once they're gone.
    var quit: @MainActor () async -> Void
    /// The same as Fleet quits, which waits for no task.
    var quitNow: @MainActor () -> Void
    /// Whether another app's launcher runs.
    var another: @MainActor () -> Bool
    /// Waits, or returns at once when the task is cancelled.
    var pause: @MainActor (Duration) async -> Void
}

/// The launcher inside Fleet.app: whether it's on, and what it's doing. Fleet opens it when Fleet starts and quits it when
/// Fleet quits. Below the macOS it needs, and in a build without it, `name` is nil and there is no row.
@MainActor @Observable
final class LauncherSwitch {
    static let shared = LauncherSwitch()
    nonisolated static let key = "launcherOn"
    /// How long it waits before it opens one that ended by itself.
    nonisolated static let breath = Duration.seconds(1)
    /// How long it opens nothing once the Mac starts to log out. Fleet is gone by then, unless the logout was cancelled,
    /// which macOS tells nobody.
    nonisolated static let logout = Duration.seconds(60)
    /// How often it looks whether the other launcher still runs.
    nonisolated static let look = Duration.seconds(10)

    /// The launcher's own name, which its project file gives it.
    private(set) var name: String?
    private(set) var isOn = false
    private(set) var state = LauncherState.off
    @ObservationIgnored private var doors: LauncherDoors?
    @ObservationIgnored private var defaults = UserDefaults.standard
    @ObservationIgnored private var loggingOut = false
    @ObservationIgnored private var logoutEnd: Task<Void, Never>?
    /// The work under way. Each waits for the one before it, so two never open or quit it at once.
    @ObservationIgnored private(set) var task: Task<Void, Never>?

    func start() {
        guard let app = LauncherApp(in: .main) else { return }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.macLogsOut() }
        }
        start(name: app.name, doors: app.doors, defaults: .standard)
    }

    func start(name: String, doors: LauncherDoors, defaults: UserDefaults) {
        self.name = name
        self.doors = doors
        self.defaults = defaults
        isOn = defaults.bool(forKey: Self.key)
        settle()
    }

    /// Also opens one that stopped.
    func turn(on: Bool) {
        isOn = on
        defaults.set(on, forKey: Self.key)
        settle()
    }

    /// The Mac quits the launcher too, so until `logout` has passed none is opened, and one that ends hasn't crashed.
    func macLogsOut() {
        guard let doors else { return }
        loggingOut = true
        logoutEnd?.cancel()
        logoutEnd = Task {
            await doors.pause(Self.logout)
            if !Task.isCancelled { loggingOut = false }
        }
    }

    /// As Fleet quits, also before Sparkle replaces it: Sparkle waits until Fleet is gone, and the new Fleet opens the new
    /// launcher. A logout isn't held up for it, since the Mac quits the launcher, which also ends by itself without its Fleet.
    func quitNow() {
        task?.cancel()
        if !loggingOut { doors?.quitNow() }
    }

    private func settle() {
        guard let doors else { return }
        let before = task
        before?.cancel()
        task = Task {
            await before?.value
            guard !Task.isCancelled else { return }
            // One already running may be an old version's, left by a Fleet that crashed or was replaced by hand.
            await doors.quit()
            guard !Task.isCancelled else { return }
            guard isOn else { return state = .off }
            await keepOpen(doors)
        }
    }

    /// Opens it, and once more if it ends by itself.
    private func keepOpen(_ doors: LauncherDoors) async {
        var reopened = false
        state = .starting
        while !Task.isCancelled {
            while loggingOut || doors.another() {
                state = loggingOut ? .starting : .another
                await doors.pause(loggingOut ? Self.breath : Self.look)
                if Task.isCancelled { return }
            }
            let id = await doors.open()
            if Task.isCancelled { return }
            if let id {
                state = .on
                await doors.ended(id)
                if Task.isCancelled { return }
                // It quits by itself when another launcher took the lock first, which is no crash.
                if doors.another() { continue }
            }
            // The Mac's own quitting can reach the launcher before Fleet hears of the logout.
            state = .starting
            await doors.pause(Self.breath)
            if Task.isCancelled { return }
            if loggingOut { continue }
            if reopened { return state = .stopped }
            reopened = true
        }
    }

    #if DEBUG
    /// For drawing the row offscreen (Screenshots.swift). It opens and saves nothing.
    func draw(_ name: String?, _ state: LauncherState = .off) {
        self.name = name
        self.state = state
        isOn = state != .off
    }
    #endif
}

/// The app in Fleet.app's Helpers folder, and macOS's side of the switch.
@MainActor
struct LauncherApp {
    let url: URL
    let id: String
    let name: String

    /// Nil when there is none, or when this macOS is older than it needs.
    init?(in fleet: Bundle, system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) {
        let helpers = fleet.bundleURL.appendingPathComponent("Contents/Helpers")
        let found = (try? FileManager.default.contentsOfDirectory(at: helpers, includingPropertiesForKeys: nil)) ?? []
        guard let url = found.first(where: { $0.pathExtension == "app" }), let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
              Self.runs(minimum: bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String, on: system) else { return nil }
        (self.url, self.id, self.name) = (url, id, name)
    }

    nonisolated static func runs(minimum: String?, on system: OperatingSystemVersion) -> Bool {
        guard let minimum else { return false }
        return minimum.compare("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)", options: .numeric) != .orderedDescending
    }

    var doors: LauncherDoors {
        LauncherDoors(
            open: {
                let how = NSWorkspace.OpenConfiguration()
                how.activates = false
                how.addsToRecentItems = false
                how.createsNewApplicationInstance = true  // or macOS could answer with another copy of Fleet's
                do { return try await NSWorkspace.shared.openApplication(at: url, configuration: how).processIdentifier } catch {
                    NSLog("Fleet: %@ didn't open: %@", name, error.localizedDescription)
                    return nil
                }
            },
            ended: Self.ended,
            quit: { await Self.quit(running) },
            quitNow: { Self.quitNow(running) },
            another: {
                // An ad hoc build runs beside the others and takes no lock.
                guard InstanceLock.applies(adHoc: id.hasSuffix(".dev"), arguments: []) else { return false }
                if case .another = InstanceLock.take(patience: 0) { return true }
                return false
            },
            pause: { try? await Task.sleep(for: $0) })
    }

    /// Only the ones opened from this Fleet, since another copy of Fleet in another folder has a launcher of its own.
    private var running: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { Self.same($0.bundleURL, url) }
    }

    nonisolated static func same(_ one: URL?, _ other: URL) -> Bool {
        one?.resolvingSymlinksInPath().path == other.resolvingSymlinksInPath().path
    }

    nonisolated static func runs(_ id: pid_t) -> Bool { kill(id, 0) == 0 || errno == EPERM }

    static func ended(_ id: pid_t) async {
        let ends = AsyncStream<Void> { stream in
            let source = DispatchSource.makeProcessSource(identifier: id, eventMask: .exit, queue: .main)
            source.setEventHandler { stream.finish() }
            stream.onTermination = { _ in source.cancel() }
            source.activate()
            // It may have ended before anything watched it.
            if !runs(id) { stream.finish() }
        }
        for await _ in ends {}
    }

    // Both hold on to the apps themselves, since macOS can give an ended one's process ID to another app.

    private static func ask(_ apps: [NSRunningApplication], force: Bool = false) {
        for app in apps where !app.isTerminated { _ = force ? app.forceTerminate() : app.terminate() }
    }

    /// Asks, then forces one that is still there after 5 s.
    private static func quit(_ apps: [NSRunningApplication]) async {
        for force in [false, true] {
            ask(apps, force: force)
            for _ in 0..<50 where apps.contains(where: { !$0.isTerminated }) {
                // Not Task.sleep, which a second press of the switch would end at once, and force a launcher that is quitting.
                await withCheckedContinuation { done in DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { done.resume() } }
            }
        }
    }

    /// The same with Fleet's own quitting held up for it, so 2 s.
    private static func quitNow(_ apps: [NSRunningApplication]) {
        ask(apps)
        let end = Date(timeIntervalSinceNow: 2)
        // The run loop turns, since only it brings the news that an app ended.
        while apps.contains(where: { !$0.isTerminated }), Date() < end { RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05)) }
        ask(apps, force: true)
    }
}

/// The launcher's name, what it's doing, and its switch, above the Pipeline popover's footer.
struct LauncherRow: View {
    var body: some View {
        let launcher = LauncherSwitch.shared
        if let name = launcher.name {
            HStack(spacing: 8) {
                Text(name).lineLimit(1)
                Text(launcher.state.rawValue).foregroundStyle(launcher.state == .stopped ? AnyShapeStyle(Theme.amber) : AnyShapeStyle(.secondary)).lineLimit(1)
                Spacer(minLength: 4)
                if launcher.state == .stopped { Button("Reopen") { launcher.turn(on: true) }.controlSize(.small) }
                Toggle(name, isOn: Binding(get: { launcher.isOn }, set: { launcher.turn(on: $0) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.mini)
            }
            // A small button's height, so the row is as tall as the Update row and stays so when Reopen shows.
            .frame(minHeight: 20)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
#endif
