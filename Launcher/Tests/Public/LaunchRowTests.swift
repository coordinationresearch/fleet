import Foundation
import Testing
@testable import LauncherCore

@Suite @MainActor struct LaunchRowTests {
    @Test func theRowUnderThePromptSaysWhatReturnStarts() {
        let m = gardenModel(expanded: false)
        m.apply(load: 0.5, for: .desk)
        #expect(m.launchRow == LaunchRow(target: nil, mac: .desk, load: 0.5, agent: .claude, model: nil))
        let opus = ModelPick(name: "Opus", agent: .claude, id: "opus", effort: "high")
        m.apply(defaults: [.claude: opus], on: .desk)
        m.apply(defaults: [.claude: ModelPick(name: "Opus", agent: .claude, id: "opus", effort: "medium")], on: .shed)
        #expect(m.launchRow?.model == opus)
        m.setQuery("@shed fix it")
        #expect(m.launchRow?.model?.label == "Opus medium", "the default is the Mac's it starts on")
        m.setQuery("@garden @shed /Sonnet low fix it")
        #expect(m.launchRow?.target == .project(garden))
        #expect(m.launchRow?.mac == .shed)
        #expect(m.launchRow?.model?.label == "Sonnet low")
    }

    @Test func aPickInTheRowStartsThereAndStaysOutOfThePrompt() {
        let m = gardenModel(expanded: false)
        m.choose(.project(garden))
        m.choose(Mac.shed)
        m.choose(nil, model: ModelPick(name: "Opus", agent: .claude, id: "opus", effort: "max"))
        #expect(m.query.isEmpty)
        m.setQuery("fix the timer")
        #expect(m.rows.map(\.title) == ["Garden"])
        guard case .launch(let plan)? = m.press(.enter) else { Issue.record("no launch"); return }
        #expect(plan.target == .project(garden) && plan.prompt == "fix the timer" && plan.mac == .shed)
        #expect(plan.model?.label == "Opus max")
        // One that doesn't start comes back into the field with each pick named, so Return starts the same session.
        let kept = m.kept(plan)
        let again = gardenModel(expanded: false)
        again.setQuery(kept.text)
        guard case .launch(let second)? = again.press(.enter) else { Issue.record("no launch"); return }
        #expect(second.target == plan.target && second.mac == plan.mac && second.model == plan.model)
        // The next opening starts clean.
        m.open()
        #expect(m.chosen == Chosen())
    }

    @Test func aLaunchThatFailedKeepsPicksTheLoadRuleOrThePromptWouldChange() {
        let m = gardenModel(expanded: false)
        m.choose(Mac.shed)
        m.choose(.codex, model: nil)
        m.setQuery("fix the timer")
        guard case .launch(let plan)? = m.press(.enter) else { Issue.record("no launch"); return }
        #expect(plan.detect && plan.pinned == .shed && plan.agent == .codex)
        let again = gardenModel(expanded: false)
        again.setQuery(m.kept(plan).text)
        guard case .launch(let second)? = again.press(.enter) else { Issue.record("no launch"); return }
        #expect(second.detect && second.pinned == .shed && second.agent == .codex && second.prompt == "fix the timer")

        // The Mac the load rule picks now, picked by hand, is still the pick once the load changes.
        let same = gardenModel(expanded: false)
        same.choose(.project(garden))
        same.setQuery("fix the timer")
        guard let mac = same.launchRow?.mac else { Issue.record("no row"); return }
        same.choose(mac)
        guard case .launch(let third)? = same.press(.enter) else { Issue.record("no launch"); return }
        #expect(third.mac == mac && same.kept(third).text.contains("@" + mac.label))
    }

    @Test func aPickPutsTheNewSessionOverAThreadWithTheSameName() {
        let m = gardenModel(expanded: false)
        m.apply(workspaces: [Workspace(id: "t", name: "Timer drift", projectId: garden.id, tags: "✋ quick")], on: .desk)
        m.setQuery("timer")
        #expect(m.rows.first?.title == "Timer drift")
        m.choose(.project(kitchen))
        #expect(m.rows.map(\.title) == ["Kitchen", "Timer drift"])
        guard case .launch(let plan)? = m.press(.enter) else { Issue.record("Return didn't start it"); return }
        #expect(plan.target == .project(kitchen))
        let other = gardenModel(expanded: false)
        other.apply(workspaces: [Workspace(id: "t", name: "Timer drift", projectId: garden.id, tags: "✋ quick")], on: .desk)
        other.setQuery("timer")
        other.choose(Mac.shed)
        #expect(other.rows.first?.title != "Timer drift" && other.rows.contains { $0.title == "Timer drift" })
    }

    @Test func aPickTakesThePlaceOfANameInTheField() {
        let m = gardenModel(expanded: false)
        m.setQuery("@garden /Shed /sonnet fix the timer")
        m.choose(.project(kitchen))
        #expect(m.query == "/Shed /sonnet fix the timer")
        m.choose(Mac.desk)
        m.choose(.codex, model: nil)
        #expect(m.query == "fix the timer")
        #expect(m.launchRow?.target == .project(kitchen))
        #expect(m.launchRow?.mac == .desk)
        #expect(m.launchRow?.agent == .codex)
        m.setQuery("garden: fix the timer")
        #expect(m.launchRow?.target == .project(garden), "a name typed after goes over the pick")
        m.choose(Target?.none)
        #expect(m.query == "fix the timer")
        #expect(m.rows.count > 1)
    }

    @Test func theDefaultModelComesFromTheAgentsSettings() {
        let claude = ModelPick.claudeDefault(Data(#"{"model": "opus[1m]", "effortLevel": "high"}"#.utf8))
        #expect(claude?.label == "Opus high")
        #expect(ModelPick.claudeDefault(Data("{}".utf8)) == nil)
        let codex = ModelPick.codexDefault("model = \"gpt-6.3-astra\"\nmodel_reasoning_effort = \"medium\"\n[tui]\nmodel = \"x\"\n")
        #expect(codex?.label == "Astra medium")
        #expect(ModelPick.codexDefault("model = \"gpt-6.3-astra\"\n  [profiles.fast]\n  model = \"gpt-6.2-sol\"\n")?.label == "Astra")
        #expect(ModelPick.codexDefault("model = 'gpt-6.3-astra'\nmodel_reasoning_effort = \"high\" # usual\n")?.label == "Astra high")
    }

    @Test func aMacAnswersWithItsLoadHealthAndDefaults() {
        let output = "{ 5.0 4.0 3.0 }\n10\n[\"sessions\"]\n1000.0\n\nclaude=opus|medium\nmodel = \"gpt-6.3-astra\"\nmodel_reasoning_effort = \"high\"\n"
        #expect(Routing.perCore(sysctl: output) == 0.5)
        #expect(Routing.sick(remote: output, now: 1001))
        let read = ModelPick.defaults(remote: output)
        #expect(read?[.claude]?.label == "Opus medium" && read?[.codex]?.label == "Astra high")
        #expect(ModelPick.defaults(remote: "{ 5.0 4.0 3.0 }\n10\n\n\nclaude=|\n") == [:])
        #expect(ModelPick.defaults(remote: "") == nil)
    }
}
