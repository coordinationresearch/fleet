import Foundation
import Testing
@testable import LauncherCore

@MainActor @Suite struct HomeAppTests {
    private let inside = URL(fileURLWithPath: "/Applications/Garden.app/Contents/Helpers/Garden Launcher.app")
    @MainActor private final class Told { var times = 0 }
    private let told = Told()

    private func watch(_ bundle: URL, _ arguments: [String] = [], process: pid_t?) -> (any DispatchSourceProcess)? {
        HomeApp.watch(bundle: bundle, arguments: ["launcher"] + arguments, process: { app in
            #expect(app.path == "/Applications/Garden.app")
            return process
        }, gone: { [told] in told.times += 1 })
    }

    private func sleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        return process
    }

    @Test func itQuitsAtOnceWhenItsFleetIsNotRunning() {
        #expect(watch(inside, process: nil) == nil)
        #expect(told.times == 1)
    }

    @Test func itQuitsWhenItsFleetEnds() async throws {
        let fleet = try sleeper()
        let watching = watch(inside, process: fleet.processIdentifier)
        try await Task.sleep(for: .milliseconds(100))
        #expect(watching != nil)
        #expect(told.times == 0)
        // Not a quit it could hear about: the same as a crash.
        kill(fleet.processIdentifier, SIGKILL)
        for _ in 0..<500 where told.times == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(told.times == 1)
    }

    @Test func itQuitsWhenItsFleetEndedJustBeforeTheWatch() throws {
        let fleet = try sleeper()
        fleet.terminate()
        fleet.waitUntilExit()
        #expect(watch(inside, process: fleet.processIdentifier) == nil)
        #expect(told.times == 1)
    }

    @Test func drawingAndCheckingNeedNoFleet() {
        for option in ["--snapshot", "--show-card"] { #expect(watch(inside, [option, "/tmp/garden"], process: nil) == nil) }
        #expect(told.times == 0)
    }

    @Test func aLauncherByItselfNeedsNoFleet() {
        for path in ["/Applications/Garden Launcher.app", "/Garden/Helpers/Garden Launcher.app", "/Garden/Contents/Helpers/Garden Launcher.app"] {
            #expect(watch(URL(fileURLWithPath: path), process: nil) == nil)
        }
        #expect(told.times == 0)
    }

    @Test func anAppThatDoesNotRunHasNoProcess() {
        #expect(HomeApp.process(of: URL(fileURLWithPath: "/Applications/Garden.app")) == nil)
    }
}
