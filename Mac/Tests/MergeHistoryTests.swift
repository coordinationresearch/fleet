import XCTest
@testable import Quotas

final class MergeHistoryTests: XCTestCase {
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
