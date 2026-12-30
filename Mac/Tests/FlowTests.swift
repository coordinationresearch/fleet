import XCTest
@testable import Quotas

final class FlowTests: XCTestCase {
    func testDurationsPickTheirUnit() {
        XCTAssertEqual(FlowReading.duration(0.5), "30s")
        XCTAssertEqual(FlowReading.duration(20.8), "21m")
        XCTAssertEqual(FlowReading.duration(228), "3.8h")
        XCTAssertEqual(FlowReading.duration(60 * 30), "30h")
        XCTAssertEqual(FlowReading.duration(60 * 24 * 4.3), "4.3d")
        XCTAssertEqual(FlowReading.duration(60), "1h")
        XCTAssertEqual(FlowReading.duration(2880), "2d")
    }

    func testStatsFollowTheRange() throws {
        let json = """
        {"days": 90, "columns": ["landed", "waiting", "building", "landing", "total", "lead"], "missing": [],
         "repos": {"Lantern": [[100, null, 1, 1, null, 2], [200, null, 2, 2, null, 4], [300, null, 3, 6, null, 9]],
                   "Orchard": [[250, null, null, 3, null, null]], "Other": [[260, null, null, 3, null, null]]}}
        """
        var f = try JSONDecoder().decode(FlowReading.self, from: Data(json.utf8))
        XCTAssertEqual(f.shown(order: ["Juniper", "Orchard"]), ["Orchard", "Lantern", "Other"], "the rest by how many changes")
        f.repos["Other"] = nil
        XCTAssertEqual(f.stats("lead", repo: "Lantern", from: 0), .init(median: 4, p90: 9, n: 3))
        XCTAssertEqual(f.stats("lead", repo: "Lantern", from: 150)?.n, 2)
        // Every repo together, and a stage a change lacks leaves it out.
        XCTAssertEqual(f.stats("landing", from: 150), .init(median: 3, p90: 6, n: 3))
        XCTAssertEqual(f.stats("lead", from: 150)?.n, 2)
        XCTAssertEqual(f.binned("lead", repo: "Lantern", from: 0, to: 400, count: 4), [0, 2, 4, 9])
        XCTAssertEqual(f.binned("lead", repo: "Lantern", from: 0, to: 400, count: 1, least: 3), [4])
        XCTAssertEqual(f.binned("lead", repo: "Lantern", from: 0, to: 400, count: 2, least: 2), [0, 9])
    }

    func testTrendLooksBackOneWindowFromEachPoint() throws {
        let json = """
        {"missing": [], "repos": {"Lantern": [[100, null, null, 1, null, null], [200, null, null, 2, null, null],
                                            [300, null, null, 6, null, null]],
                                  "Orchard": [[250, null, null, 3, null, null]]}}
        """
        let f = try JSONDecoder().decode(FlowReading.self, from: Data(json.utf8))
        let t = f.trend("landing", from: 100, to: 300, window: 100, count: 3, least: 1)
        XCTAssertEqual(t.map(\.at), [100, 200, 300])
        // Each point counts every repo's changes from `window` before it through it, and the last point is `to`.
        XCTAssertEqual(t.map { $0.stats?.n }, [1, 2, 3])
        XCTAssertEqual(t.last?.stats, .init(median: 3, p90: 6, n: 3))
        // Too few changes in a window leaves a gap.
        XCTAssertNil(f.trend("landing", from: 100, to: 300, window: 100, count: 3, least: 2)[0].stats)
    }

    func testTrendLeavesOutAWindowFarThinnerThanUsual() {
        let busy = (0..<600).map { [Double?(200 + Double($0) / 2), nil, nil, 3, nil, nil] }
        let thin = (0..<6).map { [Double?(50 + Double($0)), nil, nil, 5000, nil, nil] }
        let f = FlowReading(repos: ["Lantern": thin + busy], missing: [])
        let t = f.trend("landing", from: 100, to: 500, window: 100, count: 5)
        XCTAssertEqual(t.map { $0.stats?.median }, [nil, nil, 3, 3, 3], "6 changes where 200 is usual")
        XCTAssertTrue(f.trend("landing", from: 100, to: 500, window: 100, count: 0).isEmpty)
    }

