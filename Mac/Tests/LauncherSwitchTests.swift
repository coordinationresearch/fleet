import AppKit
import XCTest
@testable import Quotas

/// The launcher's switch, with a made-up macOS behind it: what opens, what quits, and what the row says.
@MainActor
final class LauncherSwitchTests: XCTestCase {
    /// Each launcher it opens has the next process ID, and runs until a test ends it.
    @MainActor
    private final class Mac {
        var log: [String] = []
        var alive: Set<pid_t> = []
        var next: pid_t = 100
        var opens = true
        /// Every launcher ends as soon as it opens.
        var crashes = false
        var another = false
        var slowOpen: CheckedContinuation<Void, Never>?
        var holdsOpen = false
        var pauses: [Duration] = []
        var logout: CheckedContinuation<Void, Never>?

        var doors: LauncherDoors {
            LauncherDoors(
                open: {
                    if self.holdsOpen { await withCheckedContinuation { self.slowOpen = $0 } }
                    guard self.opens else { self.log.append("failed"); return nil }
                    self.next += 1
                    self.log.append("open")
                    if !self.crashes { self.alive.insert(self.next) }
                    return self.next
                },
                ended: { id in while self.alive.contains(id), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) } },
                quit: { self.quitAll("quit") },
                quitNow: { self.quitAll("quit now") },
                another: { self.another },
                pause: {
                    self.pauses.append($0)
                    if $0 == LauncherSwitch.logout { await withCheckedContinuation { self.logout = $0 } }
                    try? await Task.sleep(for: .milliseconds(2))
                })
        }

        private func quitAll(_ word: String) {
            guard !alive.isEmpty else { return }
            log.append(word)
            alive = []
        }

        /// A minute has passed since the logout began.
        func logoutPassed() {
            logout?.resume()
            logout = nil
        }
    }

    private let mac = Mac()
    private let launcher = LauncherSwitch()
    private var defaults: UserDefaults!
    private let suite = "launcher-switch-tests"

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        launcher.turn(on: false)
        await launcher.task?.value
        mac.logoutPassed()
        defaults.removePersistentDomain(forName: suite)
    }

    private func start(on: Bool) {
        if on { defaults.set(true, forKey: LauncherSwitch.key) }
        launcher.start(name: "Garden Launcher", doors: mac.doors, defaults: defaults)
    }

    private func settles(_ state: LauncherState, line: UInt = #line) async {
        for _ in 0..<1000 where launcher.state != state { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(launcher.state, state, line: line)
    }

    func testItIsOffUntilSomeoneTurnsItOn() async {
        start(on: false)
        await launcher.task?.value
        XCTAssertFalse(launcher.isOn)
        XCTAssertEqual(launcher.state, .off)
        XCTAssertEqual(mac.log, [])
    }

    func testOnOpensItAndTheNextFleetOpensItToo() async {
        start(on: false)
        launcher.turn(on: true)
        await settles(.on)
        XCTAssertEqual(mac.log, ["open"])
        XCTAssertTrue(defaults.bool(forKey: LauncherSwitch.key))
        launcher.turn(on: false)
        await settles(.off)
        XCTAssertEqual(mac.log, ["open", "quit"])
        XCTAssertFalse(defaults.bool(forKey: LauncherSwitch.key))
    }

    func testAStartWithTheSwitchOnOpensIt() async {
        start(on: true)
        await settles(.on)
        XCTAssertEqual(mac.log, ["open"])
    }

    func testOneLeftByAnEarlierFleetIsReplacedOrQuit() async {
        mac.alive = [7]
        start(on: true)
        await settles(.on)
        XCTAssertEqual(mac.log, ["quit", "open"])
        XCTAssertEqual(mac.alive.count, 1)
        launcher.turn(on: false)
        await settles(.off)
        XCTAssertEqual(mac.alive, [])
    }

    func testOneThatEndsIsOpenedOnceMoreThenStopped() async {
        start(on: true)
        await settles(.on)
        mac.alive = []
        for _ in 0..<1000 where mac.log.count < 2 || launcher.state != .on { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(mac.log, ["open", "open"])
        mac.alive = []
        await settles(.stopped)
        await launcher.task?.value
        XCTAssertEqual(mac.log, ["open", "open"])
        XCTAssertTrue(launcher.isOn, "the switch says what you picked")
    }

    func testACrashLoopEndsAfterTwoOpenings() async {
        mac.crashes = true
        start(on: true)
        await launcher.task?.value
        XCTAssertEqual(launcher.state, .stopped)
        XCTAssertEqual(mac.log, ["open", "open"])
        mac.crashes = false
        launcher.turn(on: true)
        await settles(.on)
        XCTAssertEqual(mac.log.count, 3, "Reopen tries again")
    }

    func testOneThatCannotOpenIsStoppedToo() async {
        mac.opens = false
        start(on: true)
        await launcher.task?.value
        XCTAssertEqual(launcher.state, .stopped)
        XCTAssertEqual(mac.log, ["failed", "failed"])
    }

    func testAnotherLauncherIsNamedAndThisOneOpensWhenItEnds() async {
        mac.another = true
        start(on: true)
        await settles(.another)
        XCTAssertEqual(mac.log, [])
        mac.another = false
        await settles(.on)
        XCTAssertEqual(mac.log, ["open"])
    }

    func testLosingTheLockIsNotACrash() async {
        start(on: true)
        await settles(.on)
        mac.another = true
        mac.alive = []
        await settles(.another)
        mac.another = false
        await settles(.on)
        mac.alive = []
        for _ in 0..<1000 where mac.log.count < 3 { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(mac.log.count, 3, "it still has its one reopening")
    }

    func testOffWhileItOpensLeavesNoneRunning() async {
        mac.holdsOpen = true
        start(on: true)
        for _ in 0..<1000 where mac.slowOpen == nil { try? await Task.sleep(for: .milliseconds(2)) }
        launcher.turn(on: false)
        launcher.turn(on: true)
        launcher.turn(on: false)
        mac.slowOpen?.resume()
        await launcher.task?.value
        XCTAssertEqual(launcher.state, .off)
        XCTAssertEqual(mac.log, ["open", "quit"])
        XCTAssertEqual(mac.alive, [])
    }

    func testFleetQuittingQuitsItAndOpensNoOther() async {
        start(on: true)
        await settles(.on)
        launcher.quitNow()
        await launcher.task?.value
        XCTAssertEqual(mac.log, ["open", "quit now"])
        XCTAssertTrue(defaults.bool(forKey: LauncherSwitch.key), "the next Fleet opens it")
    }

    // MARK: a logout

    /// Long enough for the switch to look many times.
    private func looks() async {
        let before = mac.pauses.count
        for _ in 0..<1000 where mac.pauses.count < before + 5 { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertGreaterThanOrEqual(mac.pauses.count, before + 5)
    }

    private func logOut() async {
        launcher.macLogsOut()
        for _ in 0..<1000 where mac.logout == nil { try? await Task.sleep(for: .milliseconds(2)) }
    }

    func testALogoutOpensNoneAndACancelledOneOpensItAgain() async {
        start(on: true)
        await settles(.on)
        await logOut()
        mac.alive = []
        await looks()
        XCTAssertEqual(mac.log, ["open"])
        mac.logoutPassed()
        await settles(.on)
        XCTAssertEqual(mac.log, ["open", "open"])
        // It has its one reopening still, since the Mac quit it.
        mac.alive = []
        for _ in 0..<1000 where mac.log.count < 3 { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(mac.log.count, 3)
    }

    func testALogoutOpensNoneWhenTheOtherLauncherEnds() async {
        mac.another = true
        start(on: true)
        await settles(.another)
        await logOut()
        mac.another = false
        await looks()
        XCTAssertEqual(mac.log, [])
        mac.logoutPassed()
        await settles(.on)
        XCTAssertEqual(mac.log, ["open"])
    }

    func testAPressDuringALogoutOpensNone() async {
        start(on: false)
        await logOut()
        launcher.turn(on: true)
        await looks()
        XCTAssertEqual(mac.log, [])
        mac.logoutPassed()
        await settles(.on)
    }

    func testALogoutIsNotHeldUpForIt() async {
        start(on: true)
        await settles(.on)
        await logOut()
        launcher.quitNow()
        await launcher.task?.value
        XCTAssertEqual(mac.log, ["open"], "the Mac quits it")
    }

    // MARK: the app inside Fleet

    func testAnotherFleetsLauncherIsNotThisOnes() {
        let here = URL(fileURLWithPath: "/Applications/Fleet.app/Contents/Helpers/Garden.app")
        XCTAssertTrue(LauncherApp.same(URL(fileURLWithPath: here.path, isDirectory: true), here))
        XCTAssertFalse(LauncherApp.same(URL(fileURLWithPath: "/tmp/try/Fleet.app/Contents/Helpers/Garden.app"), here))
        XCTAssertFalse(LauncherApp.same(nil, here))
    }

    func testNoRowBelowTheMacOSItNeeds() {
        func runs(_ major: Int, _ minor: Int = 0) -> Bool {
            LauncherApp.runs(minimum: "26.0", on: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0))
        }
        XCTAssertFalse(runs(15, 7))
        XCTAssertTrue(runs(26))
        XCTAssertTrue(runs(27, 3))
        XCTAssertFalse(LauncherApp.runs(minimum: nil, on: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)))
    }

    /// This build's own: the launcher is in Helpers under its own ID, and below macOS 26 it counts as absent.
    func testTheLauncherIsInsideFleet() throws {
        let old = OperatingSystemVersion(majorVersion: 15, minorVersion: 6, patchVersion: 0)
        let new = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
        XCTAssertNil(LauncherApp(in: .main, system: old))
        let app = try XCTUnwrap(LauncherApp(in: .main, system: new))
        XCTAssertEqual(app.id, "org.coordinationresearch.fleet.launcher.dev")
        XCTAssertFalse(app.name.isEmpty)
        XCTAssertEqual(Bundle(url: app.url)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, Updates.version)
    }

    // MARK: real processes

    private func sleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        return process
    }

    func testItHearsAProcessEnd() async throws {
        let process = try sleeper()
        let id = process.processIdentifier
        XCTAssertTrue(LauncherApp.runs(id))
        Task { try? await Task.sleep(for: .milliseconds(100)); process.terminate() }
        await LauncherApp.ended(id)
        process.waitUntilExit()
        XCTAssertFalse(LauncherApp.runs(id))
        await LauncherApp.ended(id)  // one already gone returns at once
    }

    func testAPressEndsTheWaitForAProcess() async throws {
        let process = try sleeper()
        let waiting = Task { await LauncherApp.ended(process.processIdentifier) }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        await waiting.value
        XCTAssertTrue(process.isRunning)
        process.terminate()
    }
}
