import Foundation
import Observation
import Testing
@testable import LauncherCore

@MainActor @Suite struct OpeningTests {
    nonisolated final class Flag: @unchecked Sendable { var raised = false }

    /// The closed panel is cleared and drawn ahead of the press, so opening it must change nothing the view reads: a
    /// change makes SwiftUI build the rows again while the user waits.
    @Test func openingAClearedPanelChangesNothingItDraws() {
        let model = gardenModel()
        let staged = (0..<30).map { Workspace(id: "w\($0)", name: "✋ Sample \($0)", projectId: nil, tags: "✋ quick") }
        model.apply(workspaces: staged, on: .desk)
        model.setQuery("fix the timer")
        model.reset()
        let changed = Flag()
        withObservationTracking {
            #expect(model.rows.isEmpty && !model.showsList)
            _ = (model.query, model.caret, model.level, model.selection, model.attachments, model.expanded, model.collapsed)
            _ = (model.notice, model.keyHints, model.sectionTitle, model.mentionRanges, model.jumpHeld, model.sessionRoute)
        } onChange: { changed.raised = true }
        model.open("")
        #expect(!changed.raised)
        model.setQuery("x")
        #expect(changed.raised)
    }

    @Test func aFieldWithoutASignNamesNothing() {
        #expect(LauncherModel.mentions(in: "fix the timer", projects: [garden]).isEmpty)
        #expect(LauncherModel.mentions(in: "fix @Garden now", projects: [garden]).count == 1)
    }

    @Test func keepsTheNewestOpenings() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let times = OpenTimes(file: dir.appendingPathComponent("a/openings.json"))
        #expect(times.read().isEmpty)
        for i in 1...(OpenTimes.kept + 3) { try times.add(OpenTime(at: Double(i), waited: 0, built: 1, work: 1, total: i)) }
        #expect(times.read().count == OpenTimes.kept)
        #expect(times.read().first?.total == 4)
        #expect(OpenTimes.median(times.read()) == 29)
        #expect(OpenTimes.median([]) == nil)
    }
}
