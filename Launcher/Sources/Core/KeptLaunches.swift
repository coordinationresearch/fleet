import Foundation

/// The sessions you started that aren't known to be there yet. Each is one file from your
/// Return until ParaDev says its workspace is there: a `KeptMessage` with no workspace, in a folder of its own. One that
/// fails, or whose launcher ended first, gets a row. Nothing here starts a session again.
public final class KeptLaunches {
    public static let folder = Outbox.folder.deletingLastPathComponent().appendingPathComponent("launches")

    /// The ones with a row may have changed.
    public var changed: () -> Void = {}
    /// One you just started has a row now.
    public var failed: (KeptMessage) -> Void = { _ in }
    /// Why your Return on one you brought back started nothing.
    public var refused: (String) -> Void = { _ in }
    /// What didn't read, save or delete, for the log.
    public var report: (String) -> Void = { _ in }

    private let drafts: Drafts
    private let now: () -> Date
    private let pid: Int32
    private let alive: @Sendable (Int32) -> Bool

    /// The ones with a row.
    private var kept: [UUID: KeptMessage] = [:] {
        didSet { seen.merge(kept) { $1 } }
    }
    /// Each that ever had a row here, as you last saw it. You can still have one in the field when its row is gone.
    private var seen: [UUID: KeptMessage] = [:]
    /// The ones this launcher is starting.
    private var starting: [UUID: KeptMessage] = [:]
    /// Failed ones that aren't on disk, and ended ones whose file couldn't be deleted.
    private var unsaved: Set<UUID> = [], ended: Set<UUID> = []
    /// The ones you discarded, which a save still on its way mustn't bring back.
    private var discarded: Set<UUID> = []
    /// What the files need, the ones another launcher is starting included.
    private var attached: Set<String> = []
    /// Bumped with each change here, so a slow read of the folder can't undo one.
    private var turn = 0
    private var problems: Set<String> = []

    public convenience init() { self.init(drafts: Drafts(folder: KeptLaunches.folder)) }

    init(drafts: Drafts, now: @escaping () -> Date = Date.init, pid: Int32 = getpid(),
         alive: @escaping @Sendable (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }) {
        (self.drafts, self.now, self.pid, self.alive) = (drafts, now, pid, alive)
    }

    public var offered: [KeptMessage] { Array(kept.values) }

    /// The attachments they still need.
    public var files: Set<String> { attached.union((Array(kept.values) + Array(starting.values)).flatMap(\.files)) }

    /// You pressed Return. ParaDev isn't asked until `creating`, so a launcher that ends before that surely started nothing.
    /// False when it mustn't start: the save failed, or another launcher has this prompt.
    public func begin(_ one: KeptMessage) async -> Bool {
        var one = one
        // An earlier try that may have started one still may have. `one` says what you had read, which a row changed since
        // hasn't.
        let last = seen[one.id], warned = one.mayHaveArrived
        (one.state, one.why, one.at, one.pid) = (.draft, nil, now(), pid)
        one.maybe = warned
        // One you brought back has a file, unless its save failed. Without one, another launcher started or discarded it.
        let again = last != nil && unsaved.remove(one.id) == nil
        turn += 1
        starting[one.id] = one
        kept[one.id] = nil
        changed()
        let (id, draft, at, pid, alive) = (one.id, one, one.at, pid, alive)
        let taken: Refusal?
        do {
            taken = try await disk { drafts in
                switch try drafts.change(id, { file in
                    // Another that ended while it asked ParaDev may have started it.
                    guard !file.underway(pid, at, alive),
                          warned || !(file.mayHaveArrived || file.state == .asked && file.pid != pid) else { return false }
                    file = draft
                    return true
                }) {
                case .made: return nil
                case .left(let file): return file.underway(pid, at, alive) ? .elsewhere : .maybe
                case .gone where again: return .gone
                case .gone:
                    try drafts.create(draft)
                    return nil
                }
            }
        } catch {
            report("A session's prompt couldn't be saved: \(Drafts.reason(error))")
            await fail(id, Self.unsavedReason, surely: true)
            return false
        }
        turn += 1
        guard let taken else { return true }
        starting[id] = nil
        // Words you changed are only here, so they get a row of their own.
        if let last, (last.text, last.files) != (one.text, one.files) {
            var words = one
            (words.id, words.maybe) = (UUID(), taken != .gone)
            starting[words.id] = words
            await fail(words.id, taken.rawValue, surely: true)
        } else {
            await refresh()
            refused(taken.rawValue)
        }
        return false
    }

    /// Why a Return on one you brought back starts nothing.
    private enum Refusal: String {
        case elsewhere = "Another copy of the launcher is starting it now."
        case maybe = "Another copy of the launcher tried it meanwhile, and it may have started."
        case gone = "Another copy of the launcher started or discarded it meanwhile."
    }

    private static let unsavedReason = "It couldn't be saved on this Mac, so it wasn't started."

