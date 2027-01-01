import Foundation

/// Sends the launcher's messages.
///
/// It decides nothing about delivery. It keeps your words (Drafts.swift) and the last answer it heard. How one goes is its
/// `Courier`'s. A message for Codex has a key, and the session's Mac sends each key once, so any launcher may ask with a
/// message's key, after a restart or a long freeze too, and gets what the first ask got. A new key is made only when the
/// Mac said the last one can't send any more, or when you press Return again past the warning.
public final class Outbox {
    public enum Saving: Equatable, Sendable {
        /// On disk, for `send`.
        case saved(UUID)
        /// There's nothing left to send, and why. Another Return sends the words as a new message.
        case ended(String)
        /// An earlier Return is still sending it, here or in another launcher, or may be. It stays the same message.
        case underway
        /// Nothing is asked, and why: it isn't on disk, or the one you changed went on since you saw it. It's listed under this
        /// id, and saving goes on being tried.
        case failed(UUID, String)
        /// Nothing is asked. An earlier try may have sent it, and what you saw didn't say so. The next Return sends it.
        case warned(UUID, String)
    }

    public enum Outcome: Equatable, Sendable {
        /// Codex has it, or it was typed into Claude.
        case sent
        /// An earlier try had arrived, or waits in Codex's queue, so nothing was sent.
        case arrived, queued
        /// Not sent, or nobody can say. It has a row.
        case kept(KeptMessage)
        /// Not sent, since nothing here can send to its agent. You read its thread instead. It has a row.
        case opens(KeptMessage)
        /// Another launcher sent or discarded it, or is sending it.
        case gone
    }

    /// What a look found out after `send` had returned.
    public enum News: Equatable, Sendable {
        /// One with a row is in the conversation, or waits in Codex's queue, after all.
        case arrived(KeptMessage), queued(KeptMessage)
        /// One you were told was sent wasn't, or nobody can say.
        case kept(KeptMessage)
    }

    /// How one that left the list by itself ended.
    public enum End: Equatable, Sendable { case arrived, queued }

