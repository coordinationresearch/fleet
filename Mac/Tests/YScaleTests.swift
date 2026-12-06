import XCTest
@testable import Quotas

final class YScaleTests: XCTestCase {
    func testTopsOutJustAboveThePeak() {
        XCTAssertEqual(YScale(peak: 52).ticks, [0, 20, 40, 60])
        XCTAssertEqual(YScale(peak: 34).ticks, [0, 10, 20, 30, 40])
        XCTAssertEqual(YScale(peak: 100).ticks, [0, 25, 50, 75, 100])
        XCTAssertEqual(YScale(peak: 0).ticks, [0, 1, 2, 3, 4])
    }

    func testCountsStayWhole() {
        XCTAssertEqual(YScale(peak: 10).ticks, [0, 5, 10])
        let dollars = YScale(peak: 0.55, floor: 0.01, whole: false)
        XCTAssertEqual(dollars.ticks.count, 4)
        XCTAssertEqual(dollars.top, 0.6, accuracy: 1e-9)
    }

    func testEveryScaleHasThreeToFiveLines() {
        for peak in stride(from: 1.0, through: 2000, by: 7) {
            let y = YScale(peak: peak)
            XCTAssert((3...5).contains(y.ticks.count), "\(peak): \(y.ticks)")
            XCTAssertGreaterThanOrEqual(y.top, peak)
        }
    }

    /// 2026-11-25: 79 headless forks in 2 minutes against about 10 agents the rest of the 2 hours.
    func testABurstIsCutAndLabelled() {
        var totals = Array(repeating: 10.0, count: 120)
        totals[60] = 80; totals[61] = 150; totals[62] = 70
        let clip = StackClip(totals: totals)
        XCTAssertTrue(clip.clipped)
        XCTAssertLessThan(clip.top, 30)
        XCTAssertEqual(clip.labels(totals), [61])
        let cut = clip.cut([5, 140, 5])
        XCTAssertEqual(cut.reduce(0, +), clip.top, accuracy: 1e-9)
        XCTAssertEqual(cut[0], 5)
        XCTAssertEqual(cut[2], 0)
    }

    func testSteadyRunsAreNotCut() {
        let totals = (0..<120).map { Double(5 + $0 % 12) }
        let clip = StackClip(totals: totals)
        XCTAssertFalse(clip.clipped)
        XCTAssertGreaterThanOrEqual(clip.top, 16)
        XCTAssertEqual(clip.labels(totals), [])
        XCTAssertEqual(clip.cut([3, 4, 2]), [3, 4, 2])
    }
}
