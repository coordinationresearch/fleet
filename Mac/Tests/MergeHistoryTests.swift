import XCTest
@testable import Quotas

final class MergeHistoryTests: XCTestCase {
    func testSevenDaysAddUpTheChartsHours() throws {
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_767_268_800))
        let now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 7, to: start)).addingTimeInterval(300)
        var counts = Array(repeating: 0, count: 8 * 24)
        (counts[0], counts[1], counts[168]) = (9, 2, 3)
        let h = MergeHistory(start: start.timeIntervalSince1970, days: 8, repos: ["Juniper": counts], missing: [])
        XCTAssertEqual(h.total("Juniper", last: 7, now: now), 5, "its oldest hour and the one in progress, not seven calendar days' 3")
        XCTAssertEqual(h.total("Juniper", last: 30, now: now), 14)
    }

    func testNamesTheBusiestThreeAndAddsUpTheRest() {
        let shown = MergeHistory.topThree([
            "Juniper": [5, 5], "Lantern": [3, 4], "Orchard": [1, 0], "Skiff": [0, 2], "Snap": [0, 1], "Quiet": [0, 0],
        ])
        XCTAssertEqual(shown.map(\.name), ["Juniper", "Lantern", "Skiff", "Other"])
        XCTAssertEqual(shown.last?.counts, [1, 1])
    }

    func testOtherWithoutNamesStaysOther() {
        let shown = MergeHistory.topThree(["Juniper": [2], "Orchard": [1], "Other": [9]])
        XCTAssertEqual(shown.map(\.name), ["Juniper", "Orchard", "Other"])
        XCTAssertEqual(shown.last?.counts, [9])
    }

    func testNoOtherWhenNothingIsLeft() {
        XCTAssertEqual(MergeHistory.topThree(["Juniper": [2], "Lantern": [2]]).map(\.name), ["Juniper", "Lantern"])
    }

    func testDecodesAHistoryWithoutProjects() throws {
        let h = try JSONDecoder().decode(MergeHistory.self, from: Data(#"{"start":0,"days":1,"repos":{"Other":[1]},"missing":[]}"#.utf8))
        XCTAssertNil(h.projects)
    }
}
