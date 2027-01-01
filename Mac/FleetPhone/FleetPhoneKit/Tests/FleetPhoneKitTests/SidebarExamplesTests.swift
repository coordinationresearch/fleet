import Foundation
import Testing
@testable import FleetPhoneKit

/// One reading of two invented Macs, and the order each list puts its sessions in.
struct SidebarExamplesTests {
    private struct Expected: Decodable {
        let priority, recent, queue, by_project: [String]
    }

    private func example() throws -> (status: Status, expected: Expected, now: Date) {
        let url = try #require(Bundle.module.url(forResource: "SidebarExamples", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let status = try Status.decode(data)
        return (status, try JSONDecoder().decode(Expected.self, from: data), try #require(status.at))
    }

    @Test func sidebarOrder() throws {
        let (status, expected, now) = try example()
        let rows = try #require(status.workspaces)
        #expect(ListSections.priority(rows).map(\.id) == expected.priority)
        #expect(WorkspaceRow.recent(status, now: now).map(\.id) == expected.recent)
        #expect(ListSections.queue(status, shown: Queue(status, now: now), now: now).map(\.id) == expected.queue)
        #expect(ProjectTree(rows).projects.map(\.name) == expected.by_project)
    }

    @Test func theCleanListHasEachSessionOnce() throws {
        let (status, expected, now) = try example()
        let list = CleanList(status, shown: Queue(status, now: now), sort: .cleanList, now: now)
        #expect(list.priority.map(\.id) == expected.priority)
        #expect(list.next.map(\.id) == ["letter", "poster", "trip", "recipe", "photos", "invoice"])
        #expect(list.projects.map(\.name) == expected.by_project)
        #expect(ListSort.allCases == [.cleanProjects, .cleanList, .all])
    }

    @Test func sessionTotalCountsMovedSessionsOnce() {
        let row = WorkspaceRow(id: "moving")
        #expect(Status().sessionCount == nil)
        #expect(Status(workspaces: []).sessionCount == 0)
        #expect(Status(workspaces: [row, row, WorkspaceRow(id: "other")]).sessionCount == 2)
    }

    @Test func aTapOpensTheSessionAndNothingElse() {
        #expect(AppLink.session("garden")?.absoluteString == "paradev://v2-workspace/garden")
        #expect(AppLink.session("../garden") == nil)
        #expect(AppLink.screen("Den Mac") == nil)
    }
}
