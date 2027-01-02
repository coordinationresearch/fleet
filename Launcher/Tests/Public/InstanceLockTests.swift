import Foundation
import Synchronization
import Testing
@testable import LauncherCore

@Suite struct InstanceLockTests {
    private let path = FileManager.default.temporaryDirectory.appendingPathComponent("lock-\(UUID().uuidString)/launcher.lock").path

    private func take() -> InstanceLock.Taken { InstanceLock.take(at: path, patience: 0) }

    @Test func aSecondLauncherIsToldWhoHasTheFirst() throws {
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        var first: InstanceLock?
        guard case .mine(let lock) = take() else { Issue.record("the first didn't get it"); return }
        first = lock
        withExtendedLifetime(first) {
            guard case .another(let id) = take() else { Issue.record("two have it"); return }
            #expect(id == getpid())
        }
    }

    @Test func itsOwnEndLetsTheNextOneRun() {
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        for _ in 0..<2 {
            guard case .mine = take() else { Issue.record("the last one still has it"); return }
        }
    }

    /// An update starts the new launcher while the old one is still quitting.
    @Test func itWaitsForOneThatIsQuitting() async {
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let old = Mutex<InstanceLock?>(nil)
        do {
            guard case .mine(let lock) = take() else { Issue.record("the first didn't get it"); return }
            old.withLock { $0 = lock }
        }
        guard case .another = take() else { Issue.record("two have it"); return }
        let path = path
        async let next = Task.detached { InstanceLock.take(at: path, patience: 20) }.value
        try? await Task.sleep(for: .milliseconds(300))
        old.withLock { $0 = nil }
        guard case .mine = await next else { Issue.record("it gave up"); return }
    }

    @Test func aFolderThatCantBeWrittenStopsNobody() {
        guard case .unknown = InstanceLock.take(at: "/dev/null/launcher.lock", patience: 0) else { Issue.record("it answered"); return }
    }

    /// It writes its process ID in the file, so a link there must not lead it to another one.
    @Test func aLinkInItsPlaceIsLeftAlone() throws {
        let folder = (path as NSString).deletingLastPathComponent, other = folder + "/notes.txt"
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try "keep me".write(toFile: other, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: other)
        guard case .unknown = take() else { Issue.record("it followed the link"); return }
        #expect(try String(contentsOfFile: other, encoding: .utf8) == "keep me")
    }

    @Test func onlyAnInstalledLauncherThatRunsNeedsIt() {
        #expect(InstanceLock.applies(adHoc: false, arguments: ["/Applications/Launcher"]))
        #expect(!InstanceLock.applies(adHoc: true, arguments: ["/build/Launcher"]))
        #expect(!InstanceLock.applies(adHoc: false, arguments: ["/Applications/Launcher", "--snapshot", "/tmp/out"]))
        #expect(!InstanceLock.applies(adHoc: false, arguments: ["/Applications/Launcher", "--show-card", "/tmp/card.json"]))
        #expect(InstanceLock.applies(adHoc: false, arguments: ["/Applications/Launcher", "--show", "--query", "tidy up"]))
        #expect(InstanceLock.applies(adHoc: false, arguments: ["/Applications/Launcher", "--dry-run"]))
        #expect(InstanceLock.applies(adHoc: false, arguments: ["/Applications/Launcher", "--show-nothing-known"]))
    }
}
