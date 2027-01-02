import AppKit
import LauncherCore

/// Finds screenshots taken in the last few minutes, so the panel can attach
/// them, and remembers what was on screen when, to name the app each shows.
final class ScreenshotFinder {
    private var history = FrontmostHistory()
    private var windows = WindowHistory()
    private var observer: Any?
    private var running: NSKeyValueObservation?
    private var watching: Task<Void, Never>?
    nonisolated private static let tool = "com.apple.screencaptureui"

    init() {
        if let front = NSWorkspace.shared.frontmostApplication { record(front) }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.record(app) }
        }
        // macOS starts the screenshot tool as the shortcut is pressed, before the drag, and it stays a while after.
        running = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { [weak self] _, change in
            guard change.newValue?.contains(where: { $0.bundleIdentifier == Self.tool }) == true else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.watchWindows() } }
        }
    }

    /// Reads the window list now and every second while the screenshot tool runs, up to 2 minutes, so a second
    /// screenshot in a row has its own reading. A reading takes milliseconds and needs no Screen Recording grant.
    private func watchWindows() {
        watching?.cancel()
        watching = Task { [weak self] in
            for _ in 0..<120 {
                guard let self, !Task.isCancelled else { return }
                self.windows.record(Self.onScreen(), at: Date())
                try? await Task.sleep(for: .seconds(1))
                if NSRunningApplication.runningApplications(withBundleIdentifier: Self.tool).isEmpty { return }
            }
        }
    }

    private static func onScreen() -> [ScreenWindow] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var apps: [pid_t: ScreenshotApp?] = [:]
        return list.compactMap { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let frame = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: frame) else { return nil }
            // The window server's own windows have no bundle id.
            let app = apps[pid] ?? NSRunningApplication(processIdentifier: pid).flatMap { app in
                app.bundleIdentifier.map { ScreenshotApp(name: app.localizedName ?? $0, bundleId: $0) }
            }
            apps[pid] = app
            return app.map { ScreenWindow(app: $0, bounds: bounds, layer: window[kCGWindowLayer as String] as? Int ?? 0) }
        }
    }

    private func record(_ app: NSRunningApplication) {
        guard let name = app.localizedName else { return }
        history.record(ScreenshotApp(name: name, bundleId: app.bundleIdentifier), at: Date())
    }

    /// Recent screenshots not in `skipping`, each copied into the launcher's
    /// attachments folder, with its original name and the app it shows.
    func recent(skipping: Set<String>) async -> [(file: URL, name: String, app: ScreenshotApp?)] {
        let history = history, windows = windows
        return await Task.detached(priority: .userInitiated) {
            var kept: [(file: URL, shot: Screenshot)] = []
            // The filer can move a screenshot between the scan and the copy, at
            // most twice, so a copy that fails looks for it again.
            for _ in 0..<3 {
                let found = RecentScreenshots.pick(Self.candidates(), now: Date(), skipping: skipping)
                let missing = found.filter { shot in !kept.contains { $0.shot.name == shot.name } }
                let copied = missing.compactMap { shot in Attachments.keep(file: shot.url).map { (file: $0, shot: shot) } }
                kept += copied
                if copied.count == missing.count { break }
            }
            return kept.sorted { $0.shot.created < $1.shot.created }.map { file, shot in
                let taken = ScreenshotTime.taken(name: shot.name, created: shot.created)
                let shown = ScreenshotRect.read(file).flatMap { windows.app(in: $0, at: taken, whole: ScreenshotRect.isWindow(file)) }
                let front = history.app(at: taken)
                log.notice("Screenshot shows \(shown?.name ?? "no known window", privacy: .public); \(front?.name ?? "nothing", privacy: .public) was in front")
                return (file, shot.name, shown ?? front)
            }
        }.value
    }

    /// Screenshots in the filer's recent folder, on the Desktop, in the save folder or filed in its archive, and
    /// every image in the screenshot tool's temporary folders, where a screenshot
    /// stays if its thumbnail is dragged out. macOS refuses the temporary folders
    /// (EPERM) to an app without Full Disk Access, and the Desktop until the user
    /// allows it at the first opening.
    nonisolated private static func candidates() -> [Screenshot] {
        let now = Date(), cutoff = now.addingTimeInterval(-RecentScreenshots.window)
        var found = folders().screenshots(since: cutoff, now: now)
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "TemporaryItems")
        let folders: [URL]
        do {
            folders = try FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: [.contentModificationDateKey],
                                                                  options: .skipsHiddenFiles)
        } catch {
            log.notice("Can't read screenshots under their thumbnails without Full Disk Access: \(error.localizedDescription, privacy: .public)")
            folders = []
        }
        for folder in folders where folder.lastPathComponent.hasPrefix("NSIRD_screencaptureui_") {
            // Hundreds of these folders pile up; only a recent one can hold a recent screenshot.
            guard let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  modified >= cutoff else { continue }
            found += ScreenshotFolders.images(in: folder)
        }
        return found
    }

    nonisolated private static var recentFolder: URL? {
        let recent = URL.picturesDirectory.appending(path: "Recent Screenshots", directoryHint: .isDirectory)
        return (try? recent.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true ? recent : nil
    }

    /// Where screenshots go, and how their names start. macOS 27 saves to `location-screenshot`, which can
    /// be `recentFolder`, and ignores `location`, which can still name the filer's archive.
    nonisolated private static func folders() -> ScreenshotFolders {
        let settings = UserDefaults(suiteName: "com.apple.screencapture")
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Desktop")
        func folder(_ key: String) -> URL? {
            settings?.string(forKey: key).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        }
        return ScreenshotFolders(saved: folder("location") ?? desktop, desktop: desktop, recent: recentFolder,
                                 chosen: folder("location-screenshot"),
                                 prefix: settings?.string(forKey: "name") ?? "Screenshot")
    }
}
