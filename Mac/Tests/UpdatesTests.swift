import Sparkle
import XCTest
@testable import Quotas

/// When Fleet looks for updates at all, and what the row in each popover says as Sparkle reports.
final class UpdatesTests: XCTestCase {
    private let release: [String: Any] = ["SUPublicEDKey": "a public key"]
    private let seven = ReadyVersion(version: "0.7.0", build: "6")
    private let eight = ReadyVersion(version: "0.8.0", build: "7")

    private func starts(_ info: [String: Any]? = nil, _ arguments: [String] = ["Fleet"], _ environment: [String: String] = [:],
                        debug: Bool = false) -> Bool {
        Updates.starts(info: info ?? release, arguments: arguments, environment: environment, debug: debug)
    }

    func testOnlyADownloadedReleaseChecks() {
        XCTAssertTrue(starts())
        XCTAssertFalse(starts([:]), "a build from source has no key")
        XCTAssertFalse(starts(["SUPublicEDKey": ""]))
        XCTAssertFalse(starts(debug: true))
    }

    func testDrawingPicturesAndTestRunsNeverCheck() {
        XCTAssertFalse(starts(nil, ["Fleet", "--screenshots", "/tmp/x"]))
        XCTAssertFalse(starts(nil, ["Fleet", "--snapshot-updates", "/tmp/x"]))
        XCTAssertFalse(starts(nil, ["Fleet"], ["XCTestConfigurationFilePath": "/tmp/x"]))
        XCTAssertTrue(starts(nil, ["Fleet", "-pipelineRange", "10080"]))
    }

    /// This app's own Info.plist: it's a build from source, so it holds no key and no feed.
    func testThisBuildHasNoKey() {
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey"))
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "SUFeedURL"))
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "SUAllowsAutomaticUpdates") as? Bool, false)
        XCTAssertFalse(Updates.version.isEmpty)
    }

    private func words(_ events: UpdateRowState.Event..., from ready: ReadyVersion? = nil) -> String? {
        UpdateRowState.words(events.reduce(ready) { UpdateRowState.after($1, $0) })
    }

    func testAFoundVersionShowsTheRow() {
        XCTAssertNil(words())
        XCTAssertEqual(words(.found(seven)), "Fleet 0.7.0 is ready")
    }

    func testClosingTheWindowKeepsTheRow() {
        XCTAssertEqual(words(.found(seven), .later), "Fleet 0.7.0 is ready")
    }

    func testASkippedVersionGoesAndTheNextOneComesBack() {
        XCTAssertNil(words(.found(seven), .skipped))
        // Sparkle finds nothing new while the skipped version is the newest.
        XCTAssertNil(words(.found(seven), .skipped, .none))
        XCTAssertEqual(words(.found(seven), .skipped, .found(eight)), "Fleet 0.8.0 is ready")
    }

    func testANewerVersionReplacesTheOneInTheRow() {
        XCTAssertEqual(words(.found(seven), .found(eight)), "Fleet 0.8.0 is ready")
        XCTAssertEqual(words(.found(seven), .later, .found(eight)), "Fleet 0.8.0 is ready")
    }

    func testAWithdrawnVersionTakesTheRowAway() {
        XCTAssertNil(words(.found(seven), .none))
    }

    func testAFailedCheckChangesNothing() {
        XCTAssertNil(words(.failed))
        XCTAssertEqual(words(.found(seven), .failed), "Fleet 0.7.0 is ready")
    }

    func testARelaunchKeepsTheRowUntilThatVersionRuns() {
        XCTAssertEqual(UpdateRowState.restored(seven, build: "5", checks: true), seven)
        XCTAssertNil(UpdateRowState.restored(seven, build: "6", checks: true), "this copy is the new version")
        XCTAssertNil(UpdateRowState.restored(seven, build: "10", checks: true), "10 is newer than 6")
        XCTAssertNil(UpdateRowState.restored(seven, build: "5", checks: false), "checks were turned off")
        XCTAssertNil(UpdateRowState.restored(nil, build: "5", checks: true))
    }

    private final class Checker: NSObject { @objc dynamic var can = false }

    @MainActor func testAPressDuringACheckWaitsForItAndActsOnce() async throws {
        let checker = Checker()
        var acts = 0
        XCTAssertNotNil(Updates.once(checker, \.can) { acts += 1 }, "dropped at once, so it never acts")
        var press = Updates.once(checker, \.can) { acts += 1 }
        press = Updates.once(checker, \.can) { acts += 1 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(acts, 0)
        // Ready for an instant, as Sparkle is when a check ends and it plans the next one.
        for can in [true, false] { checker.can = can }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(acts, 0)
        for can in [true, false, true] { checker.can = can }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(acts, 1)
        press = Updates.once(checker, \.can) { acts += 1 }
        XCTAssertNil(press)
        XCTAssertEqual(acts, 2, "with no check under way it acts at once")
    }

    func testTheVersionOpensItsOwnNotes() {
        XCTAssertEqual(Updates.notes.absoluteString, "https://fleet.coordination.inc/notes#\(Updates.version)")
    }

    private func notFound(_ reason: SPUNoUpdateFoundReason) -> NSError {
        let theirs = NSError(domain: SUSparkleErrorDomain, code: 1001, userInfo: [
            NSLocalizedDescriptionKey: "Sparkle's title", NSLocalizedRecoverySuggestionErrorKey: "Sparkle's words",
            SPUNoUpdateFoundReasonKey: NSNumber(value: reason.rawValue)])
        return UpdateNotFound.reworded(theirs, version: "0.6.0")
    }

    func testNothingToInstallNeverSaysUpToDate() {
        for reason in [SPUNoUpdateFoundReason.unknown, .onLatestVersion, .onNewerThanLatestVersion] {
            let error = notFound(reason)
            XCTAssertEqual(error.localizedDescription, "No newer version is offered right now")
            XCTAssertEqual(error.localizedRecoverySuggestion, "You can keep using Fleet 0.6.0.")
            XCTAssertEqual((error.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)?.int32Value, reason.rawValue)
        }
        XCTAssertEqual(notFound(.systemIsTooOld).localizedDescription, "Sparkle's title")
    }
}