    public static let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/paradev-launcher/messages")
    /// How long Codex may have one before you see it waiting.
    nonisolated static let waits: TimeInterval = 600
    /// How long another launcher's ask is left alone while that launcher lives: an ask's longest, so it has ended.
    nonisolated static let abandoned: TimeInterval = Paradev.askLife
    /// The waits before each look for a message whose answer was lost.
    static let looks: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]

    /// The messages that need you, newest first, each time they may have changed.
    public var changed: ([KeptMessage], [UUID: End]) -> Void = { _, _ in }
    public var news: (News) -> Void = { _ in }
    /// Codex is being asked now, which can take a minute. Claude's typing never calls it.
    public var asking: (ThreadMessage) -> Void = { _ in }
    /// What didn't read, save or delete, for the log.
    public var report: (String) -> Void = { _ in }
    var pause: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// Whether `follow` runs. Off, a test calls `tend` and `check` itself.
    var follows = true

    private let paradev: Paradev
    private var courier: any Courier { paradev.courier ?? ClaudeCourier() }
    private let drafts: Drafts
    private let now: () -> Date
    private let pid: Int32
    private let alive: @Sendable (Int32) -> Bool

    /// Every message whose end isn't known: what the files say, and what couldn't be saved.
    private var kept: [UUID: KeptMessage] = [:]
    /// When it last typed a message into each workspace, and `.distantFuture` while it does: the prompt hook there runs before
    /// the typing ends. A message that's only "open" isn't a press of Open (`ActSeat.sent`).
    public private(set) var typed: [String: Date] = [:]
    /// The words of each message seen in this run, to tell your edit from the same message again.
    private var seen: [UUID: KeptMessage] = [:]
    /// Ones your Return is sending now.
    private var handling: Set<UUID> = []
    private var checking: Set<UUID> = []
    /// Ones that aren't on disk at all, and ones whose file is behind what's here, with what it said then. `tend` saves both.
    private var unsaved: Set<UUID> = []
    private var behind: [UUID: KeptMessage] = [:]
    /// Ones that arrived in this run, and those of them whose file couldn't be deleted yet.
    private var arrived: Set<UUID> = []
    private var undeleted: Set<UUID> = []
    /// When each was last asked about.
    private var looked: [UUID: Date] = [:]
    /// Bumped with each message that comes or goes, so a slow read of the folder can't bring one back.
    private var turn = 0
    private var problems: Set<String> = []
    private var following: Task<Void, Never>?
    private var looking: Task<Void, Never>?

    public convenience init(paradev: Paradev) {
        self.init(paradev: paradev, drafts: Drafts(folder: Outbox.folder))
    }

    init(paradev: Paradev, drafts: Drafts, now: @escaping () -> Date = Date.init, pid: Int32 = getpid(),
         alive: @escaping @Sendable (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }) {
        (self.paradev, self.drafts, self.now, self.pid, self.alive) = (paradev, drafts, now, pid, alive)
    }

    public var offered: [KeptMessage] {
        kept.values.filter(offers).sorted { ($0.at, $0.id.uuidString) > ($1.at, $1.id.uuidString) }
    }

    /// The attachments kept messages still need.
    public var files: Set<String> { Set(kept.values.flatMap(\.files)) }

    // MARK: Return

    /// Saves the message. Until this answers `saved` the panel must keep your words, and nothing may be asked.
    public func save(_ message: ThreadMessage) async -> Saving {
        var one = KeptMessage(message, at: now(), pid: pid)
        guard let before = seen[message.id] else { return await add(one, warned: message.warned) }
        guard !handling.contains(message.id) else { return .underway }
        if before.same(one) {
            guard kept[one.id] != nil else { return .ended(arrived.contains(one.id) ? Self.hasArrived : Self.isGone) }
            return unsaved.contains(one.id) ? await add(one, warned: message.warned) : await again(one.id, warned: message.warned)
        }
        // Other words, files or another thread make another message, which is on disk before the old one goes.
        one.id = UUID()
        if !unsaved.contains(before.id), await wentOn(before.id, warned: message.warned) { (one.state, one.why) = (.stopped, Self.hasMoved) }
        let saving = await add(one)
        if unsaved.contains(before.id) {
            forget(before.id)  // it was never on disk, and you changed the only copy
        } else if case .saved = saving, !handling.contains(before.id) {
            let (pid, at, alive) = (pid, now(), alive)
            let deleted = try? await disk { drafts in
                try drafts.delete(before.id) {
                    !$0.mayHaveArrived && $0.state != .queued && !$0.underway(pid, at, alive) && $0.state != .asked && !drafts.typing(before.id)
                }
            }
            if deleted == true { forget(before.id) }
        }
        publish()
        return saving
    }

    public static let underway = "It's being sent now, so this Return did nothing"
    public static let hasArrived = "It arrived, so there's nothing to send again. Return sends it as a new message"
    public static let hasMoved = "The message you changed may have arrived, or be on its way. Return sends this one too"
    public static let isGone = "It was sent or discarded already. Return sends it as a new message"
    nonisolated static let codexOpens = "Codex takes no messages from here, so its thread is open."
    nonisolated static let closed = "The launcher closed while it was sending this."
    static let isElsewhere = "Another copy of the launcher sent it, discarded it or is sending it"
    nonisolated static let isSending = "It's being sent now."
    nonisolated static let isChanged = "Another copy of the launcher changed it just now, so it wasn't discarded."
    static let isQueued = "Codex has it waiting, so there's nothing to send again. Return sends it as a new message"
    public static func cantSave(_ why: String) -> String { "It couldn't be saved on this Mac, so it wasn't sent: \(KeptMessage.sentence(why))" }

    /// Puts it on disk. One that has a reason to wait for your next Return is only kept.
    private func add(_ one: KeptMessage, warned: Bool = false) async -> Saving {
        handling.insert(one.id)
        set(one)
        do {
            try await disk { try $0.create(one) }
        } catch let error as POSIXError where error.code == .EEXIST {
            // `tend` saved it a moment ago.
            unsaved.remove(one.id)
            handling.remove(one.id)
            return await again(one.id, warned: warned)
        } catch {
            let why = Self.cantSave(Drafts.reason(error))
            var one = one
            (one.state, one.why) = (.stopped, why)
            handling.remove(one.id)
            unsaved.insert(one.id)
            set(one)
            publish()
            follow()
            return .failed(one.id, why)
        }
        unsaved.remove(one.id)
        guard one.state == .stopped else { return .saved(one.id) }
        handling.remove(one.id)
        publish()
        follow()
        return .failed(one.id, one.why ?? "")
    }

    /// Whether the message you changed may be in its conversation or on its way there, and you hadn't read that. The file
    /// says so, not what this launcher last read. One that can't be read may be.
    private func wentOn(_ id: UUID, warned: Bool) async -> Bool {
        let (pid, at, alive, ahead) = (pid, now(), alive, ahead(id))
        return (try? await disk { drafts in
            guard var file = try drafts.read(id) else { return true }
            ahead?.replace(&file)
            guard file.state != .queued, !file.underway(pid, at, alive), !drafts.typing(id) else { return true }
            return !warned && (file.mayHaveArrived || file.state == .asked)
        }) ?? true
    }

    /// The same message once more. One that's with its agent, or that another launcher is sending, is left alone. A claim
    /// whose launcher never said how it went becomes a question for you first, and only your next Return sends it. One that may
    /// have arrived goes only when you were `warned`: the row you pressed can be older than what another launcher saved.
    private func again(_ id: UUID, warned: Bool) async -> Saving {
        handling.insert(id)
        let (pid, at, alive) = (pid, now(), alive)
        let ahead = ahead(id)
        do {
            let (change, warns) = try await disk { drafts in
                var warns = false
                let change = try drafts.change(id) { file in
                    ahead?.replace(&file)
                    guard file.state != .queued, !file.underway(pid, at, alive), !drafts.typing(id) else { return false }
                    if file.state == .asked {
                        (file.state, file.at, file.why, file.maybe) = (.unsure, at, file.why ?? Self.closed, true)
                        return true
                    }
                    warns = file.mayHaveArrived && !warned
                    guard !warns else { return false }
                    if file.state == .unsure { file.maybe = true }
                    (file.state, file.pid, file.at, file.why) = (.draft, pid, at, nil)
                    return true
                }
                return (change, warns)
            }
            switch change {
            case .made(let one):
                behind[id] = nil
                set(one)
                guard one.state == .unsure else { return .saved(id) }
                handling.remove(id)
                publish()
                return .warned(id, one.warning ?? Self.closed)
            case .left(let one):
                handling.remove(id)
                if let ahead, one.moved(since: ahead.mine) { behind[id] = nil }
                set(one)
                publish()
                if warns { return .warned(id, one.warning ?? Self.closed) }
                return one.state == .queued ? .ended(Self.isQueued) : .underway
            case .gone:
                forget(id)
                publish()
                return .ended(arrived.contains(id) ? Self.hasArrived : Self.isGone)
            }
        } catch {
            handling.remove(id)
            return .failed(id, Self.cantSave(Drafts.reason(error)))
        }
    }

    /// Sends one that `save` saved. `message` is what the panel handed over, with the pictures still to compare.
    public func send(_ id: UUID, _ message: ThreadMessage) async -> Outcome {
        publish()
        defer {
            handling.remove(id)
            publish()
            follow()
        }
        guard let one = kept[id] else { return ending(id) }
        var typing: FileLock?
        defer { withExtendedLifetime(typing) {} }  // until how it went is saved
        var message = message
        message.id = id
        if courier.keys != nil, !one.keys.isEmpty, one.spent || one.maybe {
            // The last answer may be old.
            switch await settle(id, .press) {
            case .arrived: return .arrived
            case .queued: return .queued
            case .gone: return ending(id)
            case .silent: return await stop(id, "No answer from \(message.mac.label).")
            // You pressed Return on "Not sent", with no word that it may arrive twice. The next one is past that.
            case .unsure where !one.maybe && paradev.hosts.mac(hostId: one.hostId) != nil:
                return await stop(id, "\(message.mac.label) can't tell what became of it.", maybe: true)
            case .lost, .unsure: break
            }
        }
        do {
            guard paradev.hosts.mac(hostId: one.hostId) != nil else {
                if paradev.hosts.isLearning { throw ParadevError("ParaDev hasn't listed this Mac's workspaces yet; try again in a moment") }
                throw ParadevError("\(one.macName) isn't one of your Macs now; send it to another thread, or discard it")
            }
            func opens() async -> Outcome {
                guard case .kept(let one) = await stop(id, Self.codexOpens) else { return ending(id) }
                return .opens(one)
            }
            // Its thread opens whether or not a Codex still runs there.
            if one.agent == .codex, courier.keys == nil { return await opens() }
            let (agent, terminal) = try await paradev.agent(for: message, one.agent)
            guard try await claim(id, for: .draft, { ($0.agent, $0.terminal) = (agent, terminal) }) != nil else { return ending(id) }
            if agent == .codex, courier.keys == nil { return await opens() }
            guard try await place(id, message, agent, terminal) else { return ending(id) }
            switch agent {
            case .codex:
                guard let keys = courier.keys else { return ending(id) }
                return try await ask(id, message, agent, terminal, keys)
            case .claude:
                // Claude only: it's typed from here, with no key to ask about.
                guard let claimed = try await claim(id, typing: true) else { return ending(id) }
                typing = claimed.typing
                typed[message.workspaceId] = .distantFuture
                defer { typed[message.workspaceId] = now() }
                try await courier.type(message, to: terminal, holding: claimed.typing?.file, with: paradev) {
                    guard try await self.place(id, message, agent, terminal) else { throw ParadevError(Self.isElsewhere) }
                }
                await end(id)
                return .sent
            }
        } catch let error as UnconfirmedSend {
            report("Claude may have it: \(error.reason)")
            return await stop(id, "Fleet didn't hear whether Claude got it.", maybe: true)
        } catch {
            return await stop(id, error.localizedDescription)
        }
    }

    /// Finds which conversation is open there and saves it, before any file is copied: the message is for the one you saw as
    /// you wrote, so one that terminal went to after your Return isn't saved. With one saved, it finds whether that's still
    /// there. False when the message is gone or another launcher's. Throws on anything but a clear yes, no answer included.
    private func place(_ id: UUID, _ message: ThreadMessage, _ agent: ThreadAgent, _ terminal: String) async throws -> Bool {
        guard let one = kept[id] else { return false }
        // Codex's ask names it, and its Mac refuses another.
        if agent == .codex, one.session != nil { return true }
        let session = try await courier.conversation(for: one, agent, terminal, on: message.mac, with: paradev)
        if one.session != nil { return true }
        return try await claim(id, for: .draft) { $0.session = session } != nil
    }

    /// Asks the message's Mac once, with a key that's on disk first. Throws only while nothing was asked.
    private func ask(_ id: UUID, _ message: ThreadMessage, _ agent: ThreadAgent, _ terminal: String, _ keys: any KeyedSends) async throws -> Outcome {
        guard let one = kept[id] else { return ending(id) }
        let files = await SamePicture.removeCopies(from: message.attachments, unchecked: message.unchecked)
        // This try's own, so one that comes too late takes nothing from another's. A new folder makes new words, and so a new key.
        let folder = paradev.copyFolder(for: files, on: message.mac)
        func clear() async { if let folder { await paradev.removeCopies(folder, of: files, on: message.mac) } }
        let claimed: Claim
        do {
            let paths = try await paradev.copy(files, to: folder, on: message.mac)
            let had = folder == nil ? one.words : nil, words = had ?? Paradev.words(message.text, paths: paths, for: agent)
            guard let made = try await claim(id, { file in
                file.words = words
                file.files = files.map(\.path)
                if file.keys.isEmpty || file.spent || folder != nil { file.keys.append(file.at) }  // from Return, not the copies
                file.spent = false
            }) else {
                await clear()
                return ending(id)
            }
            claimed = made
        } catch {
            await clear()
            throw error
        }
        let asked = claimed.message
        asking(message)
        let answer = await keys.send(asked, to: agent, first: claimed.keyed, on: message.mac, with: paradev)
        looked[id] = now()

        let session = answer?.session, why = answer?.why
        func hear(_ edit: @escaping @Sendable (inout KeptMessage) -> Void) async -> KeptMessage? {
            await record(id) { file in
                guard file.state == .asked, file.keys == asked.keys else { return false }
                if file.session == nil { file.session = session }
                edit(&file)
                return true
            }
        }
        switch answer?.word {
        case "arrived"?:
            await end(id)
            return .sent
        case "sent"?, "queued"?:
            let at = now()
            return await hear { ($0.state, $0.at, $0.why) = (.queued, at, nil) } == nil ? ending(id) : .sent
        case "lost"?:
            return await stop(id, why, spent: true, session: session)
        case _? where answer?.unused == true:
            await clear()
            return await stop(id, why, session: session)
        default:
            // The ask may still run there. `settle` waits for it, and a key it finds unused can't send any more.
            guard await hear({ $0.why = why }) != nil else { return ending(id) }
            for (n, wait) in Self.looks.enumerated() {
                await pause(wait)
                switch await settle(id, .answer(last: n == Self.looks.count - 1)) {
                case .arrived, .queued: return .sent
                case .gone: return ending(id)
                case .lost: return kept[id].map(Outcome.kept) ?? ending(id)
                case .silent, .unsure: continue
                }
            }
            return kept[id].map(Outcome.kept) ?? ending(id)
        }
    }

    nonisolated private struct Claim: Sendable {
        var message: KeptMessage
        /// This save made its newest key, so nothing was asked with that yet.
        var keyed = false
        var typing: FileLock?
    }

    /// A save on the way to sending it: the last one before anything is asked or typed, or with `.draft` an earlier one of
    /// what's known so far. nil when the file is gone or another launcher has it since, and then nothing may be sent. One
    /// that will be typed gets the right to that in the same step.
    private func claim(_ id: UUID, for state: KeptMessage.State = .asked, typing: Bool = false,
                       _ edit: @escaping @Sendable (inout KeptMessage) -> Void = { _ in }) async throws -> Claim? {
        let (pid, at) = (pid, now())
        do {
            let (change, keyed, lock) = try await disk { drafts in
                var keyed = false, lock: FileLock?
                let change = try drafts.change(id) { file in
                    guard file.state == .draft, file.pid == pid else { return false }
                    if typing {
                        lock = try drafts.startTyping(id)
                        guard lock != nil else { return false }
                    }
                    let keys = file.keys.count
                    edit(&file)
                    keyed = file.keys.count > keys
                    if state != .draft { (file.state, file.at) = (state, at) }
                    return true
                }
                return (change, keyed, lock)
            }
            switch change {
            case .made(let one):
                set(one)
                return Claim(message: one, keyed: keyed, typing: lock)
            case .left(let one):
                set(one)
                guard typing, one.state == .draft, one.pid == pid else { return nil }
                throw ParadevError("An earlier try may still be typing it; open the thread to look")
            case .gone:
                forget(id)
                return nil
            }
        } catch let error as ParadevError {
            throw error
        } catch {
            throw ParadevError(Self.cantSave(Drafts.reason(error)))
        }
    }

    /// Notes that the last try didn't go. An earlier one that may have arrived keeps the message's question.
    private func stop(_ id: UUID, _ why: String?, maybe: Bool = false, spent: Bool = false, session: String? = nil) async -> Outcome {
        let (at, pid) = (now(), pid)
        let one = await record(id) { file in
            guard file.pid == pid, file.state == .draft || file.state == .asked else { return false }
            if file.session == nil { file.session = session }
            file.maybe = file.maybe || maybe
            file.spent = file.spent || spent
            (file.state, file.at, file.why) = (file.maybe ? .unsure : .stopped, at, why)
            return true
        }
        // Another launcher tried it meanwhile, so how that went is its to say.
        guard let one, one.pid == pid else { return ending(id) }
        return .kept(one)
    }

    private func ending(_ id: UUID) -> Outcome { arrived.contains(id) ? .arrived : .gone }

    // MARK: Looks

    private enum Look: Equatable {
        /// Return was pressed again, and the last answer may be old.
        case press
        /// The ask's own answer was lost.
        case answer(last: Bool)
        case later
    }

    private enum Found { case arrived, queued, lost, unsure, silent, gone }

    /// Asks what became of every key, since any of them may have sent it, and saves what that says. It sends nothing, and
    /// a key its Mac never saw can't send from then on.
    private func settle(_ id: UUID, _ look: Look) async -> Found {
        guard let keys = courier.keys, let one = kept[id], !one.keys.isEmpty, one.terminal != nil, let mac = paradev.hosts.mac(hostId: one.hostId) else { return .unsure }
        looked[id] = now()
        var found = Found.lost, why: String?, named: String?
        asks: for n in 1...one.keys.count {
            let answer = await keys.settle(one, key: n, on: mac, with: paradev)
            looked[id] = now()
            named = named ?? answer?.session
            switch answer?.word {
            case nil:
                (found, why) = (.silent, "No answer from \(mac.label).")
                break asks
            case "arrived"?:
                guard kept[id] != nil else { return .gone }
                await end(id)
                return .arrived
            case "queued"?, "sent"?:
                found = .queued
            case "lost"?:
                if found == .lost, let answer, !answer.neverCame { why = answer.why }
            default:
                if found != .queued { (found, why) = (.unsure, "\(mac.label) can't tell what became of it.") }
            }
        }
        let result = found, said = why, session = named, at = now(), unsent = "It never got to \(mac.label)."
        let new = await record(id) { file in
            // Before the next key: that one is for the same conversation.
            let named = file.session == nil && session != nil
            if named { file.session = session }
            // Your press, or another launcher, may have moved it on since.
            guard file.state == one.state, file.keys == one.keys, file.pid == one.pid else { return named }
            switch (result, look) {
            case (.queued, _):
                guard file.state != .queued else { return named }
                (file.state, file.at, file.why, file.maybe) = (.queued, at, nil, false)
            case (.lost, .press):
                (file.spent, file.maybe) = (true, false)
            case (.unsure, .press):
                (file.spent, file.maybe) = (true, true)
            case (.lost, _):
                guard file.state != .stopped else { return named }
                (file.state, file.at, file.why) = (.stopped, at, said ?? file.why ?? unsent)
                (file.spent, file.maybe) = (true, false)
            case (_, .answer(last: true)):
                (file.state, file.at, file.why, file.maybe) = (.unsure, at, file.why ?? said, true)
            case (_, .later) where file.state == .asked:
                (file.state, file.at, file.why, file.maybe) = (.unsure, at, file.why ?? said, true)
            case (.unsure, .later) where file.state == .queued && at.timeIntervalSince(file.at) >= Self.waits:
                (file.state, file.at, file.why, file.maybe) = (.unsure, at, "Codex took it, and \(mac.label) can't find it now.", true)
            default:
                return named
            }
            return true
        }
        return new == nil ? .gone : found
    }

    /// Looks for each message whose end isn't known, less often as it ages.
    func check() async {
        await withTaskGroup(of: Void.self) { group in
            for one in kept.values where due(one) {
                group.addTask { await self.look(one.id) }
            }
        }
    }

    private func look(_ id: UUID) async {
        guard let one = kept[id], !handling.contains(id), checking.insert(id).inserted else { return }
        defer { checking.remove(id) }
        let before = offers(one)
        if !asks(one) {
            let drafts = drafts, at = now(), why = one.keys.isEmpty || courier.keys == nil ? Self.closed : "\(one.macName) isn't one of your Macs now."
            _ = await record(id) { file in
                guard file.state == .asked, file.pid == one.pid, !drafts.typing(id) else { return false }
                (file.state, file.at, file.why, file.maybe) = (.unsure, at, why, true)
                return true
            }
        } else {
            _ = await settle(id, .later)
        }
        // A press made meanwhile has its own answer.
        guard !handling.contains(id) else { return }
        let after = kept[id].flatMap { offers($0) ? $0 : nil }
        publish()
        if before, after == nil {
            // One you only saw waiting was sent, as you were told.
            if arrived.contains(id) { if !one.waiting { news(.arrived(one)) } } else if kept[id] != nil { news(.queued(one)) }
        } else if let after, !after.waiting, !before || one.waiting {
            news(.kept(after))
        }
    }

    /// Whether its Mac can say what became of it.
    private func asks(_ one: KeptMessage) -> Bool {
        courier.keys != nil && !one.keys.isEmpty && paradev.hosts.mac(hostId: one.hostId) != nil
    }

    private func due(_ one: KeptMessage) -> Bool {
        guard !handling.contains(one.id), !checking.contains(one.id), !unsaved.contains(one.id) else { return false }
        if !one.hostId.isEmpty, paradev.hosts.isLearning { return false }
        switch one.state {
        case .draft: return false
        case .asked: return !one.underway(pid, now(), alive)
        case .queued, .unsure: if !asks(one) { return false }
        // One Codex lost can still turn up in the conversation for a while.
        case .stopped: if courier.keys == nil || !one.spent || now().timeIntervalSince(one.at) >= Self.waits { return false }
        }
        guard let last = looked[one.id] else { return true }
        return now().timeIntervalSince(last) >= min(600, max(5, now().timeIntervalSince(one.at) / 4))
    }

    // MARK: The list

    /// Reads the folder and starts looking after what's in it. True when every message in it could be read.
    @discardableResult
    public func refresh() async -> Bool {
        let whole = await tend()
        follow()
        return whole
    }

    /// Goes on while a message is kept: saves what couldn't be, reads what other launchers did, and looks for the ones
    /// whose end isn't known.
    private func follow() {
        guard follows, following == nil, !kept.isEmpty || !undeleted.isEmpty else { return }
        following = Task { [weak self] in
            while let self, !self.kept.isEmpty || !self.undeleted.isEmpty {
                if self.looking == nil {
                    self.looking = Task {
                        await self.check()
                        self.looking = nil
                    }
                }
                await self.pause(.seconds(5))
                await self.tend()
            }
            self?.following = nil
        }
    }

    @discardableResult
    func tend() async -> Bool {
        for id in unsaved where !handling.contains(id) {
            guard let one = kept[id], (try? await disk { try $0.create(one) }) != nil else { continue }
            // You may have discarded it, or changed it, while it was saved. Another launcher may have it since, as in `discard`.
            if kept[id] == nil {
                let (pid, at, alive) = (pid, now(), alive)
                _ = try? await disk { drafts in try drafts.delete(id) { !$0.underway(pid, at, alive) && !drafts.typing(id) } }
            }
            if !handling.contains(id) { unsaved.remove(id) }
        }
        for id in Array(behind.keys) where !handling.contains(id) { _ = await record(id) { _ in true } }
        for id in undeleted where (try? await disk { try $0.delete(id) }) != nil { undeleted.remove(id) }

        let began = turn
        guard let loaded = try? await disk({ $0.load() }) else { return false }
        for problem in loaded.unread.map({ "Kept message \($0) can't be read" }) + (loaded.failure.map { ["Kept messages can't be read: \($0)"] } ?? [])
        where problems.insert(problem).inserted { report(problem) }
        // Something came or went during the read, which the next one sees.
        guard began == turn else { return loaded.whole }
        for one in loaded.messages where !handling.contains(one.id) && behind[one.id] == nil && !undeleted.contains(one.id) { set(one) }
        if loaded.failure == nil {
            let there = Set(loaded.messages.map(\.id)).union(loaded.unread.compactMap { UUID(uuidString: String($0.prefix(36))) })
            for id in kept.keys where !there.contains(id) && !unsaved.contains(id) && !handling.contains(id) { forget(id) }
        }
        publish()
        return loaded.whole
    }

    /// Forgets one once its file is gone. Otherwise it stays, and this says why. What the file says under its lock decides:
    /// it stays while another launcher sends it, or when it went another step since the `row` you pressed was drawn.
    public func discard(_ row: KeptMessage) async -> String? {
        let id = row.id
        guard !handling.contains(id) else { return Self.isSending }
        if !unsaved.contains(id) {
            let (pid, at, alive, ahead) = (pid, now(), alive, ahead(id))
            do {
                let taken = try await disk { drafts in
                    var why: String?
                    try drafts.delete(id) { file in
                        var file = file
                        ahead?.replace(&file)
                        if file.underway(pid, at, alive) || drafts.typing(id) {
                            why = Self.isSending
                        } else if file.moved(since: row) {
                            why = Self.isChanged
                        }
                        return why == nil
                    }
                    return why
                }
                if let taken {
                    await tend()  // so the row says what the file does
                    return taken
                }
            } catch {
                let why = KeptMessage.sentence(Drafts.reason(error))
                report("Couldn't discard a message: \(why)")
                return why
            }
        }
        forget(id)
        publish()
        return nil
    }

    private func offers(_ one: KeptMessage) -> Bool {
        guard !handling.contains(one.id) else { return false }
        return switch one.state {
        case .stopped, .unsure: true
        case .draft: !one.underway(pid, now(), alive)
        case .queued: now().timeIntervalSince(one.at) >= Self.waits
        case .asked: false
        }
    }

    private func publish() {
        var ends = Dictionary(uniqueKeysWithValues: arrived.map { ($0, End.arrived) })
        for one in kept.values where one.state == .queued && !handling.contains(one.id) { ends[one.id] = .queued }
        changed(offered, ends)
    }

    // MARK: Changes

    private func set(_ one: KeptMessage) {
        if kept[one.id] == nil { turn += 1 }
        kept[one.id] = one
        seen[one.id] = one
    }

    private func forget(_ id: UUID) {
        guard kept.removeValue(forKey: id) != nil else { return }
        turn += 1
        unsaved.remove(id)
        behind[id] = nil
    }

    /// The conversation has it. A file that can't be deleted now goes later, and shows no row meanwhile.
    private func end(_ id: UUID) async {
        arrived.insert(id)
        forget(id)
        do {
            try await disk { try $0.delete(id) }
        } catch {
            undeleted.insert(id)
            report("Couldn't remove a sent message's file: \(Drafts.reason(error))")
        }
    }

    /// What's here of a message whose file couldn't take it. It goes over the file only while that says what it said then:
    /// another launcher may have taken the message up since.
    nonisolated private struct Ahead: Sendable {
        var mine: KeptMessage, was: KeptMessage
        func replace(_ file: inout KeptMessage) { if !file.moved(since: was) { file = mine } }
    }

    private func ahead(_ id: UUID) -> Ahead? {
        guard let was = behind[id], let mine = kept[id] else { return nil }
        return Ahead(mine: mine, was: was)
    }

    /// Edits the message on disk, or only here while the disk refuses. nil when it's gone, and then it stays gone.
    private func record(_ id: UUID, _ edit: @escaping @Sendable (inout KeptMessage) -> Bool) async -> KeptMessage? {
        let ahead = ahead(id)
        do {
            switch try await disk({ drafts in
                try drafts.change(id) { file in
                    ahead?.replace(&file)
                    return edit(&file)
                }
            }) {
            case .made(let one):
                guard kept[id] != nil else { return nil }
                behind[id] = nil
                set(one)
                return one
            case .left(let one):
                guard kept[id] != nil else { return nil }
                if let ahead, one.moved(since: ahead.mine) { behind[id] = nil }
                set(one)
                return one
            case .gone:
                forget(id)
                return nil
            }
        } catch {
            guard var one = kept[id] else { return nil }
            let was = one
            guard edit(&one) else { return one }
            if behind[id] == nil {
                behind[id] = was
                report("Couldn't save a message: \(Drafts.reason(error))")
            }
            set(one)
            return one
        }
    }

    /// Off the main thread, so a slow disk holds only what waits for it.
    @discardableResult
    private func disk<T: Sendable>(_ work: @escaping @Sendable (Drafts) throws -> T) async throws -> T {
        let drafts = drafts
        return try await Task.detached(priority: .userInitiated) { try work(drafts) }.value
    }
}