    /// ParaDev is asked next, so from here the session may be there whatever is heard. False when that couldn't be saved:
    /// the file would later say wrongly that nothing was asked, so nothing may be.
    public func creating(_ id: UUID, _ plan: LaunchPlan) async -> Bool {
        guard let draft = starting[id] else { return false }
        var one = draft
        (one.state, one.name, one.hostId, one.macName) = (.asked, plan.target.label, plan.mac.hostId, plan.mac.label)
        // Another try could find another project, and then the row would name the wrong one.
        if draft.name == LauncherModel.unnamed { one.text = "@\(plan.target.projectId == nil ? "scratch" : plan.target.label) " + draft.text }
        starting[id] = one
        if await write(one) { return true }
        starting[id] = draft
        await fail(id, Self.unsavedReason, surely: true)
        return false
    }

    /// The session is there, or a dry run ended.
    public func done(_ id: UUID) async {
        starting[id] = nil
        ended.insert(id)
        await delete(id)
        turn += 1  // a read from before the delete still has it
    }

    /// It has a row now. `surely` says ParaDev did nothing.
    public func fail(_ id: UUID, _ why: String, surely: Bool) async {
        guard var one = starting[id] else { return }
        (one.state, one.why, one.at) = (surely ? .stopped : .unsure, why, now())
        turn += 1
        starting[id] = nil
        kept[id] = one
        // Until the file says so, a read of the folder can't take the row away.
        unsaved.insert(id)
        await save(one)
        turn += 1
        changed()
        failed(one)
    }

    /// Deletes the one `row` showed, unless another launcher starts it now or changed it since. nil, or why it's still there.
    public func discard(_ row: KeptMessage) async -> String? {
        let id = row.id
        guard starting[id] == nil else { return Self.isStarting }
        let (pid, at, alive, mine) = (pid, now(), alive, unsaved.contains(id))  // an unsaved row is newer than its file
        do {
            let why: String? = try await disk { drafts in
                var why: String?
                try drafts.delete(id) { file in
                    if file.underway(pid, at, alive) {
                        why = Self.isStarting
                    } else if !mine, (file.text, file.files) != (row.text, row.files)
                                || (file.mayHaveArrived || file.state == .asked) && !row.mayHaveArrived {
                        why = Outbox.isChanged
                    }
                    return why == nil
                }
                return why
            }
            if let why {
                await refresh()  // so the row says what the file does
                return why
            }
        } catch {
            return KeptMessage.sentence(Drafts.reason(error))
        }
        turn += 1
        discarded.insert(id)
        unsaved.remove(id)
        kept[id] = nil
        changed()
        return nil
    }

    /// Reads what every launcher left. False when something there didn't read, so old attachments have to stay.
    @discardableResult
    public func refresh() async -> Bool {
        for id in ended { await delete(id) }
        for id in unsaved { if let one = kept[id] { await save(one) } }
        let began = turn
        guard let loaded = try? await disk({ $0.load() }) else { return false }
        for problem in loaded.unread.map({ "Kept session \($0) can't be read" }) + (loaded.failure.map { ["Kept sessions can't be read: \($0)"] } ?? [])
        where problems.insert(problem).inserted { report(problem) }
        guard began == turn else { return false }
        attached = Set(loaded.messages.flatMap(\.files))
        var read = kept.filter { unsaved.contains($0.key) }
        for var one in loaded.messages where starting[one.id] == nil && !unsaved.contains(one.id) && !ended.contains(one.id) && !one.underway(pid, now(), alive) {
            // Its launcher ended before it could say.
            switch one.state {
            case .draft: (one.state, one.why) = (.stopped, "The launcher closed before the session was started.")
            case .asked: (one.state, one.why) = (.unsure, "The launcher closed while the session was starting.")
            default: break
            }
            read[one.id] = one
        }
        if read != kept {
            kept = read
            changed()
        }
        return loaded.whole
    }

    nonisolated private static let isStarting = "It's being started now."

    /// Saves one with a row. A save that waited while you discarded it made its file again, so that goes too.
    private func save(_ one: KeptMessage) async {
        if await write(one) { unsaved.remove(one.id) }
        if discarded.contains(one.id) { await delete(one.id) }
    }

    /// The words as they are now, over what the file said, unless another launcher starts it now.
    @discardableResult
    private func write(_ one: KeptMessage) async -> Bool {
        let (pid, at, alive) = (pid, now(), alive)
        do {
            return try await disk { drafts in
                switch try drafts.change(one.id, { file in
                    guard !file.underway(pid, at, alive) else { return false }
                    file = one
                    return true
                }) {
                case .made: return true
                case .left: return false
                case .gone:
                    try drafts.create(one)
                    return true
                }
            }
        } catch {
            report("A session's prompt couldn't be saved: \(Drafts.reason(error))")
            return false
        }
    }

    private func delete(_ id: UUID) async {
        do {
            try await disk { drafts in try drafts.delete(id) }
            ended.remove(id)
        } catch {
            ended.insert(id)
            report("A session's prompt couldn't be deleted: \(Drafts.reason(error))")
        }
    }

    /// Off the main thread, so a slow disk holds only what waits for it.
    @discardableResult
    private func disk<T: Sendable>(_ work: @escaping @Sendable (Drafts) throws -> T) async throws -> T {
        let drafts = drafts
        return try await Task.detached(priority: .userInitiated) { try work(drafts) }.value
    }
}
