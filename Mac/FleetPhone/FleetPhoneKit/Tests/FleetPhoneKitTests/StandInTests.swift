import Foundation
import Testing
@testable import FleetPhoneKit

/// The app only reads: a reading can't bring it a question, a press or a page.
struct StandInTests {
    // A switch with no cases compiles only for a type with none, so adding a case to one of these stops the build.
    private func none(_ x: Question) -> Never { switch x {} }
    private func none(_ x: Entry) -> Never { switch x {} }
    private func none(_ x: OutboxEntry) -> Never { switch x {} }
    private func none(_ x: PreparedAction) -> Never { switch x {} }
    private func none(_ x: PageRef) -> Never { switch x {} }
    private func none(_ x: PrivatePage) -> Never { switch x {} }
    private func none(_ x: PrivateRow) -> Never { switch x {} }

    @Test func aReadingThatHasThemHoldsNone() throws {
        let status = try Status.decode(Data("""
        {"at": 1773489600, "questions": [{"id": "q", "ws": "garden", "stage": "quick", "ask": "Go?"}],
         "log": [{"id": "q", "decision": "answered"}], "started": [{"id": "s", "name": "New"}],
         "workspaces": [{"id": "garden", "stage": "quick", "action": {"id": "a", "kind": "url", "label": "Open"},
          "page": {"slug": "p", "url": "https://example.com/p"}, "pages": [{"slug": "p"}], "private_page": {"state": "ok"}, "private_list": [{"page": "p"}]}]}
        """.utf8))
        #expect(status.questions.isEmpty && status.log.isEmpty && status.started.isEmpty)
        let row = try #require(status.workspaces?.first)
        #expect(row.id == "garden" && row.isWaiting)
        #expect(row.action == nil && row.privatePage == nil)
        #expect(row.pages == [] && row.privateList == [])
        #expect(row.page == nil && row.links.page == nil)
        let queue = Queue(status)
        #expect(queue.onePress.isEmpty && queue.answeredToday == 0)
        #expect(queue.yourWords.map(\.row?.id) == ["garden"])
    }
}
