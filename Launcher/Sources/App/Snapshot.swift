import AppKit
import LauncherCore
import SwiftUI

/// `--snapshot <dir>`: reads live data once, draws the panel's states into PNGs offscreen (no window on
/// screen), and quits. For checking how a change looks. With `--queue-fixture <json>`
/// it draws that made-up queue instead (`QueueFixture`).
enum Snapshot {
    /// Behind what it draws: a window's color, or with `--clear` nothing, for a page that has its own.
    private static let backdrop = CommandLine.arguments.contains("--clear") ? Color.clear : Color(nsColor: .windowBackgroundColor)

    static func run(model: LauncherModel, images: ProjectImageCache, to dir: URL, fixture: URL? = nil, own: (any AppParts)?) async {
        Look.flat = true
        if let fixture {
            guard let data = FileManager.default.contents(atPath: fixture.path),
                  let made = try? JSONDecoder().decode(QueueFixture.self, from: data) else {
                FileHandle.standardError.write(Data("Couldn't read the queue fixture at \(fixture.path)\n".utf8))
                exit(1)
            }
            let reading = made.reading(hosts: model.hosts, now: .now)
            for (mac, list) in reading.workspaces { model.apply(workspaces: list, on: mac) }
            model.keep(made.presses(hosts: model.hosts))
            // A fixture with "messages" too has kept messages over its queue.
            if let messages = try? JSONDecoder().decode(MessagesFixture.self, from: data) {
                model.apply(messages: messages.kept(made, hosts: model.hosts, now: .now))
            }
            model.apply(inbox: reading.inbox)
        } else {
            await model.refresh()
            images.update(model.images)
            // Avatars load in the background; give them a moment.
            try? await Task.sleep(for: .seconds(2))
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if fixture == nil { drawLaunch(model, images, to: dir) }
        // A queue row's place in the list, under any kept messages.
        func select(_ row: Int) { model.select(row + model.messages.count) }
        model.open()
        write(model, images, "rest.png", to: dir)
        write(model, images, "rest-light.png", to: dir, look: .aqua)
        model.open(list: true)
        write(model, images, "queue.png", to: dir)
        write(model, images, "queue-light.png", to: dir, look: .aqua)
        // Reply on a Codex question whose last reply didn't go in: the words, and why they're back.
        if let kept = model.pressed.first(where: \.isBack), let i = model.queue.firstIndex(where: { $0.place == kept.row && $0.question?.id == kept.question }) {
            select(i)
            _ = model.press(.right)
            write(model, images, "back-actions.png", to: dir)
            _ = model.press(.enter)
            write(model, images, "back-reply.png", to: dir)
            write(model, images, "back-reply-light.png", to: dir, look: .aqua)
            model.open(list: true)
        }
        // The menu of the first marked row: its Priority rows show only the marks that change something.
        if let marked = model.queue.firstIndex(where: { $0.priority != nil }) {
            select(marked)
            _ = model.press(.right)
            write(model, images, "priority-actions.png", to: dir)
            model.open(list: true)
        }
        // The menu of the Quick with the longest recommendation shows every action and the text wrapping; else any
        // row with a question.
        let takes = model.queue.indices.filter { model.queue[$0].canTake }
        let longest = takes.max { (model.queue[$0].question?.recommendation?.count ?? 0) < (model.queue[$1].question?.recommendation?.count ?? 0) }
        if let ask = longest ?? model.queue.firstIndex(where: { $0.question != nil }) {
            select(ask)
            _ = model.press(.right)
            write(model, images, "actions.png", to: dir)
            if model.rows.first?.id == "reply" {
                _ = model.press(.enter)
                model.setQuery("Skip it for now")
                write(model, images, "reply.png", to: dir)
            }
            model.open(list: true)
        }
        // The menus of the first Grill and the first Review: Take rec shows on a Grill with a recommendation, and on a
        // Review only when the Inbox offers it.
        for (stage, name) in [(Stage.grill, "grill-actions.png"), (.review, "review-actions.png")] {
            if let i = model.queue.firstIndex(where: { $0.stage == stage && $0.question != nil }) {
                select(i)
                _ = model.press(.right)
                write(model, images, name, to: dir)
                model.open(list: true)
            }
        }
        // ⌘Return on the top row that can be taken: it leaves and the highlight lands on the next. The effect isn't run, so
        // nothing is sent.
        if let first = model.queue.firstIndex(where: \.canTake) {
            select(first)
            _ = model.press(.commandEnter)
            write(model, images, "taken.png", to: dir)
            model.open(list: true)
        }
        if let name = model.queue.first?.workspace.name,
           let word = name.split(whereSeparator: { !$0.isLetter }).first(where: { $0.count > 3 }) {
            model.setQuery(String(word))
            write(model, images, "typed.png", to: dir)
        }
        model.open(list: true)
        // The same threads in Jump to, before anything is typed.
        _ = model.press(.tab)
        write(model, images, "jump.png", to: dir)
        write(model, images, "jump-light.png", to: dir, look: .aqua)
        model.open(list: true)
        // A word that's only in a thread's messages: under the new-session rows, then in Jump to.
        if let fixture, let data = FileManager.default.contents(atPath: fixture.path),
           let made = try? JSONDecoder().decode(QueueFixture.self, from: data), let words = made.search {
            for (mac, texts) in made.texts(hosts: model.hosts) { model.apply(texts: texts, on: mac) }
            model.setQuery(words)
            for (look, end) in [(NSAppearance.Name.darkAqua, ""), (.aqua, "-light")] {
                write(model, images, "said\(end).png", to: dir, look: look)
            }
            _ = model.press(.tab)
            for (look, end) in [(NSAppearance.Name.darkAqua, ""), (.aqua, "-light")] {
                write(model, images, "said-jump\(end).png", to: dir, look: look)
            }
            model.setQuery("zzxq")
            write(model, images, "said-none.png", to: dir)
            model.open(list: true)
        }
        // A new session's menu: one row per Mac it can start on.
        model.setQuery("Sample prompt")
        model.expand()
        if let scratch = model.rows.firstIndex(where: { $0.kind == .target(.scratch) }) {
            model.select(scratch)
            _ = model.press(.right)
            write(model, images, "start.png", to: dir)
        }
        model.open(list: true)
        // "/" lists the models, and a picked one with its effort tints and names the session.
        model.setQuery("/")
        write(model, images, "models.png", to: dir)
        model.setQuery("/Sonnet high fix the timer")
        write(model, images, "model-picked.png", to: dir)
        model.setQuery("/u")
        write(model, images, "priorities.png", to: dir)
        model.setQuery("/Urgent fix the timer")
        write(model, images, "priority-picked.png", to: dir)
        model.open(list: true)
        // Each pick from the row under the prompt, which stays out of the prompt.
        if let project = model.projects.first(where: { $0.name == ThisBuild.exampleProject }) ?? model.projects.first, let worker = model.hosts.workers.first {
            model.open()
            model.choose(.project(project))
            model.choose(worker)
            model.choose(nil, model: ModelPick.all.first { $0.agent == .codex })
            model.setQuery("Fix the timer")
            write(model, images, "row-picked.png", to: dir)
            write(model, images, "row-picked-light.png", to: dir, look: .aqua)
            model.open()
            model.setQuery("Make the sheet animate out too")
            write(model, images, "row-typed.png", to: dir)
            model.open(list: true)
        }
        // The same on an only Mac, whose row under the prompt has no Mac to pick.
        if model.hosts.isOne, let project = model.projects.first(where: { $0.name == ThisBuild.exampleProject }) {
            model.open()
            model.choose(.project(project))
            model.setQuery("Show when each bed needs water next")
            for (suffix, look) in [("", NSAppearance.Name.darkAqua), ("-light", .aqua)] { write(model, images, "prompt\(suffix).png", to: dir, look: look) }
            model.open(list: true)
        }
        // "@" or "/" with part of a Mac's name lists it; a picked one names the session's Mac, or says it lacks the project.
        if let worker = model.hosts.workers.first {
            model.setQuery("@Fleet /" + worker.label.prefix(3))
            write(model, images, "macs.png", to: dir)
            model.setQuery("@Fleet /\(worker.label) fix the hooks")
            write(model, images, "mac-picked.png", to: dir)
        }
        let old = dir.appendingPathComponent("mac-missing.png")  // never an old run's
        if (try? old.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { try? FileManager.default.removeItem(at: old) }
        if let missing = model.projects.first(where: { project in model.hosts.workers.contains { !model.has($0, .project(project)) } }),
           let mac = model.hosts.workers.first(where: { !model.has($0, .project(missing)) }) {
            model.setQuery("@\(missing.name) @\(mac.label) fix it")
            write(model, images, "mac-missing.png", to: dir)
        }
        model.open(list: true)
        // A fixture's threads never go to the live model or beside the real prompts.
        guard fixture == nil else {
            own?.drawQueue(model, images, to: dir)
            return NSApp.terminate(nil)
        }
        // Jump to: Tab on the empty panel lists recent threads. A description typed for a new session stays when Tab
        // switches, and lists the threads that fit; ⌘Return on the highlighted one opens its message field, and Esc
        // comes back to the description on that thread. The send isn't run.
        _ = model.press(.tab)
        write(model, images, "jump-recent.png", to: dir)
        model.open(list: true)
        let described = ProcessInfo.processInfo.environment["LAUNCHER_JUMP_QUERY"] ?? "seedlings that wilted over the weekend"
        model.setQuery(described)
        write(model, images, "jump-before-tab.png", to: dir)
        _ = model.press(.tab)
        await model.waitForJump()
        try? await Task.sleep(for: .seconds(3))
        write(model, images, "jump.png", to: dir)
        write(model, images, "jump-typed-light.png", to: dir, look: .aqua)
        if !model.rows.isEmpty {
            _ = model.press(.commandEnter)
            model.setQuery("same again today, look at this")
            write(model, images, "jump-message.png", to: dir)
            _ = model.press(.escape)
            write(model, images, "jump-back.png", to: dir)
        }
        model.open(list: true)
        // "route:" with a message: held until the model answers, then its pick. No message is sent, but the model reads
        // live threads' prompts and replies, so only a run that asks for it draws this.
        guard let message = ProcessInfo.processInfo.environment["LAUNCHER_ROUTE_QUERY"] else { return NSApp.terminate(nil) }
        model.setQuery("route: " + message)
        write(model, images, "route-finding.png", to: dir)
        // Every Mac's texts arrive first, and each asks the model again.
        try? await Task.sleep(for: .seconds(6))
        await model.waitForJump()
        write(model, images, "route.png", to: dir)
        write(model, images, "route-light.png", to: dir, look: .aqua)
        model.open(list: true)
        NSApp.terminate(nil)
    }

    /// A starting session's toast at each step, on this Mac's first project with a picture, then its hardest cases: Codex, a
    /// long name, and ⌘Return, then a long Mac name too.
    private static func drawLaunch(_ model: LauncherModel, _ images: ProjectImageCache, to dir: URL) {
        guard let project = model.projects.first(where: { images.images[$0.id] != nil }) ?? model.projects.first else { return }
        var plan = LaunchPlan(target: .project(project), prompt: "", agent: .claude, mac: model.hosts.here)
        let picture = images.images[project.id], hint = UrgentCard().toastHint(keyHeld: true, now: .now)
        var notes = [("finding", Toaster.note(plan, .finding, picture: picture)), ("naming", Toaster.note(plan, .naming, picture: picture)),
                     ("creating", Toaster.note(plan, .creating, title: "🌱 Seed list sync", picture: picture)),
                     ("started", Toaster.note(plan, .started, title: "🌱 Seed list sync", picture: picture))]
        notes[3].1.hint = hint
        plan.target = .project(Project(id: "long", name: "community-garden-planting-plans"))
        (plan.agent, plan.opens) = (.codex, true)
        notes.append(("long", Toaster.note(plan, .creating, title: "📊 Seasonal planting calendar import and cleanup", picture: nil)))
        plan.mac.label = "Conference room Mac mini"
        notes.append(("long-mac", Toaster.note(plan, .creating, title: "📊 Seasonal planting calendar import and cleanup", picture: nil)))
        for (name, note) in notes {
            for (suffix, look) in [("", NSAppearance.Name.darkAqua), ("-light", .aqua)] {
                draw(ToastCard(note: note).background(backdrop), width: Toaster.width + 2 * Look.shadowMargin,
                     name: "start-\(name)\(suffix).png", to: dir, look: look)
            }
        }
    }

    /// `--snapshot <dir> --urgent-fixture <json>`: the card offscreen, with no window on screen, then quits.
    /// card-one.png has the first urgent wait, card-three.png the first three, card-five.png the first five (four rows and
    /// "and 1 more"), card-countdown.png the first three counting down, the top row 2 s from opening, and card-corner.png the
    /// first as it shows in the corner, with no Pipeline item to hang from. card-important.png has the first `important`
    /// wait, card-important-long.png the one with the longest ask, card-important-failed.png the ones that
    /// stopped on an error, card-important-several.png all of them,
    /// card-mixed.png two urgent waits over two important ones, and card-full.png five over one.
    /// Each comes in light too (card-one-light.png).
    static func card(fixture: URL, hosts: Hosts) -> [(name: String, state: UrgentCardState)] {
        guard let data = FileManager.default.contents(atPath: fixture.path),
              let made = try? JSONDecoder().decode(UrgentFixture.self, from: data) else {
            FileHandle.standardError.write(Data("Couldn't read the urgent fixture at \(fixture.path)\n".utf8))
            exit(1)
        }
        let now = Date.now
        let waits = made.waits(hosts: hosts, now: now), stars = made.important(hosts: hosts, now: now)
        func make(_ count: Int, _ important: [UrgentBoard.Wait] = [], countdown: Int? = nil,
                  arrow: CGFloat? = UrgentCardPanel.width / 2) -> UrgentCardState {
            var card = UrgentCard()
            card.update(waits.prefix(count) + important, active: nil, now: now)
            card.show(important: important, now: now)
            let state = UrgentCardState()
            state.now = now
            (state.rows, state.more) = card.drawn
            state.countdown = countdown
            state.arrow = arrow
            return state
        }
        return [("card-one", make(1)), ("card-three", make(3)), ("card-five", make(5)),
                ("card-countdown", make(3, countdown: 2)), ("card-corner", make(1, arrow: nil)),
                ("card-important", make(0, Array(stars.prefix(1)))),
                ("card-important-long", make(0, stars.max { $0.ask.count < $1.ask.count }.map { [$0] } ?? [])),
                ("card-important-failed", make(0, stars.filter(\.failed))),
                ("card-important-several", make(0, stars)), ("card-mixed", make(2, Array(stars.prefix(2)))),
                ("card-full", make(5, Array(stars.prefix(1))))].filter { !$0.state.rows.isEmpty }
    }

    static func runCard(fixture: URL, hosts: Hosts, to dir: URL, own: (any AppParts)?) {
        Look.flat = true
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let looks = [("", NSAppearance.Name.darkAqua), ("-light", .aqua)]
        for (name, state) in card(fixture: fixture, hosts: hosts) {
            let view = UrgentCardView(state: state, onOpen: { _ in }, onHeight: { _ in })
                .background(backdrop)
            for (suffix, look) in looks {
                draw(view, width: UrgentCardPanel.width + 2 * Look.shadowMargin, name: name + suffix + ".png", to: dir, look: look)
            }
        }
        if let data = FileManager.default.contents(atPath: fixture.path), let made = try? JSONDecoder().decode(UrgentFixture.self, from: data) {
            own?.drawCard(made, hosts: hosts, to: dir)
        }
        NSApp.terminate(nil)
    }

    /// `--snapshot <dir> --messages-fixture <json>`: kept messages offscreen, then quits. messages-queue.png has their
    /// rows over the queue with the first one highlighted, messages-maybe.png the one that may have arrived highlighted,
    /// messages-waiting.png the one Codex still has, messages-*-actions.png each one's → menu, messages-back*.png the
    /// field with one brought back, and messages-toast-*.png the toasts. Each is in light too (messages-queue-light.png).
    static func runMessages(model: LauncherModel, images: ProjectImageCache, fixture: URL, to dir: URL) {
        Look.flat = true
        let now = Date.now
        guard let data = FileManager.default.contents(atPath: fixture.path),
              let queue = try? JSONDecoder().decode(QueueFixture.self, from: data),
              let messages = (try? JSONDecoder().decode(MessagesFixture.self, from: data))?.kept(queue, hosts: model.hosts, now: now),
              let lost = messages.first(where: { !$0.mayHaveArrived && !$0.waiting }), let maybe = messages.first(where: \.mayHaveArrived),
              let waiting = messages.first(where: \.waiting) else {
            FileHandle.standardError.write(Data("No kept messages, one stopped, one unsure and one queued, in \(fixture.path)\n".utf8))
            exit(1)
        }
        let reading = queue.reading(hosts: model.hosts, now: now)
        for (mac, list) in reading.workspaces { model.apply(workspaces: list, on: mac) }
        model.apply(inbox: reading.inbox)
        model.apply(messages: messages)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let looks = [("", NSAppearance.Name.darkAqua), ("-light", .aqua)]
        func panel(_ name: String) {
            for (suffix, look) in looks { write(model, images, "messages-\(name)\(suffix).png", to: dir, look: look) }
        }
        func toast(_ name: String, _ note: ToastNote) {
            for (suffix, look) in looks {
                draw(ToastCard(note: note).background(backdrop), width: Toaster.width + 2 * Look.shadowMargin,
                     name: "messages-toast-\(name)\(suffix).png", to: dir, look: look)
            }
        }
        for (name, one) in [("", lost), ("maybe", maybe), ("waiting", waiting)] {
            model.open(list: true)
            if let row = model.rows.firstIndex(where: { $0.kind == .kept(one) }) { model.select(row) }
            panel(name.isEmpty ? "queue" : name)
            _ = model.press(.right)
            panel(name.isEmpty ? "actions" : name + "-actions")
        }
        model.bringBack(maybe.id)
        panel("back-maybe")
        model.bringBack(lost.id)
        panel("back")
        let message = lost.message(in: model.hosts)
        model.saveStarted()
        model.saveSlow()
        panel("saving")
        let full = Outbox.cantSave("No space left on device")
        model.unsaved(message, as: lost.id, why: full)
        panel("unsaved")
        model.underway(message)
        panel("underway")
        _ = model.takesBack(maybe, open: true)
        panel("kept-while-writing")
        model.ended(message, why: Outbox.isGone)
        panel("gone")
        model.reset()
        model.discardFailed("Permission denied.")
        panel("discard")
        toast("lost", Toaster.kept(lost))
        toast("maybe", Toaster.kept(maybe))
        var unsaved = lost
        unsaved.why = full
        toast("unsaved", Toaster.kept(unsaved))
        var sent = Toaster.sent(message)
        sent.hint = UrgentCard().toastHint(keyHeld: true, now: .now)
        toast("sent", sent)
        toast("arrived", Toaster.arrived(message))
        toast("queued", Toaster.waiting(message))
        toast("sending", Toaster.sending(message))
        NSApp.terminate(nil)
    }

    /// `--snapshot <dir> --typing <text>`: types the text at 80 ms a key with the live projects and the real model, and
    /// draws the panel 10 times a second into typing-0000.png and on, offscreen. typing.tsv has, for each frame, the
    /// seconds in, what's typed, and the list; its last line is how long a key took to rank.
    static func typing(_ text: String, model: LauncherModel, images: ProjectImageCache, to dir: URL) async {
        Look.flat = true
        await model.refresh()
        images.update(model.images)
        // The archived threads and the avatars load in the background.
        try? await Task.sleep(for: .seconds(8))
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        model.open(list: true)
        let width = Look.width + 2 * Look.shadowMargin, size = NSSize(width: width, height: 420)
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            LauncherView(model: model, images: images, onHeight: { _ in }, onEffect: { _ in }, pointerMoved: { false }, onDrop: { _ in false })
            Spacer(minLength: 0)
        }.frame(width: size.width, height: size.height, alignment: .top).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        var log = "", slowest = Duration.zero, total = Duration.zero, typed = 0
        let start = ContinuousClock.now, letters = Array(text), clock = ContinuousClock()
        // 4 s after the last key, for the model's last answer.
        for frame in 0..<(letters.count * 8 / 10 + 40) {
            let due = min(letters.count, frame * 10 / 8 + 1)
            while typed < due {
                typed += 1
                let took = clock.measure { model.setQuery(String(letters.prefix(typed))) }
                (slowest, total) = (max(slowest, took), total + took)
            }
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: dir.appendingPathComponent("typing-" + String(format: "%04d", frame) + ".png"))
            }
            let seconds = Double(start.duration(to: .now).components.seconds) + Double(start.duration(to: .now).components.attoseconds) / 1e18
            log += String(format: "%.2f", seconds) + "\t\(model.query)\t" + model.rows.map { "\($0.title) (\($0.detail))" }.joined(separator: " | ") + "\n"
            try? await Task.sleep(until: start + .milliseconds(100 * (frame + 1)), clock: .continuous)
        }
        log += "ranking a key: \(total / max(1, letters.count)) on average, \(slowest) at most\n"
        try? Data(log.utf8).write(to: dir.appendingPathComponent("typing.tsv"))
        NSApp.terminate(nil)
    }

    static func write(_ model: LauncherModel, _ images: ProjectImageCache, _ name: String, to dir: URL,
                              look: NSAppearance.Name = .darkAqua) {
        let view = LauncherView(model: model, images: images, onHeight: { _ in }, onEffect: { _ in }, pointerMoved: { false },
                                onDrop: { _ in false })
            .background(backdrop)
        draw(view, width: Look.width + 2 * Look.shadowMargin, name: name, to: dir, look: look)
    }

    static func draw(_ view: some View, width: CGFloat, name: String, to dir: URL,
                             look: NSAppearance.Name = .darkAqua) {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: look)
        let size = NSSize(width: width, height: host.fittingSize.height)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: look)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.current.run(until: .now + 0.5)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name))
    }
}
