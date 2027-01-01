import XCTest
@testable import Quotas

/// The Pipeline's projects from projects.json (PipelineProjects), and the merge bars they draw, over invented projects
/// (Fixtures/pipeline-projects.json).
final class PipelineProjectsTests: XCTestCase {
    private func fixture() throws -> [PipelineProject] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "pipeline-projects", withExtension: "json"))
        return PipelineProjects.parse(try Data(contentsOf: url))
    }

    func testEntriesWithLandsInFileOrder() throws {
        XCTAssertEqual(try fixture(), [PipelineProject(name: "tidepool", lands: "main", color: nil),
                                       PipelineProject(name: "orchard", lands: "prs", color: "pink")])
        XCTAssertEqual(PipelineItem.names(try fixture()), ["tidepool", "orchard", "Other"])
    }

    func testNoFileOrNoLandsGivesTheDefaults() {
        XCTAssertEqual(PipelineProjects.parse(nil), PipelineProjects.defaults)
        XCTAssertEqual(PipelineProjects.parse(Data("not json".utf8)), PipelineProjects.defaults)
        XCTAssertEqual(PipelineProjects.parse(Data(#"{"lantern": {"main_clone": "~/code/lantern"}}"#.utf8)), PipelineProjects.defaults)
        // Without a main clone, or with another "lands", an entry isn't one.
        XCTAssertEqual(PipelineProjects.parse(Data(#"{"a": {"lands": "prs"}, "b": {"lands": "tags", "main_clone": "~/b"}}"#.utf8)),
                       PipelineProjects.defaults)
    }

    func testOnlyTheFirstThreeGetBars() {
        let four = Data(#"{"d": {"main_clone": "~/d", "lands": "main"}, "c": {"main_clone": "~/c", "lands": "prs"}, "b": {"main_clone": "~/b", "lands": "main"}, "a": {"main_clone": "~/a", "lands": "prs"}}"#.utf8)
        XCTAssertEqual(PipelineItem.names(PipelineProjects.parse(four)), ["d", "c", "b", "Other"])
    }

    /// fleet.py's `absent`: a Mac without gh or ParaDev says so once, and a reading from before the key has both.
    func testAbsentToolsSaySoOnce() throws {
        func reading(_ absent: String) throws -> PipelineReading {
            let json = #"{"at": "", "merges": {}, "queue": {"stopped": false, "batch": null, "waiting": []}, "agents": {}, "load": {}, "cloud": []"#
            return try JSONDecoder().decode(PipelineReading.self, from: Data((json + absent + "}").utf8))
        }
        let none = try reading(#", "absent": ["gh", "ParaDev"]"#)
        XCTAssertFalse(none.has("gh"))
        XCTAssertFalse(none.has("ParaDev"))
        XCTAssertEqual(PipelineView.absentNote(none),
                       "gh isn't installed, so the bars count main's lands alone. ParaDev isn't installed, so waits and workspaces aren't shown.")
        XCTAssertEqual(PipelineView.absentNote(try reading(#", "absent": ["ParaDev"]"#)), "ParaDev isn't installed, so waits and workspaces aren't shown.")
        for both in [try reading(""), try reading(#", "absent": []"#)] {
            XCTAssertTrue(both.has("gh") && both.has("ParaDev"))
            XCTAssertNil(PipelineView.absentNote(both))
        }
    }

    /// Other is the bar every other project adds into, and a name is a folder in Flow's archive, so those are left out.
    func testOtherIsNotAProject() {
        let data = Data(#"{"Other": {"main_clone": "~/o", "lands": "prs"}, "Other PRs": {"main_clone": "~/o", "lands": "prs"}, "../x": {"main_clone": "~/o", "lands": "prs"}, ".h": {"main_clone": "~/o", "lands": "prs"}, "a": {"main_clone": "~/a", "lands": "main"}}"#.utf8)
        XCTAssertEqual(PipelineProjects.parse(data).map(\.name), ["a"])
    }

    func testTopKeysSkipNestedKeysAndEscapes() {
        let data = Data(#"{"x \"y\"": {"inner": {"deep": 1}, "list": ["a", {"k": 2}]}, "z": "w:"}"#.utf8)
        XCTAssertEqual(PipelineProjects.topKeys(data), [#"x "y""#, "z"])
    }

    /// The invented projects' bars: orchard's merged PRs from its own reading, tidepool's lands from Other's by_repo,
    /// and every other project, plus a fourth project's PRs, in Other.
    func testTheirBarsDraw() throws {
        let projects = try fixture()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let t = now.timeIntervalSince1970
        var orchard = Array(repeating: 0, count: 24)
        orchard[23] = 2
        orchard[20] = 1
        var extra = Array(repeating: 0, count: 24)
        extra[22] = 4
        let r = PipelineReading(
            at: "", merges: [
                "orchard": .init(hours: orchard, last_hour: [], merged_at: nil, stale: false),
                "skiff": .init(hours: extra, last_hour: [], merged_at: nil, stale: false),
                "Other": .init(hours: [], last_hour: [], merged_at: [], stale: false, repos: nil,
                               by_repo: ["tidepool": [t - 100, t - 200, t - 3700], "lantern": [t - 7300], "orchard": [t - 14500]]),
            ],
            queue: .init(stopped: false, batch: nil, waiting: []), agents: [:], load: [:], cloud: [])
        let bars = PipelineItem.day24(r, projects: projects, now: now)
        XCTAssertEqual(bars.count, 3)
        XCTAssertEqual(bars[0][23], 2, "tidepool's lands in the last hour")
        XCTAssertEqual(bars[0][22], 1)
        XCTAssertEqual(bars[1], orchard)
        XCTAssertEqual(bars[2][21], 1, "lantern's land, in Other")
        XCTAssertEqual(bars[2][22], 4, "a project past the bars adds its PRs into Other")
        XCTAssertEqual(bars[2][19], 1, "a checkout named like a prs bar isn't its PRs, so it adds into Other")
        XCTAssertEqual(bars[2].reduce(0, +), 6)
        XCTAssertEqual(r.lastHour, 2)
        var old = r
        old.merges["skiff"]?.stale = true
        XCTAssertNil(old.lastHour, "one project GitHub didn't answer for leaves the whole count unknown")
        XCTAssertEqual(old.landsSpoken, "Lands in the last hour: unknown.")
    }

    func testTheirColors() throws {
        let projects = try fixture()
        let colors = ProjectColor.colors(projects)
        XCTAssertEqual(colors["orchard"], MacsItem.hostColor("pink"))
        XCTAssertNil(colors["tidepool"], "no color of its own: a spare draws it")
        XCTAssertEqual(colors["Other"], .systemTeal)
    }


    /// ParaDev moved from ~/.superset to ~/.paradev, and a Mac set up since has only the new one.
    func testFindsParadevInEitherFolder() throws {
        for folder in [".superset", ".paradev"] {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), bin = home.appendingPathComponent(folder + "/bin")
            defer { try? FileManager.default.removeItem(at: home) }
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            XCTAssertFalse(PipelineStore.hasParadev(in: home))
            XCTAssertTrue(FileManager.default.createFile(atPath: bin.appendingPathComponent("paradev").path, contents: nil, attributes: [.posixPermissions: 0o755]))
            XCTAssertTrue(PipelineStore.hasParadev(in: home), folder)
        }
    }
}
