import AppKit
import LauncherCore

// Inside Fleet, it runs only while that Fleet does. Before the lock, which can wait 5 seconds.
let home = HomeApp.watch {
    log.notice("The Fleet this launcher is inside isn't running, so it quits")
    exit(0)
}

// One launcher at a time. This one keeps the lock until it ends.
var instance: InstanceLock?
if InstanceLock.applies(adHoc: AppID.isAdHoc, arguments: ProcessInfo.processInfo.arguments) {
    switch InstanceLock.take() {
    case .mine(let lock): instance = lock
    case .another(let id):
        log.notice("Another launcher runs\(id.map { " (process \($0))" } ?? "", privacy: .public), so this one quits")
        exit(0)
    case .unknown(let why): log.error("Nothing keeps a second launcher from running: \(why, privacy: .public)")
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