    func testAScaleFitsItsLineWithRoundLabels() {
        let week = FlowReading.fitted([13.6, 37, 422])
        XCTAssertEqual(week.ticks.map(FlowReading.duration), ["12m", "40m", "2h", "8h"])
        XCTAssertEqual(FlowReading.fitted([3.9, 72]).ticks.last, 60, "the peak has a label near it")
        XCTAssertTrue(week.range.lowerBound > 10 && week.range.upperBound < 540, "no room wasted on zero")
        let steady = FlowReading.fitted([3, 3.1])
        XCTAssertGreaterThan(steady.range.upperBound / steady.range.lowerBound, 2, "a steady stretch isn't blown up")
        for low in stride(from: -3.0, through: 12, by: 0.1) {
            for factor in [1, 1.5, 3, 40] {
                let s = FlowReading.fitted([exp(low), exp(low) * factor])
                XCTAssertTrue((1...4).contains(s.ticks.count), "\(exp(low)) x\(factor) has \(s.ticks)")
                XCTAssertEqual(Set(s.ticks.map(FlowReading.duration)).count, s.ticks.count, "no label twice")
            }
        }
        XCTAssertFalse(FlowReading.fitted([]).ticks.isEmpty)
        XCTAssertEqual(FlowReading.ratio(0, 0), 1, "two zeros are the usual, not far slower")
        XCTAssertEqual(FlowReading.ratio(6, 3), 2)
        XCTAssertEqual(FlowReading.fitted([800 * 1440]).ticks.count, 1, "past the round times")
        XCTAssertTrue(FlowReading.fitted([0, 0.05]).range.contains(FlowReading.floor), "a quicker time is drawn at the floor")
    }

    func testATrendMostlyWithoutPointsIsSparse() {
        let s = FlowReading.Stats(median: 1, p90: 2, n: 5)
        XCTAssertTrue(FlowReading.sparse([(0, nil), (1, nil), (2, s)]))
        XCTAssertFalse(FlowReading.sparse([(0, nil), (1, s)]))
    }

    func testRowsReadWithAndWithoutTheReviewingColumn() throws {
        // Six-column rows come from flow.py before Reviewing; a seven-column row may still have no label (null).
        let json = """
        {"days": 90, "columns": ["landed", "waiting", "building", "landing", "total", "lead", "reviewing"], "missing": [],
         "repos": {"Lantern": [[100, null, 1, 5, null, 6]],
                   "Juniper": [[200, null, 2, 10, null, 40, 28], [300, null, 4, 20, null, 30, null]]}}
        """
        let f = try JSONDecoder().decode(FlowReading.self, from: Data(json.utf8))
        XCTAssertEqual(FlowReading.values(f.changes(from: 0), "reviewing"), [28])
        XCTAssertEqual(f.stats("reviewing", repo: "Lantern", from: 0), nil)
        XCTAssertEqual(f.stats("reviewing", repo: "Juniper", from: 0), .init(median: 28, p90: 28, n: 1))
        // Every older stage reads where it was, in old and new rows alike.
        XCTAssertEqual(f.stats("landing", from: 0)?.n, 3)
        XCTAssertEqual(f.stats("lead", repo: "Juniper", from: 0), .init(median: 40, p90: 40, n: 2))
        XCTAssertEqual(f.stats("lead", repo: "Lantern", from: 0)?.median, 6)
        XCTAssertEqual(FlowReading.stages.map(\.0), ["waiting", "building", "reviewing", "landing", "total"])
    }

    func testARepoRowForEachRepoThatLandedWithASlowOneFirst() throws {
        let json = """
        {"missing": [], "slow": [{"repo": "Skiff", "now": 12, "usual": 2, "n": 6}],
         "repos": {"Lantern": [[100000, null, null, 1, null, 7], [190000, null, null, 3, null, 9], [191000, null, null, 4, null, 9]],
                   "Skiff": [[195000, null, null, 12, null, 20]], "Orchard": [[10, null, null, 5, null, 5]]}}
        """
        let f = try JSONDecoder().decode(FlowReading.self, from: Data(json.utf8))
        XCTAssertEqual(f.rows("landing", from: 50_000, now: 200_000), [
            .init(repo: "Skiff", day: 12, median: 12, p90: 12, changes: 1, usual: 2),
            .init(repo: "Lantern", day: 4, median: 3, p90: 4, changes: 3, usual: nil),
        ])
        XCTAssertNil(f.rows("lead", from: 50_000, now: 200_000).first { $0.repo == "Skiff" }?.usual, "slow is landing's")
        XCTAssertEqual(PipelineView.slowRepos(f.slow!), "Skiff lands in 12m, usually 2m")
        XCTAssertEqual(PipelineView.slowRepos(f.slow! + f.slow!), "Skiff lands in 12m, usually 2m, 1 more slow")
        XCTAssertNil(PipelineView.slowRepos([]))
        XCTAssertEqual(FlowPanel.slowLine(f.slow! + [.init(repo: "Lantern", now: 41, usual: 17, n: 8)]),
                       "Skiff 12m, usually 2m · Lantern 41m, usually 17m")
        XCTAssertNil(FlowPanel.slowLine([]))
    }

    /// Landing looks back from its reading while readings come, and from now once they've stopped or before the first.
    func testRangesEndAtAFreshReading() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(FlowReading.end(read: now - 600, now: now), now - 600)
        XCTAssertEqual(FlowReading.end(read: now - 1800, now: now), now)
        XCTAssertEqual(FlowReading.end(read: now + 5, now: now), now)
        XCTAssertEqual(FlowReading.end(read: nil, now: now), now)
    }
}