extension KeptMessage {
    /// A launcher that lives is sending it: `pid`, this one, says so itself (`Outbox.handling`).
    nonisolated func underway(_ pid: Int32, _ now: Date, _ alive: (Int32) -> Bool) -> Bool {
        (state == .draft || state == .asked) && self.pid != pid && now.timeIntervalSince(at) < Outbox.abandoned && alive(self.pid)
    }

    /// Whether a launcher took it another step since it said `was`. Times are left out, since a file rounds them.
    nonisolated func moved(since was: KeptMessage) -> Bool {
        (state, pid, keys.count, spent, maybe) != (was.state, was.pid, was.keys.count, was.spent, was.maybe)
    }
}

/// `--messages-fixture <json>`: a made-up queue's kept messages, for `--snapshot`.
nonisolated public struct MessagesFixture: Decodable, Sendable {
    struct Message: Decodable, Sendable {
        /// The workspace's id in the same file's queue.
        var workspace: String
        var text: String
        var state: KeptMessage.State
        /// As you'd read it.
        var why: String?
        var minutesAgo: Double

        enum CodingKeys: String, CodingKey { case workspace, text, state, why, minutesAgo = "minutes_ago" }
    }

    var messages: [Message]

    public func kept(_ queue: QueueFixture, hosts: Hosts, now: Date) -> [KeptMessage] {
        messages.compactMap { made in
            guard let entry = queue.workspaces.first(where: { $0.id == made.workspace }) else { return nil }
            let mac = hosts.all.first { $0.answers(to: entry.mac) } ?? hosts.here
            var name = Priority.of(name: entry.name).rest
            for icon in Stage.icons.keys where name.hasPrefix(icon) { name = String(name.dropFirst(icon.count)).trimmingCharacters(in: .whitespaces) }
            var one = KeptMessage(ThreadMessage(workspaceId: entry.id, name: name, mac: mac, text: made.text),
                                  at: now.addingTimeInterval(-made.minutesAgo * 60))
            (one.state, one.agent, one.why) = (made.state, .codex, made.why)
            return one
        }
    }
}
