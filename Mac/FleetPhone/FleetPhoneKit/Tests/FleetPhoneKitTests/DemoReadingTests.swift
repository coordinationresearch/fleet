import Foundation
import Testing
@testable import FleetPhoneKit

struct DemoReadingTests {
    private func reading() throws -> Status {
        var mac = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { mac.deleteLastPathComponent() }
        return try Status.decode(Data(contentsOf: mac.appendingPathComponent("PublicPhone/demo.json")))
    }

    @Test func itShowsEachThingARowCanSay() throws {
        let status = try reading()
        let now = try #require(status.at), rows = try #require(status.workspaces)
        #expect(rows.count == 38 && status.sessionCount == 38)
        #expect(Set(rows.map(\.id)).count == 38)
        #expect(Set(rows.compactMap(\.host)) == ["Studio", "Laptop"])
        #expect(status.projects?.count == 6)
        #expect(Set(rows.compactMap(\.stage)) == ["quick", "grill", "review", "running", "done", "later"])
        #expect(rows.contains { $0.stage == nil })
        #expect(Set(rows.compactMap(\.priority)) == [.urgent, .high])
        #expect(rows.contains { $0.tag(now: now)?.isStep == true }, "a step that runs out")
        #expect(rows.contains { !$0.scheduled && $0.countdown(now: now) != nil })
        #expect(rows.contains { $0.scheduled && $0.countdown(now: now) != nil })
        #expect(rows.contains { $0.peek })
        #expect(rows.contains { $0.isLate(now: now) })
        let old = rows.filter(\.old)
        #expect(!old.isEmpty && old.count == rows.filter { $0.host == "Laptop" }.count)
        #expect(Queue(status).oldLines(now: now).count == 1)
        #expect(old.allSatisfy { $0.readAt.map { Int(now.timeIntervalSince($0) / 60) } == 34 })
    }

    @Test func itsCountIsTheOneTheListGives() throws {
        let status = try reading(), now = try #require(status.at)
        #expect(WaitingCount(status, fetchedAt: now).badge(at: now) == "13")
        #expect(status.workspaces?.filter(\.isWaiting).count == 13)
    }

    @Test func aRowOpensOnlyItsSession() throws {
        for row in try reading().workspaces ?? [] {
            #expect(SessionTarget(row)?.link?.absoluteString == "paradev://v2-workspace/\(row.id)")
        }
        let long = String(repeating: "a", count: 128)
        #expect(SessionTarget(WorkspaceRow(id: long))?.link?.absoluteString == "paradev://v2-workspace/\(long)")
        for id in ["", long + "a", "a b", "a/b", "../a", "a?b=c", "a#b", "a%2Fb", "a.b", "a:b", "é", "a\n", "a\r", "\na", "a\u{0}",
                   "https://example.com"] {
            #expect(SessionTarget(WorkspaceRow(id: id)) == nil, "\(id.debugDescription)")
        }
    }
}
