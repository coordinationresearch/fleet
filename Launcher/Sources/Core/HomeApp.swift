import AppKit

/// The Fleet this launcher is inside. Fleet opens it and quits it, so it runs only while that Fleet does: one that
/// crashed quits nothing, and one that quit while macOS was still opening the launcher never saw it.
public enum HomeApp {
    /// Calls `gone` once that Fleet isn't running: at once, or when it ends. Hold on to what this returns. A copy that
    /// isn't in an app's Helpers folder, or that only draws or checks something, runs by itself.
    public static func watch(bundle: URL = Bundle.main.bundleURL, arguments: [String] = ProcessInfo.processInfo.arguments,
                             process: (URL) -> pid_t? = { HomeApp.process(of: $0) }, gone: @escaping @MainActor @Sendable () -> Void) -> (any DispatchSourceProcess)? {
        guard InstanceLock.applies(adHoc: false, arguments: arguments), let app = app(around: bundle) else { return nil }
        guard let id = process(app) else { gone(); return nil }
        let end = DispatchSource.makeProcessSource(identifier: id, eventMask: .exit, queue: .main)
        end.setEventHandler { MainActor.assumeIsolated { gone() } }
        end.activate()
        // It may have ended before anything watched it.
        guard kill(id, 0) == 0 || errno == EPERM else {
            end.cancel()
            gone()
            return nil
        }
        return end
    }

    /// The app whose Contents/Helpers folder holds this one.
    static func app(around bundle: URL) -> URL? {
        let helpers = bundle.deletingLastPathComponent(), contents = helpers.deletingLastPathComponent(), app = contents.deletingLastPathComponent()
        return helpers.lastPathComponent == "Helpers" && contents.lastPathComponent == "Contents" && app.pathExtension == "app" ? app : nil
    }

    /// By its path, since a Fleet in another folder isn't the one that quits this launcher.
    public static func process(of app: URL) -> pid_t? {
        let path = app.resolvingSymlinksInPath().path
        return NSWorkspace.shared.runningApplications.first { !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath().path == path }?.processIdentifier
    }
}
