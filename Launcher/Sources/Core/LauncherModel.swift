import Foundation
import Observation

nonisolated public struct Row: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The best project for the prompt so far. It leads the list, so Return uses it.
        case auto
        /// A project or the scratch session. Return starts it on the routed Mac.
        case target(Target)
        case start(Target, Agent, Mac)
        case open(workspaceId: String, name: String, mac: Mac)
        /// While "@Ga" is typed: Return, Tab, or Cmd+number completes it to "@Garden ".
        case complete(Mentioned)
        /// A workspace in the queue. Return opens it, ⌘Return takes the recommendation, Right shows its actions.
        case queue(QueueItem)
        /// A queue item's actions.
        case reply(QueueItem)
        case take(QueueItem)
        case compactBuild(QueueItem)
        case openPage(QueueItem)
        /// Opens the item's prepared action, as ⌃⌥O does in its workspace.
        case openAction(QueueItem)
        /// Sets the item's priority mark; nil clears it.
        case priority(QueueItem, Priority?)
        /// In the reply field: Return sends the typed reply.
        case sendReply(QueueItem)
        /// A thread Jump to found. Return opens it, ⌘Return writes it a message.
        case jumpTo(QueueItem)
        /// In the message field: Return sends the message to the thread's agent.
        case sendMessage(QueueItem)
        /// A reply that didn't go in, whose question isn't there to answer any more. Return copies your words.
        case unsent(KeptPress)
        /// A message that needs you. Return brings it back into the field, or opens the thread of one Codex has.
        case kept(KeptMessage)
        /// In its menu: deletes it.
        case discard(KeptMessage)
    }

    /// Your own words, back with you: another row that takes its place is one you haven't read.
    var isKept: Bool { if case .kept = kind { true } else if case .unsent = kind { true } else { false } }

    public var id: String
    public var title: String
    /// Short trailing text, such as "57m ago" or "0.5/core".
    public var detail: String
    public var symbol: String
    public var kind: Kind
    /// The Mac the row's session is on, drawn as its icon at the right.
    public var mac: Mac? = nil
    /// A key that does the same from elsewhere, drawn as keycaps before the detail.
    public var keys: String? = nil
    /// Where a thread's messages have the typed words, when its name doesn't.
    public var snippet: ThreadSnippet? = nil
}

/// A key and what it does, as "tab" and "jump to".
nonisolated public struct KeyHint: Hashable, Sendable {
    public var keys: String
    public var label: String

    public init(_ keys: String, _ label: String) {
        self.keys = keys
        self.label = label
    }
}

/// What an "@" names: where the session runs, or the agent that runs it; or the model or mark a "/" names. Either names a Mac.
nonisolated public enum Mentioned: Hashable, Sendable {
    case target(Target)
    case agent(Agent)
    case model(ModelPick)
    /// The mark the session starts with ("/Urgent" or "/Important").
    case priority(Priority)
    /// The Mac the session starts on, over the load rule's pick ("@Shed" or "/Attic").
    case mac(Mac)
}

/// An "@Name", "/Model" or "@Mac" in the field.
nonisolated public struct Mention: Equatable, Sendable {
    public var picked: Mentioned
    /// From the "@" to the end of the name, in UTF-16 units.
    public var range: NSRange
}

nonisolated public enum Level: Hashable, Sendable {
    case top
    /// The sub-actions of one project row, opened with Right.
    case actions(Target)
    /// A queue item's actions, opened with Right.
    case item(QueueItem)
    /// The field holds a reply to the item's question.
    case reply(QueueItem)
    /// Jump to, opened with Tab: the field describes a thread and the rows are the threads that fit.
    case jump
    /// The field holds a message for the thread's agent, opened with ⌘Return in Jump to.
    case message(QueueItem)
    /// A kept message's actions, opened with Right.
    case kept(KeptMessage)
}

nonisolated public enum Key: Equatable, Sendable {
    /// ⌘Return on a new-session row opens the session it starts.
    case up, down, enter, commandEnter, right, left, escape, tab
    /// ⌘D, which starts a Decisions call from the queue.
    case call
    /// ⌘R, which puts "route:" before what's typed or takes it off.
    case route
    /// Cmd+1 to 9, as 1 to 9.
    case number(Int)
}

/// What the panel does after a key press.
nonisolated public enum Effect: Equatable, Sendable {
    case stay
    case close
    case launch(LaunchPlan)
    case open(workspaceId: String, mac: Mac)
    /// Brings an archived thread back to the sidebar and opens it.
    case restore(workspaceId: String, mac: Mac)
    /// A press on a question, sent through the Inbox.
    case answer(Answer)
    /// Puts your unsent reply's words on the clipboard. `LauncherModel.copied` hears whether they got there.
    case copy(KeptPress)
    case openPage(workspaceId: String, slug: String?, mac: Mac)
    /// Opens the workspace's prepared action through `act run`, only while the record the row showed
    /// (`actionId`) is still its action.
    case openAction(workspaceId: String, mac: Mac, actionId: String?)
    /// Runs the stage hook's `priority` command on the workspace's Mac; nil is "normal".
    case priority(workspaceId: String, level: Priority?, mac: Mac)
    /// Saves a message, then sends it to a thread's agent.
    case message(ThreadMessage)
    /// Deletes a kept message.
    case discard(KeptMessage)
    /// Starts a Decisions call with these questions, in the panel's order.
    case call([String])
    /// Ends this call, ringing or live, and no later one.
    case endCall(String)
}

/// The launcher's state and key handling. The panel draws it and acts on the effects it returns.
@Observable
public final class LauncherModel {
    public let hosts: Hosts
    public var here: Mac { hosts.here }
    public private(set) var projects: [Project] = []
    /// Whether this Mac's list has read, so an empty one means no projects.
    private var projectsRead = false
    /// What this Mac's last project list said is missing.
    private var blocked: Setup?
    /// What its last workspace list said is missing, which can fail while the projects read.
    private var listBlocked: Setup?
    /// What you have to do in ParaDev first. Only on an only Mac: with more, the others' lists still answer.
    public var setup: Setup? {
        guard hosts.isOne else { return nil }
        return blocked ?? listBlocked ?? (projectsRead && projects.isEmpty ? .noProjects : nil)
    }
    /// An only Mac without the stage hook, which gives each workspace its stage. Looked for at each opening and refresh.
    private var hookMissing = false
    private func findHook() { hookMissing = hosts.isOne && transcripts?.missing == true }
    /// `setup` where the panel says it: over the list and under the empty field, and in Jump to when no thread can be read.
    /// ↓ asks for the queue, so there the missing hook goes before missing projects.
    public var setupShown: Setup? {
        switch level {
        case .top: hookMissing && setup?.blocks != true && untyped && listOpen && queue.isEmpty ? .noHook : setup
        case .jump: setup.flatMap { $0.blocks ? $0 : nil }
        default: nil
        }
    }
    /// What stands alone in the list, in the section title's place: what's missing, or on an only Mac that no thread fits.
    /// Nil once the list has a row, a notice or a line of its own.
    public enum Alone: Equatable { case setup(Setup), noThread }
    public var alone: Alone? {
        guard rows.isEmpty, notice == nil, emptyText == nil else { return nil }
        if let setupShown { return .setup(setupShown) }
        return hosts.isOne && level == .jump && sectionTitle == Self.noThread ? .noThread : nil
    }
    public static let noThread = "No thread fits"
    /// Each other Mac's projects, by ID.
    public private(set) var workerProjectIds: [Mac: Set<String>] = [:]
    /// The other Mac's projects (hosts.other, where the load rule may send a session).
    public var remoteProjectIds: Set<String> { hosts.other.flatMap { workerProjectIds[$0] } ?? [] }
    /// Other Macs whose fresh health check stops new sessions.
    public private(set) var sick: Set<Mac> = []
    /// The daily Mac's load cap, read at each refresh.
    public private(set) var cap: Routing.Cap?
    /// Each project's most recent workspace across both Macs.
    public private(set) var latest: [String: (workspace: Workspace, mac: Mac, activity: Date)] = [:]
    public private(set) var loads: [Mac: Double] = [:]
    public private(set) var query = "" {
        didSet {
            guard query != oldValue else { return }
            kept = nil
            rank()
        }
    }
    /// What you picked in the row under the prompt. A name typed in the field goes over it.
    public private(set) var chosen = Chosen()
    /// The model each agent runs on each Mac when you pick none, read with each refresh.
    private var standard: [Mac: [Agent: ModelPick]] = [:]
    public func defaults(_ agent: Agent, on mac: Mac) -> ModelPick? { standard[mac]?[agent] }
    public func apply(defaults: [Agent: ModelPick], on mac: Mac) { standard[mac] = defaults }
    /// The caret's place in `query`, in UTF-16 units, which says which "@" word is being completed.
    public private(set) var caret = 0
    /// Files dropped or pasted into the panel, which go along with the prompt.
    public private(set) var attachments: [URL] = []
    /// Attachments the panel picked up as recent screenshots, with the file's
    /// original name and the app it was taken in.
    public private(set) var screenshots: [URL: (name: String, app: ScreenshotApp?)] = [:]
    /// Attached images that came with no file, each compared once with each screenshot.
    private var loose: [URL] = []
    private var compared: Set<PossibleCopy> = []
    private(set) var merging: Task<Void, Never>?
    /// Original names of screenshots already sent with a prompt or removed, which the panel doesn't offer again.
    public private(set) var usedScreenshots: Set<String> = []
    public private(set) var selection = 0 { didSet { held = nil } }
    /// The project you moved the highlight to, which the short list keeps however the order changes, until you type.
    private var kept: Target?
    /// That project while it leads the list: Return starts it as it is, and the highlight leaves with it.
    @ObservationIgnored private var held: Target?
    public private(set) var level: Level = .top
    /// The → menu's rows as they were when it opened, so no reading puts another row under the highlight.
    private var menu: [Row] = []
    /// The top level shows the best `ProjectRanker.shown` until Down past them (or the "All projects" button) shows
    /// the rest. Each opening starts collapsed.
    public private(set) var expanded = false
    /// Whether ↓ has shown the list under the empty field. Each opening starts without it.
    public private(set) var listOpen = false
    /// A one-line message under the field, such as "Type a prompt first".
    public internal(set) var notice: String?
    public private(set) var lastError: String?
    /// Macs whose newest `ws list` failed.
    private var silent: Set<Mac> = []
    /// The latest detection and the prompt it was for, which may be a few words behind the field (`stands`).
    public private(set) var detection: (prompt: String, result: DetectionResult)?
    /// The model hasn't answered for the words in the field yet.
    public private(set) var detecting = false
    /// Every project the ranking knows, best first for the words in the field, and whether anything pointed anywhere.
    /// Kept, not computed: `rows` is read several times a frame.
    private var ranking: (ids: [String], pointed: Bool) = ([], false)
    /// The ranking's word counts, made again after a list it reads changes.
    @ObservationIgnored private var ranker: ProjectRanker?
    /// README openings by project ID, for the detector.
    public private(set) var about: [String: String] = [:]
    /// Project pictures by project ID, as Paradev's sidebar shows them.
    public private(set) var images: [String: ProjectImage] = [:]

    @ObservationIgnored private let paradev: Paradev
    @ObservationIgnored private let detector: any ProjectDetector
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored let now: () -> Date
    @ObservationIgnored private var refreshing = false
    /// When the newest finished refresh started, so its readings are at least this new.
    @ObservationIgnored public private(set) var refreshedAt: Date?
    /// A change made while a refresh was in flight, which queues one more after it.
    @ObservationIgnored private var refreshAgain = false
    /// Local changes to each Mac's workspaces (`renamed`); a `ws list` that started before one is dropped.
    @ObservationIgnored private var edits: [Mac: Int] = [:]
    /// Every Mac's workspaces, from `ws list`.
    public private(set) var workspaces: [Mac: [Workspace]] = [:] { didSet { forgetLists() } }
    /// Every Mac's archived workspaces, which count as recent sessions for detection: a busy project's are
    /// soon archived, and which Jump to searches. Read at most every `archivedEvery`, and as Jump to opens.
    private var archived: [Mac: [Workspace]] = [:] { didSet { forgetLists() } }
    /// When the read behind each list in `archived` started.
    @ObservationIgnored private var archivedReadAt: [Mac: Date] = [:]
    /// Macs whose newest archived read failed, so a thread archived lately may be in no list.
    private var archivedSilent: Set<Mac> = []
    /// When the newest archived read that answered or failed started.
    @ObservationIgnored private var archivedTriedAt: [Mac: Date] = [:]
    static let archivedEvery: TimeInterval = 600
    /// How each launched prompt's project was picked, for the app's log.
    @ObservationIgnored private var picks: [String: DetectionResult] = [:]
    /// The Inbox's open questions on every Mac.
    public private(set) var asks: [Ask] = [] { didSet { forgetLists() } }
    /// Each session's type by row id ("hostId|ws"), from the Inbox's last reading that came back.
    public private(set) var types: [String: SessionType] = [:] { didSet { forgetLists() } }
    /// Each prepared action by row id ("hostId|ws"), from the actions' board on the daily Mac.
    public private(set) var actions: [String: ActMark] = [:] { didSet { forgetLists() } }
    /// Rows answered from the panel, by `sentKey`, with the question each answered. A row leaves the queue on the press
    /// and stays out while that question (or none) waits there; a refusal brings it back.
    public internal(set) var sent: [String: String] = [:]
    /// Your presses on Codex questions, each until it's known to be in, oldest first.
    public private(set) var pressed: [KeptPress] = [] { didSet { forgetLists() } }
    /// The ones whose send is still running here. Nothing else speaks for them, and they're never asked about: the Inbox
    /// would refuse one it hasn't got yet.
    @ObservationIgnored var pressing: Set<String> = []
    /// The presses the Inbox's last reading named, which need no asking about.
    @ObservationIgnored private var named: Set<String> = []
    /// Puts `pressed` on the disk after each change; nil keeps them only here.
    @ObservationIgnored var savePresses: (([KeptPress]) throws -> Void)?
    /// The search you opened a row's menu from. Typing in the menu starts a reply, so the field is empty there.
    @ObservationIgnored private var searched = ""
    /// The Replies on Claude questions on their way, by question: the id each is kept by. The Inbox never sees it.
    @ObservationIgnored private var replying: [String: String] = [:]
    /// The Claude questions with an answer on its way from here, whether from the panel or a terminal.
    @ObservationIgnored var answering: Set<String> = []
    /// The Claude questions an answer may have reached, and when it was over, until a later reading says.
    @ObservationIgnored var unsure: [String: Date] = [:]
    /// When the reading behind `asks` began; nil until one came back.
    @ObservationIgnored var asksReadAt: Date?
    /// The Inbox's kill switch at that reading.
    @ObservationIgnored var inboxOff = false
    /// The kept reply whose words the field was opened with.
    @ObservationIgnored private var offered: String?
    /// The files that reply brought back, which leave again when you go back without sending it.
    @ObservationIgnored private var offeredFiles: [URL] = []
    /// A reply that waited in Codex's queue, or may have, came back.
    @ObservationIgnored public var cameBack: ((KeptPress, PressWord) -> Void)?
    /// Why the Inbox's questions are missing, when they are.
    public private(set) var inboxProblem: String?
    @ObservationIgnored let inbox: (any Inbox)?
    /// What else shows on the panel or follows the questions here, each in a file of its own.
    @ObservationIgnored private var parts: [any LauncherPart] = []
    /// The daily Mac's load cap, read before each choice between Macs; nil when there's none.
    @ObservationIgnored public var readCap: () -> Routing.Cap? = { nil }
    /// Each Mac's read for pinned priority's board (Urgent.swift): the Mac, its `ws list`, the stage hook's facts, and
    /// when the read started. Runs when either came back; the other is nil when it failed. A list dropped because a
    /// local change landed while it ran is nil too.
    @ObservationIgnored public var hostRead: ((Mac, [Workspace]?, HookFacts?, Date) -> Void)?
    /// Runs the hook's facts command beside each `ws list`; nil reads no facts (any Mac but the daily one).
    @ObservationIgnored private let hook: StageHook?
    /// The row a reading changed under the highlight. ⌘Return on it only clears this, once.
    @ObservationIgnored private var changedRow: String?
    /// The ids of the rows the open row's workspace had when → opened it, for `land` on the way back.
    @ObservationIgnored private var openedAmong: Set<String> = []
    /// The pause before the next ask, which typing starts over.
    @ObservationIgnored private var detectionPause: Task<Void, Never>?
    /// When typing began that no ask has gone out for, so one goes every `longestWait` however fast you type.
    @ObservationIgnored private var unaskedSince: ContinuousClock.Instant?
    /// The asks still out, oldest first. Typing never cancels one: a sure answer to the words so far is worth showing
    /// while the next is out, and a Return may need it.
    @ObservationIgnored private var detections: [(serial: Int, prompt: String, task: Task<DetectionResult?, Never>)] = []
    @ObservationIgnored private var detectionSerial = 0
    /// The newest ask whose answer was used. An older one's counts only when it's for the words in the field.
    @ObservationIgnored private var detectionSettled = 0
    /// Launches waiting for their project, each with the ask that decides it, whatever the panel does next, and whether
    /// the row showed a sure answer held from earlier words. Two with the same words take theirs in turn (`taken`).
    @ObservationIgnored private var launched: [(plan: LaunchPlan, serial: Int, task: Task<DetectionResult?, Never>, held: Bool,
                                                taken: Bool)] = []
    /// How many asks may be out before one made while you're still typing waits. A real pause always asks, in place of
    /// the newest one out past these, so the oldest still gets to answer and three are out at most.
    static let mostAsks = 2
    static let longestWait: Duration = .seconds(1)
    @ObservationIgnored private let finder: (any ThreadFinder)?
    /// Reads each Mac's `session-stage.py prompts` for Jump to's word search; nil searches names alone.
    @ObservationIgnored private let transcripts: StageHook?
    @ObservationIgnored private var jumpTask: Task<Void, Never>?
    @ObservationIgnored private var promptsReadAt: Date?
    /// Your prompts and the agents' replies in each workspace, by Mac.
    public private(set) var threadTexts: [Mac: ThreadTexts] = [:]
    /// The model's picks and the description they answer.
    public private(set) var jumpPicks: (query: String, ids: [String])?
    /// The word search's results in every project and the description they answer, with the thread that best fits the
    /// attached picture alone. `jumpItems` narrows them, so projects that load later narrow what's already found.
    private var jumpLocal: (query: String, ids: [String], picture: String?)?
    /// The last threads Jump to listed, for `jumpHeld`: none after a search that found none, nil before the first.
    @ObservationIgnored private var jumpShown: [String]?
    /// `threads` and their names' words, kept until a reading changes one of the lists they come from. One redraw reads
    /// the threads about ten times, and each used to sort and parse every name again.
    @ObservationIgnored private var threadIndex: ThreadIndex?
    /// Every workspace in rank order, kept the same way for the queue and a typed name's matches. A row turns overdue on
    /// the clock, so it's ranked again after `itemsKept` seconds without a reading.
    @ObservationIgnored private var rankedItems: (at: Date, items: [QueueItem])?
    private static let itemsKept: TimeInterval = 10
    /// The threads `spoken` found for one query, and the lines rows show for one set of words, until a reading changes the texts or the threads.
    @ObservationIgnored private var spokenFound: (query: String, ids: [String])?
    @ObservationIgnored private var snippets: (words: Set<String>, begun: [String: String], byId: [String: ThreadSnippet?]) = ([], [:], [:])
    /// The Macs whose last read of prompts failed.
    private var promptsSilent: Set<Mac> = []
    /// Reads an attached picture for a description that points at it; nil reads none.
    @ObservationIgnored private let pictures: (any PictureReader)?
    /// The words of each picture read so far; empty for one with none.
    @ObservationIgnored private var pictureWords: [URL: Set<String>] = [:]
    /// The pictures being read, each with its read.
    private var pictureReads: [URL: Task<Void, Never>] = [:]
    public private(set) var jumpSearching = false
    /// You moved the highlight with an arrow since the text last changed, so it follows your row, not the best fit.
    private var jumpMoved = false
    /// The last message handed to the app, with its screenshots.
    @ObservationIgnored private var sending: (message: ThreadMessage, screenshots: [URL: (name: String, app: ScreenshotApp?)])?
    /// When the model last reordered the threads after "route:". Return waits `routeRest` seconds from then, since a
    /// press meant for the row that was there would send to one you haven't read.
    @ObservationIgnored private var routeSettled: Date?
    private static let routeRest: TimeInterval = 0.4
    /// Typing "route:" opened Jump to, so deleting it goes back to new sessions.
    @ObservationIgnored private var routeOpened = false
    /// The messages that need you, newest first, from the `Outbox`: the only copy here of the words of each.
    public private(set) var messages: [KeptMessage] = []
    /// The one that wasn't sent, for the next opening within `unsentKept` seconds to bring back.
    @ObservationIgnored private var returning: (id: UUID, at: Date)?
    private static let unsentKept: TimeInterval = 600
    /// The words in the field went already, so Return sends them as another message.
    private var resent = false
    /// Return handed over a message and the field keeps it until it's on disk. Only Esc does anything meanwhile.
    public private(set) var saving = false
    /// A message brought back, until the panel closes or the field is emptied. Its own thread stays first, the model isn't
    /// asked, and Return alone never sends it to another thread, even when its own is gone. "@Fleet" in it is text: the
    /// send had already taken out the mentions that weren't.
    private var retry: ThreadMessage?
    /// The prompt of a session that didn't start, brought back until the panel closes or the field is emptied. Return starts
    /// it under the same file.
    private var restarting: KeptMessage?
    /// The message that the field said may have arrived already, and since when.
    @ObservationIgnored private var warned: (id: UUID, at: Date)?
    /// The threads the model was last asked about.
    @ObservationIgnored private var jumpAsked: Set<String> = []
    /// The description in Jump to when ⌘Return opened a message, which Esc brings back.
    @ObservationIgnored private var jumpQuery = ""

    public init(paradev: Paradev, detector: any ProjectDetector = NoDetector(), debounce: Duration = .milliseconds(350),
                now: @escaping () -> Date = Date.init, inbox: (any Inbox)? = nil, hook: StageHook? = nil,
                finder: (any ThreadFinder)? = nil, transcripts: StageHook? = nil, pictures: (any PictureReader)? = nil) {
        self.paradev = paradev
        self.finder = finder
        self.transcripts = transcripts
        self.pictures = pictures
        self.inbox = inbox
        self.hook = hook
        self.detector = detector
        self.debounce = debounce
        hosts = paradev.hosts
        self.now = now
    }

    // MARK: Query

    /// Sets the field's text and the caret, which goes to the end unless given.
    public func setQuery(_ text: String, caret: Int? = nil) {
        let caret = min(max(0, caret ?? text.utf16.count), text.utf16.count)
        guard text != query else { return setCaret(caret) }
        rememberShown()
        query = text
        self.caret = caret
        selection = 0
        notice = nil
        if case .reply = level { return }
        if case .message = level { return }
        let routes = Self.routePrefix(text) != nil
        if level == .top, routes {
            enterJump()
            routeOpened = true
            return
        }
        if level == .jump {
            if routeOpened, !routes { return leaveJump() }
            jumpMoved = false
            if jumpScope.text.isEmpty { retry = nil }
            return scheduleJump()
        }
        // In a row's menu, typing is the reply: there's nothing else to type there.
        if case .item(let item) = level, item.canReply, !text.isEmpty {
            level = .reply(item)
            offered = nil
            return
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { restarting = nil }
        // The words can name another agent or Mac.
        if case .actions(let target) = level { menu = actionRows(for: target) }
        if level == .top, !untyped { readPrompts() }
        scheduleDetection()
    }

    public func setCaret(_ offset: Int) {
        let offset = min(max(0, offset), query.utf16.count)
        guard offset != caret else { return }
        let token = mentionToken?.range
        caret = offset
        if mentionToken?.range != token { selection = 0 }
    }

    // MARK: Attachments

    /// Adds files, skipping ones already attached.
    public func attach(_ files: [URL]) {
        for file in files where !attachments.contains(file) { attachments.append(file) }
        notice = nil
        if level == .jump { searchLocally() }
    }

    /// Adds an image dropped or pasted in with no file behind it, kept as `file`.
    /// A screenshot's thumbnail arrives this way while the panel picks the same
    /// screenshot up from disk, so it was attached twice.
    public func attach(image file: URL) {
        attach([file])
        loose.append(file)
        mergeCopies()
    }

    /// Once the pictures are compared, off the main thread, drops each loose image
    /// that is a screenshot also attached; the screenshot has the name and the app.
    private func mergeCopies() {
        guard !loose.isEmpty, !screenshots.isEmpty else { return }
        let before = merging
        merging = Task { [weak self] in
            await before?.value
            while let self, let pair = self.unchecked.first {
                let same = await Task.detached(priority: .userInitiated) { SamePicture.check(pair.image, pair.screenshot) }.value
                self.compared.insert(pair)
                if same, self.screenshots[pair.screenshot] != nil { self.attachments.removeAll { $0 == pair.image } }
            }
        }
    }

    /// The pairs still to compare. A launch or message sent before they are takes
    /// them along, and compares them before it hands over its files.
    private var unchecked: [PossibleCopy] {
        loose.filter(attachments.contains).flatMap { image in
            attachments.filter { screenshots[$0] != nil }.map { PossibleCopy(image: image, screenshot: $0) }
        }.filter { !compared.contains($0) }
    }

    /// Adds screenshots the panel found, each kept as `file`, skipping ones
    /// already attached or already sent or removed. A message brought back takes none: with another file it would be
    /// another message.
    public func attach(screenshots found: [(file: URL, name: String, app: ScreenshotApp?)]) {
        guard retry == nil, restarting == nil else { return }
        let attached = Set(screenshots.values.map(\.name)), before = attachments.count
        for shot in found where !attached.contains(shot.name) && !usedScreenshots.contains(shot.name) {
            attachments.append(shot.file)
            screenshots[shot.file] = (shot.name, shot.app)
        }
        mergeCopies()
        if attachments.count > before { keepingSelection(forgetDetection) }
        if level != .jump { scheduleDetection() } else if attachments.count > before { picturesChanged() }
    }

    public func detach(_ file: URL) {
        attachments.removeAll { $0 == file }
        if let shot = screenshots.removeValue(forKey: file) {
            usedScreenshots.insert(shot.name)
            keepingSelection(forgetDetection)
            if level != .jump { scheduleDetection() }
        }
        if level == .jump { picturesChanged() }
    }

    /// The apps the attached screenshots were taken in, first taken first.
    public var screenshotApps: [ScreenshotApp] {
        var apps: [ScreenshotApp] = []
        for file in attachments {
            if let app = screenshots[file]?.app, !apps.contains(app) { apps.append(app) }
        }
        return apps
    }

    /// The project the first screenshot's app points at (`ScreenshotApp.project(in:)`).
    public var screenshotProject: Project? {
        screenshotApps.lazy.compactMap { $0.project(in: self.projects) }.first
    }

    /// Every launch takes the attached screenshots, so the next opening doesn't offer them again.
    private func launch(_ plan: LaunchPlan) -> Effect {
        for file in plan.attachments { if let shot = screenshots[file] { usedScreenshots.insert(shot.name) } }
        picks[plan.prompt] = plan.detect ? nil : lead?.result
        if plan.detect {
            detectionPause?.cancel()
            if !detections.contains(where: { $0.prompt == plan.prompt }) { ask(plan.prompt) }
            if let ask = detections.last(where: { $0.prompt == plan.prompt }) {
                launched.append((plan, ask.serial, ask.task, standing?.confident == true, false))
            }
        }
        return .launch(plan)
    }

    /// Whether the field holds words of his that aren't a search, or a file he attached.
    public var hasDraft: Bool {
        if case .jump = level, !routing { return false }
        return !saving && (!query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachments.contains { screenshots[$0] == nil })
    }

    /// An alert he clicked took the focus while he was writing, so the next opening has the field as it was.
    public private(set) var keptDraft = false
    public func keepDraft() { keptDraft = hasDraft }

    /// Clears the field and returns to the top level, for each new opening.
    public func reset() {
        guard !keptDraft else { return }
        query = ""
        caret = 0
        chosen = Chosen()
        attachments = []
        screenshots = [:]
        loose = []
        compared = []
        expanded = false
        listOpen = false
        selection = 0
        level = .top
        searched = ""
        notice = nil
        changedRow = nil
        detectionPause?.cancel()
        // An ask still out says nothing here any more, but the Return that closed the panel may wait on it (`launched`).
        forgetDetection()
        detecting = false
        jumpTask?.cancel()
        jumpPicks = nil
        jumpLocal = nil
        jumpSearching = false
        jumpQuery = ""
        for read in pictureReads.values { read.cancel() }
        pictureReads = [:]
        pictureWords = [:]
        routeOpened = false
        jumpMoved = false
        retry = nil
        restarting = nil
        resent = false
        saving = false
    }

    /// `reset()` for a new opening with `text` in the field, or a message that wasn't sent, with its files. `list` opens
    /// it on the queue, as ↓ does.
    public func open(_ text: String = "", list: Bool = false) {
        let resumes = keptDraft && text.isEmpty
        keptDraft = false
        if resumes { return findHook() }
        reset()
        findHook()
        listOpen = list
        let back = returning.flatMap { now().timeIntervalSince($0.at) < Self.unsentKept ? $0.id : nil }
        if text.isEmpty, let back, messages.contains(where: { $0.id == back }) { return bringBack(back) }
        setQuery(text)
    }

    /// Puts a kept message back in the field, on its own thread, for you to change or send again.
    public func bringBack(_ id: UUID) {
        guard let one = messages.first(where: { $0.id == id }), !one.waiting else { return }
        reset()
        returning = nil
        let message = one.message(in: hosts)
        attachments = message.attachments
        // Its pictures are attached already, so they aren't offered as recent screenshots too.
        usedScreenshots.formUnion(message.screenshotNames)
        if one.launch {
            restarting = one
            setQuery(message.text)
            notice = one.warning
            return
        }
        if let sending, sending.message.id == id { screenshots = sending.screenshots.filter { attachments.contains($0.key) } }
        retry = message
        setQuery("route: " + message.text)
        reads(one)
    }

    /// The field as you typed it, with what you picked from the list instead of typing it named in it, so a Return on it
    /// starts the same session: "@Codex fix the timer" after "Start with Codex". A project the list picked is named
    /// too, unless the prompt still has to say which. A Mac the load rule picked isn't, since the rule picks again.
    private func words(for plan: LaunchPlan) -> String {
        // The field's own words only: what you picked in the row under it has to be named too.
        let picked = Self.picks(query, projects: projects, macs: sessionMacs), target = Self.narrow(query, projects: projects, macs: sessionMacs).target
        let text = NSMutableString(string: query)
        var named: [String] = []
        func name(_ name: String, over old: (Mentioned) -> Bool) {
            named.append(name)
            for mention in Self.picks(text as String, projects: projects, macs: sessionMacs).mentions.reversed() where old(mention.picked) {
                text.deleteCharacters(in: mention.range)
            }
        }
        if !plan.detect, plan.target != target {  // the list's own first pick too, since another could lead it by then
            name("@" + (plan.target.projectId == nil ? "scratch" : plan.target.label)) { if case .target = $0 { true } else { false } }
        }
        if let model = plan.model, model != picked.model {
            name("/" + model.label) { switch $0 { case .agent, .model: true; default: false } }
        } else if plan.agent != picked.agent ?? .claude {
            name("@" + plan.agent.label) { switch $0 { case .agent, .model: true; default: false } }
        }
        // One you picked under the prompt is named even when the load rule agrees, since the load may change by then.
        let pin = picked.mac == nil ? chosen.mac : nil
        let mac = pin != nil && (plan.detect || plan.mac == pin) ? pin
            : !plan.detect && plan.mac != route(plan.target, pinned: picked.mac, words: plan.prompt) ? plan.mac : nil
        if let mac {
            name("@" + mac.label) { if case .mac = $0 { true } else { false } }
        }
        guard !named.isEmpty else { return query }
        let whole = (named + [(text as String).trimmingCharacters(in: .whitespacesAndNewlines)]).joined(separator: " ")
        // A name something else has too would pick that instead.
        let again = Self.picks(whole, projects: projects, macs: sessionMacs), narrowed = Self.narrow(whole, projects: projects, macs: sessionMacs)
        guard (again.agent ?? .claude) == plan.agent, again.model == plan.model, narrowed.prompt == prompt,
              plan.detect ? narrowed.target == nil && again.mac == mac ?? picked.mac
                  : narrowed.target == plan.target && route(plan.target, pinned: again.mac, words: plan.prompt) == plan.mac else { return query }
        return whole
    }

    /// What a session is called until its project is known.
    static let unnamed = "a session"

    /// What's kept of a session you start with `plan`, so it can come back whole.
    public func kept(_ plan: LaunchPlan) -> KeptMessage {
        let names = attachments.compactMap { screenshots[$0]?.name } + (restarting?.screenshotNames ?? [])
        var one = KeptMessage(ThreadMessage(id: restarting?.id ?? UUID(), workspaceId: "", name: plan.detect ? Self.unnamed : plan.target.label,
                                         mac: plan.mac, text: words(for: plan), attachments: plan.attachments, screenshotNames: names), at: now())
        one.maybe = restarting?.mayHaveArrived ?? false  // what you had read when you pressed Return
        return one
    }

    /// The field says what the row does about the message in it.
    private func reads(_ one: KeptMessage) {
        notice = one.warning
        warned = !one.mayHaveArrived ? nil : warned?.id == one.id ? warned : (one.id, now())
    }

    /// Whether a click on its failure's toast may bring it back. Not over what you're writing in the open panel: then the
    /// message stays in its row, and the notice says so.
    public func takesBack(_ one: KeptMessage, open: Bool) -> Bool {
        guard open, !attachments.isEmpty || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        notice = KeptMessage.sentence(one.title) + (query.isEmpty ? " → brings it back without the files here." : " It's in the list once this field is empty.")
        return false
    }

    /// The kept message in the field.
    private var brought: KeptMessage? { retry.flatMap { retry in messages.first { $0.id == retry.id } } }

    /// The messages that need you changed. `ends` says how ones that left by themselves ended.
    public func apply(messages new: [KeptMessage], ends: [UUID: Outbox.End] = [:]) {
        guard new != messages else { return }
        let had = brought
        keepingSelection { messages = new }
        // While it's saved, the one in the field leaves the list because it's being sent.
        if let retry, !saving {
            if had != nil, brought == nil {
                switch ends[retry.id] {
                case .arrived?: ended(retry, why: Outbox.hasArrived)
                case .queued?: ended(retry, why: Outbox.isQueued)
                case nil: notice = Outbox.isElsewhere  // Return asks the outbox which
                }
            } else if let brought, brought.warning != had?.warning || brought.mayHaveArrived != had?.mayHaveArrived {
                reads(brought)
            }
        }
        if case .kept(let one) = level {
            if let now = new.first(where: { $0.id == one.id }) {
                level = .kept(now)
                selection = min(selection, rows.count - 1)
            } else {
                back()
                changedRow = rows.first?.id
                notice = "The list changed"
            }
        }
    }

    /// The rows of messages that need you, over the empty field's list.
    private var messageRows: [Row] {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return messages.map { one in
            Row(id: "kept-" + one.id.uuidString, title: one.title, detail: Queue.age(one.at, now: now()),
                symbol: one.waiting ? "hourglass" : "exclamationmark.bubble", kind: .kept(one), mac: one.mac(in: hosts))
        }
    }

    private func messageActions(_ one: KeptMessage) -> [Row] {
        if one.launch {
            return [Row(id: "again", title: "Start again…", detail: one.mayHaveArrived ? "may start twice" : "", symbol: "arrow.uturn.backward", kind: .kept(one)),
                    Row(id: "discard", title: "Discard the prompt", detail: "", symbol: "trash", kind: .discard(one))]
        }
        let open = Row(id: "open", title: "Open \(one.name)", detail: "", symbol: "arrow.up.forward.app",
                       kind: .open(workspaceId: one.workspaceId, name: one.name, mac: one.mac(in: hosts)), mac: one.mac(in: hosts))
        if one.waiting {
            return [open, Row(id: "discard", title: "Forget it", detail: "Codex may still send it", symbol: "trash", kind: .discard(one))]
        }
        return [Row(id: "again", title: "Send again…", detail: one.mayHaveArrived ? "may arrive twice" : "", symbol: "arrow.uturn.backward", kind: .kept(one)),
                open, Row(id: "discard", title: "Discard the message", detail: "", symbol: "trash", kind: .discard(one))]
    }

    /// "garden: fix the timer" narrows to Garden with the prompt "fix the timer".
    public static func splitPrefix(_ query: String, projects: [Project]) -> (project: Project?, prompt: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else { return (nil, trimmed) }
        let head = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        guard !head.isEmpty else { return (nil, trimmed) }
        let rest = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        let names = ProjectNotes.names(of: projects)
        if let exact = names.first(where: { $0.name.lowercased() == head }) { return (exact.project, rest) }
        guard !head.contains(" ") else { return (nil, trimmed) }
        if let prefix = names.first(where: { $0.name.lowercased().hasPrefix(head) }) { return (prefix.project, rest) }
        return (nil, trimmed)
    }

    /// "route:" at the start of the field, which sends the rest to a thread that's already open.
    static func routePrefix(_ query: String) -> NSRange? {
        let range = (query as NSString).range(of: #"^\s*route\s*:\s*"#, options: [.regularExpression, .caseInsensitive])
        return range.location == NSNotFound ? nil : range
    }

    /// The field starts with "route:", so Return sends the rest to the highlighted thread.
    public var routing: Bool { level == .jump && Self.routePrefix(query) != nil }

    /// Words after "@" that name the scratch session.
    static let scratchNames = ["session", "scratch"]

    /// Everything "@" can name, longest name first, so "@Paradev Launcher"
    /// isn't read as a project called "Paradev". A project keeps its name when
    /// the scratch session or an agent would share it.
    static func names(projects: [Project], macs: [Mac] = []) -> [(name: String, picked: Mentioned)] {
        let known = ProjectNotes.names(of: projects)
        let taken = Set(known.map { $0.name.lowercased() })
        var names: [(name: String, picked: Mentioned)] = known.map { ($0.name, .target(.project($0.project))) }
        names += scratchNames.filter { !taken.contains($0) }.map { ($0, .target(.scratch)) }
        names += Agent.allCases.filter { !taken.contains($0.rawValue) }.map { ($0.label, .agent($0)) }
        names += macNames(macs).filter { !taken.contains($0.name.lowercased()) }
        return names.sorted { $0.name.count > $1.name.count }
    }

    /// Each Mac a session can start on, by each of its names ("Desk", "MacBook").
    static func macNames(_ macs: [Mac]) -> [(name: String, picked: Mentioned)] {
        macs.flatMap { mac in
            Set([mac.label, mac.key, mac.alias ?? mac.label]).sorted().map { ($0, Mentioned.mac(mac)) }
        }
    }

    /// Everything "/" can name: each model, and each with an effort after it ("Opus high"), longest first. Built
    /// from `ModelPick.all` each time, so a launch carries the ids Codex's cache lists now.
    static var modelNames: [(name: String, picked: Mentioned)] { ModelPick.all.flatMap { model in
        [(model.name, Mentioned.model(model))] + ModelPick.efforts.map { effort in
            var picked = model
            picked.effort = effort
            return (picked.label, Mentioned.model(picked))
        }
    }.sorted { $0.name.count > $1.name.count } }

    /// The marks "/" can name, as ParaDev Fleet's ⌘N does. A Mac keeps a name they share.
    static func priorityNames(_ macs: [Mac]) -> [(name: String, picked: Mentioned)] {
        let taken = Set(macNames(macs).map { $0.name.lowercased() })
        return Priority.allCases.map { ($0.label.capitalized, .priority($0)) }.filter { !taken.contains($0.0.lowercased()) }
    }

    /// The characters a mention starts with.
    static let triggers = CharacterSet(charactersIn: "@/")

    /// Every "@Name" or "/Model" in the field that names something, first to
    /// last. The "@" or "/" starts a word anywhere in the field, and whitespace
    /// or the end of the field ends the name, so "me@garden.example" and
    /// "/opus/notes" name nothing.
    public static func mentions(in query: String, projects: [Project], macs: [Mac] = []) -> [Mention] {
        let text = query as NSString
        // Most reads have neither sign, and the names take milliseconds to build.
        guard text.rangeOfCharacter(from: triggers).location != NSNotFound else { return [] }
        let names = names(projects: projects, macs: macs)
        let slashNames = (modelNames + priorityNames(macs) + macNames(macs)).sorted { $0.name.count > $1.name.count }
        var found: [Mention] = []
        var index = 0
        while index < text.length {
            let at = text.rangeOfCharacter(from: triggers, range: NSRange(location: index, length: text.length - index))
            guard at.location != NSNotFound else { break }
            index = at.location + 1
            guard startsWord(text, at: at.location) else { continue }
            let after = NSRange(location: index, length: text.length - index)
            for (name, picked) in text.character(at: at.location) == 0x2F ? slashNames : names {
                let match = text.range(of: name, options: [.caseInsensitive, .anchored], range: after)
                guard match.location != NSNotFound else { continue }
                let end = NSMaxRange(match)
                guard end == text.length || isSpace(text, at: end) else { continue }
                found.append(Mention(picked: picked, range: NSRange(location: at.location, length: end - at.location)))
                index = end
                break
            }
        }
        return found
    }

    /// The target, agent, model and Mac the field's mentions pick, the mentions
    /// that picked them, the prompt without those mentions, and the prompt as sent, which keeps a project's name, since
    /// it's a word of your sentence too. The first mention of each kind picks, and a later one
    /// stays in the prompt as text. A model picks its own agent, over an "@" that names the other one. `places` reads
    /// only targets and Macs, which are all that narrow Jump to.
    public static func picks(_ query: String, projects: [Project], macs: [Mac] = [], places: Bool = false)
        -> (target: Target?, agent: Agent?, model: ModelPick?, priority: Priority?, mac: Mac?, mentions: [Mention], prompt: String, sent: String) {
        var target: Target?
        var agent: Agent?
        var model: ModelPick?
        var priority: Priority?
        var mac: Mac?
        var used: [Mention] = []
        for mention in mentions(in: query, projects: projects, macs: macs) {
            switch mention.picked {
            case .target(let named) where target == nil: target = named
            case .agent(let named) where agent == nil && !places: agent = named
            case .model(let named) where model == nil && !places: model = named
            case .priority(let named) where priority == nil && !places: priority = named
            case .mac(let named) where mac == nil: mac = named
            default: continue
            }
            used.append(mention)
        }
        if let model { agent = model.agent }
        let unsent = used.filter { if case .target(.project) = $0.picked { false } else { true } }
        return (target, agent, model, priority, mac, used, dropping(used, from: query), dropping(unsent, from: query))
    }

    /// The text without these mentions, trimmed.
    private static func dropping(_ mentions: [Mention], from query: String) -> String {
        let text = NSMutableString(string: query)
        for mention in mentions.reversed() {
            var range = mention.range
            // One space goes with the mention, so "fix @Codex the timer" reads "fix the timer".
            if NSMaxRange(range) < text.length, isSpace(text, at: NSMaxRange(range)), startsWord(text, at: range.location) {
                range.length += 1
            }
            text.replaceCharacters(in: range, with: "")
        }
        return (text as String).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func startsWord(_ text: NSString, at index: Int) -> Bool {
        index == 0 || isSpace(text, at: index - 1)
    }

    private static func isSpace(_ text: NSString, at index: Int) -> Bool {
        Unicode.Scalar(text.character(at: index)).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
    }

    /// The "@" or "/" word the caret is in, while something's name could still
    /// finish it: the text from "@" or "/" to the caret, and the range a pick
    /// replaces, which runs on to the end of the word under the caret.
    public var mentionToken: (text: String, range: NSRange)? {
        guard level == .top || level == .jump, !(retry != nil && routing) else { return nil }
        let text = query as NSString
        let caret = min(caret, text.length)
        var before = NSRange(location: 0, length: caret)
        while true {
            let at = text.rangeOfCharacter(from: Self.triggers, options: .backwards, range: before)
            guard at.location != NSNotFound else { return nil }
            let typed = text.substring(with: NSRange(location: at.location + 1, length: caret - at.location - 1))
            if typed.contains(where: \.isNewline) { return nil }
            before.length = at.location
            guard Self.startsWord(text, at: at.location) else { continue }
            if typed.first?.isWhitespace == true { return nil }
            // "@Garden fix" has finished its name, and "@zz fix it" names nothing.
            let mentions = Self.mentions(in: query, projects: projects, macs: mentionMacs)
            if mentions.contains(where: { $0.range.location == at.location && NSMaxRange($0.range) < caret }) { return nil }
            var end = caret
            while end < text.length, !Self.isSpace(text, at: end) { end += 1 }
            let range = NSRange(location: at.location, length: end - at.location)
            // In Jump to a whole name narrows the threads at once, where a new session waits for the space.
            if level == .jump, mentions.contains(where: { $0.range == range }) { return nil }
            guard !completions(for: typed, outside: range).isEmpty else { return nil }
            return (typed, range)
        }
    }

    /// Names that start with `token`, then those containing it: after "@",
    /// projects by latest activity, the scratch session, the Macs, then the
    /// agents; after "/", the models, only the "@" agent's when one is named,
    /// then the Macs. A kind that another mention already picks is left out,
    /// and a model picks the agent. Projects stay in what you send, so a second one is offered there as a word.
    func completions(for token: String, outside range: NSRange) -> [Mentioned] {
        let key = token.lowercased().trimmingCharacters(in: .whitespaces)
        let picked = pickedNow.mentions.filter { NSIntersectionRange($0.range, range).length == 0 }
        let pickedMac = picked.contains { if case .mac = $0.picked { true } else { false } }
        let pickedTarget = picked.contains { if case .target = $0.picked { true } else { false } }
        let pickedAgent = picked.lazy.compactMap { if case .agent(let agent) = $0.picked { agent } else { nil } }.first
        let pickedModel = picked.contains { if case .model = $0.picked { true } else { false } }
        let pickedPriority = picked.contains { if case .priority = $0.picked { true } else { false } }
        let taken = Set(projects.map { $0.name.lowercased() })
        var named: [(name: String, picked: Mentioned)] = []
        if (query as NSString).character(at: range.location) == 0x2F {
            if !pickedModel, level != .jump {
                named = ModelPick.all.filter { pickedAgent == nil || $0.agent == pickedAgent }.map { ($0.name, .model($0)) }
            }
        } else {
            if !pickedTarget || level == .top || routing { named += rankedProjects(prompt: "").map { ($0.name, .target(.project($0))) } }
            if !pickedTarget { named += Self.scratchNames.filter { !taken.contains($0) }.map { ($0, .target(.scratch)) } }
        }
        if !pickedMac {
            // After "@" a project keeps its name, as `names` does; "/" never names a project.
            let slash = (query as NSString).character(at: range.location) == 0x2F
            named += Self.macNames(mentionMacs).filter { slash || !taken.contains($0.name.lowercased()) }
        }
        if level != .jump, pickedAgent == nil, !pickedModel, (query as NSString).character(at: range.location) != 0x2F {
            named += Agent.allCases.filter { !taken.contains($0.rawValue) }.map { ($0.label, .agent($0)) }
        }
        // Last, so Return on a bare "/" still picks the first model.
        if level != .jump, !pickedPriority, (query as NSString).character(at: range.location) == 0x2F { named += Self.priorityNames(mentionMacs) }
        // Both scratch names land on one row, at the rank of the better match.
        var ranked: [(rank: Int, picked: Mentioned)] = []
        for (name, picked) in named {
            let name = name.lowercased()
            guard let rank = key.isEmpty || name.hasPrefix(key) ? 0 : name.contains(key) ? 1 : nil else { continue }
            if let index = ranked.firstIndex(where: { $0.picked == picked }) { ranked[index].rank = min(ranked[index].rank, rank) }
            else { ranked.append((rank, picked)) }
        }
        return ranked.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element.picked)
    }

    /// Where each picking "@Name" sits in the field, for the editor to tint.
    public var mentionRanges: [NSRange] {
        (routing ? [Self.routePrefix(query)].compactMap { $0 } : []) + pickedNow.mentions.map(\.range)
    }

    /// The agent an "@Codex" or "@Claude" picks, or a "/Model" does.
    public var agent: Agent? { pickedNow.agent }

    /// The model a "/Sonnet" or "/Opus high" picks.
    public var model: ModelPick? { pickedNow.model }

    /// The mark a "/Urgent" or "/Important" picks.
    public var pickedPriority: Priority? { pickedNow.priority }

    /// The Mac an "@Shed" or "/Attic" picks.
    public var pickedMac: Mac? { pickedNow.mac }

    /// The Macs an "@" or "/" can name: every one hosts.json lets a session start on, and none when there's only this one.
    var sessionMacs: [Mac] { namedMacs.filter(\.sessions) }
    private var namedMacs: [Mac] { hosts.isOne ? [] : hosts.all }
    /// The Macs a mention may name: Jump to finds threads on every Mac, one that takes no new sessions included.
    private var mentionMacs: [Mac] { level == .jump ? namedMacs : sessionMacs }

    private var pickedNow: (target: Target?, agent: Agent?, model: ModelPick?, priority: Priority?, mac: Mac?, mentions: [Mention], prompt: String, sent: String) {
        if retry != nil, routing { return (nil, nil, nil, nil, nil, [], query, query) }
        var picked = Self.picks(query, projects: projects, macs: mentionMacs, places: level == .jump)
        guard level != .jump else { return picked }
        if picked.agent == nil { (picked.agent, picked.model) = (chosen.agent, chosen.model) }
        picked.mac = picked.mac ?? chosen.mac
        return picked
    }

    /// The target the field names, else the one you picked in the row under it.
    public var pickedTarget: Target? { namedTarget }
    private var namedTarget: Target? { Self.narrow(query, projects: projects, macs: sessionMacs).target ?? chosen.target }

    /// The mentions' target, else a `splitPrefix` of what's left, and
    /// "scratch: …" picks the scratch session. `sent` is the prompt with a picking project's "@Name" kept.
    public static func narrow(_ query: String, projects: [Project], macs: [Mac] = []) -> (target: Target?, prompt: String, sent: String) {
        let picks = picks(query, projects: projects, macs: macs)
        if let target = picks.target { return (target, picks.prompt, picks.sent) }
        let (project, prompt) = splitPrefix(picks.prompt, projects: projects)
        if let project { return (.project(project), prompt, prompt) }
        let trimmed = picks.prompt
        if trimmed.lowercased().hasPrefix("scratch:"), !projects.contains(where: { $0.name.lowercased() == "scratch" }) {
            let rest = trimmed.dropFirst("scratch:".count).trimmingCharacters(in: .whitespaces)
            return (.scratch, rest, rest)
        }
        return (nil, prompt, prompt)
    }

    /// The words without what picks: what the project is found from. Empty for a mention alone, which isn't a prompt.
    public var prompt: String { Self.narrow(query, projects: projects, macs: sessionMacs).prompt }

    /// What the session gets.
    public var sentPrompt: String { Self.narrow(query, projects: projects, macs: sessionMacs).sent }

    /// Projects named as a word in the prompt come first, then by latest activity, then by name.
    public func rankedProjects(prompt: String) -> [Project] {
        let words = Set(prompt.lowercased().components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.")).inverted))
        return projects.sorted { a, b in
            let aNamed = words.contains(a.name.lowercased()), bNamed = words.contains(b.name.lowercased())
            if aNamed != bNamed { return aNamed }
            let aDate = latest[a.id]?.activity ?? .distantPast, bDate = latest[b.id]?.activity ?? .distantPast
            if aDate != bDate { return aDate > bDate }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    // MARK: The row under the prompt

    /// Picks the project, or lets the prompt pick it again with nil. Each pick takes the place of one named in the field.
    public func choose(_ target: Target?) {
        chosen.target = target
        unname { if case .target = $0 { true } else { false } }
        // "Garden: fix it" names one too, with no mention.
        let left = Self.narrow(query, projects: projects, macs: sessionMacs)
        if left.target != nil {
            let names = pickedNow.mentions.map { (query as NSString).substring(with: $0.range) }
            setQuery((names + [left.prompt]).joined(separator: " "))
        }
        picked()
    }

    /// Picks the model, or its agent's default with only an agent; both nil is the usual agent on its default.
    public func choose(_ agent: Agent?, model: ModelPick?) {
        (chosen.agent, chosen.model) = (model?.agent ?? agent, model)
        unname { switch $0 { case .agent, .model: true; default: false } }
        picked()
    }

    /// Picks the Mac, or lets the load rule pick it again with nil.
    public func choose(_ mac: Mac?) {
        chosen.mac = mac
        unname { if case .mac = $0 { true } else { false } }
        picked()
    }

    /// Takes the names that pick this kind out of the field.
    private func unname(_ kind: (Mentioned) -> Bool) {
        // One at a time: a second name of the kind picks once the first is gone.
        while let old = pickedNow.mentions.first(where: { kind($0.picked) }) { setQuery(Self.dropping([old], from: query)) }
    }

    private func picked() {
        selection = 0
        notice = nil
        scheduleDetection()
    }

    // MARK: Rows

    /// Whether any other Mac has the target, which the second start row needs.
    public func otherHas(_ target: Target) -> Bool { !haveProject(target).isEmpty }

    /// Whether a Mac an "@Mac" names may start target: every Mac has the scratch session, and a worker whose project list
    /// hasn't read (a busy Mac's read timed out) is taken at your word, since ParaDev's create says so if it's wrong.
    public func has(_ mac: Mac, _ target: Target) -> Bool {
        if mac == here { return target.projectId.map { project($0) != nil } ?? true }
        guard let list = workerProjectIds[mac] else { return !mac.rented }
        return target.projectId.map(list.contains) ?? !mac.rented
    }

    /// The other Macs the load rule may start the target on: each that has its project, but one that starts it
    /// elsewhere (`Mac.startsElsewhere`); every one but a rented Mac for a scratch session.
    public func haveProject(_ target: Target) -> Set<Mac> {
        Set(hosts.workers.filter { mac in
            switch target {
            case .scratch: !mac.rented
            case .project(let project):
                workerProjectIds[mac]?.contains(project.id) == true && !mac.startsElsewhere.contains(project.id)
            }
        })
    }

    /// The row that leads the list: its target and how it was picked. Nil when nothing points anywhere.
    public var lead: (target: Target, result: DetectionResult)? {
        if prompt.isEmpty {
            guard namedTarget == nil, let project = screenshotProject else { return nil }
            return (.project(project), DetectionResult(projectId: project.id, confident: false, source: .screenshot))
        }
        if let result = standing, leads(result) { return (target(for: result), result) }
        guard ranking.pointed, let project = ranking.ids.first.flatMap(project) else { return nil }
        return (.project(project), DetectionResult(projectId: project.id, confident: false, source: .ranking))
    }

    /// What Return starts on the leading row, if anything points anywhere.
    public var autoTarget: Target? { lead?.target }

    /// The detection that speaks for the words in the field: the one made for them, or a sure one made for nearly them.
    private var standing: DetectionResult? {
        guard let detection, detection.prompt == prompt || stands(detection) else { return nil }
        return detection.result
    }

    /// Whether a detection made for other words still holds: the model was sure, and each prompt holds half of the
    /// other's words. A sure pick made from half a prompt is nearly always the whole prompt's pick.
    private func stands(_ detection: (prompt: String, result: DetectionResult)) -> Bool {
        guard detection.result.confident, detection.result.source == .model, !prompt.isEmpty else { return false }
        let then = Set(ProjectRanker.raw(detection.prompt)), now = Set(ProjectRanker.raw(prompt))
        let shared = then.intersection(now).count * 2
        return shared > 0 && shared >= then.count && shared >= now.count
    }

    /// Whether a detection goes ahead of the ranking. An unsure model is right less often than the ranking's first,
    /// except that the ranking never sees your screenshots. A name, which is as often said in passing, only fills in for
    /// a ranking with nothing to go on.
    private func leads(_ result: DetectionResult) -> Bool {
        result.confident || !ranking.pointed || (result.source != .name && !attachments.isEmpty)
    }

    private func project(_ id: String) -> Project? { projects.first { $0.id == id } }

    private func target(for result: DetectionResult) -> Target {
        if let id = result.projectId, let project = projects.first(where: { $0.id == id }) { return .project(project) }
        return .scratch
    }

    /// The Mac a session for target starts on: the one an "@Mac" names when it has target, else the load rule's, which
    /// passes a rented Mac by when the prompt (`words`, else the field's) names one of your own (`Routing.namesOwnMac`).
    public func route(_ target: Target, flip: Bool = false, pinned: Mac? = nil, words: String? = nil) -> Mac {
        if let pinned, has(pinned, target) { return pinned }
        var have = haveProject(target)
        let ownOnly = (here.rented || have.contains(where: \.rented)) && Routing.namesOwnMac(words ?? prompt, macs: hosts.all)
        if ownOnly { have = have.filter { !$0.rented } }
        let pick = Routing.route(hosts, loads: loads, haveProject: have, sick: sick,
                      overCap: Routing.overCap(cap, load: loads[here], now: now().timeIntervalSince1970), flip: flip)
        guard ownOnly, pick.rented else { return pick }
        // Opened on the rented Mac, it can't stay there: the daily Mac, which has every project, when no worker fits.
        return Routing.sessionWorker(hosts, loads: loads, haveProject: have, sick: sick, mine: .infinity)
            ?? hosts.all.first { $0.role == "daily" } ?? pick
    }

    /// Where a session ParaDev Fleet's overlay would start on the Mac `from` names goes (nil: this Mac). Nil when hosts.json
    /// has no such Mac, or the last refresh is too old to say.
    public func place(from: String?, project: String?, prompt: String = "") -> (from: Mac, mac: Mac, why: Routing.Why)? {
        guard let from = from.map({ hosts.mac(hostId: $0) }) ?? here, let refreshedAt,
              now().timeIntervalSince(refreshedAt) <= LaunchRules.staleAfter else { return nil }
        var lists = workerProjectIds
        if projectsRead { lists[here] = Set(projects.map(\.id)) }
        let place = Routing.place(hosts, from: from, project: project, projects: lists, loads: loads, sick: sick,
                                  overCap: Routing.overCap(cap, load: hosts.all.first { $0.role == "daily" }.flatMap { loads[$0] },
                                                           now: now().timeIntervalSince1970), prompt: prompt)
        return (from, place.mac, place.why)
    }

    /// Screenshots you sent or removed in ParaDev Fleet's overlay, which the panel doesn't offer again. One the panel had
    /// found itself comes off its draft too.
    public func markUsed(_ names: [String]) {
        usedScreenshots.formUnion(names)
        for (file, shot) in screenshots where names.contains(shot.name) { detach(file) }
    }

    public var rows: [Row] {
        switch level {
        case .top:
            if let token = mentionToken {
                return completions(for: token.text, outside: token.range).prefix(Self.maxRows).map(completionRow)
            }
            // Your kept messages, then the queue, then the answers that didn't go in. Those two show before any ↓.
            let messageRows = messageRows, replyRows = replyRows
            if resting { return messageRows + replyRows }
            if showsQueue { return messageRows + queue.map(queueRow) + replyRows }
            let matched = matches.map(queueRow)
            // After a pick in the row under the prompt, Return starts that session, never a thread the words found.
            let picked = chosen != Chosen()
            if let narrowed = namedTarget { return picked ? [targetRow(narrowed)] + matched : matched + [targetRow(narrowed)] }
            let rows = [autoRow] + suggestions(prompt).map(targetRow)
            var shown = Array(rows.prefix(expanded ? Self.maxRows - matched.count : ProjectRanker.shown))
            if let kept, !shown.isEmpty, !shown.contains(where: { shownTarget($0) == kept }),
               let row = rows.first(where: { shownTarget($0) == kept }) {
                shown[shown.count - 1] = row
            }
            // Under the new-session rows, so Return on a prompt never opens a thread that only used its words.
            let found = messageRows + replyRows + matched
            let above = picked ? shown + found : found + shown
            return above + spoken.prefix(max(0, min(Self.maxMatches - matched.count, Self.maxRows - above.count))).map { item in
                var row = queueRow(item)
                row.snippet = snippet(item, words: Set(Jump.words(query)), begun: Jump.begun(query, asking: true))
                return row
            }
        case .actions:
            return menu
        case .item(let item):
            return itemRows(item)
        case .kept(let one):
            return messageActions(one)
        case .jump:
            if let token = mentionToken {
                return completions(for: token.text, outside: token.range).prefix(Self.maxRows).map(completionRow)
            }
            let items = jumpItems
            let held = jumpHeld, scope = jumpScope
            // Not after "route:", where the text is a message and not a search.
            let words = scope.routing || held ? [] : typedWords(scope.description)
            let begun = Jump.begun(scope.text, asking: !scope.description.describes)
            return (items.isEmpty && held ? heldItems : items).map { item in
                var row = jumpRow(item)
                if !words.isEmpty { row.snippet = snippet(item, words: words, begun: begun) }
                return row
            }
        case .message(let item):
            let empty = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let detail = empty ? "type a message" : attachments.isEmpty ? "" : "\(attachments.count) attached"
            return [Row(id: "message-" + item.id, title: "Send to \(item.name)", detail: detail, symbol: "paperplane",
                        kind: .sendMessage(item), mac: item.mac)]
        case .reply(let item):
            return [Row(id: "send-" + item.id, title: "Send to \(item.name)",
                        detail: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "type a reply" : "via the Inbox",
                        symbol: "paperplane", kind: .sendReply(item), mac: item.mac)]
        }
    }

    /// The targets under the leading row, best first: the ranking with an unsure pick second, then the projects the
    /// ranking leaves out, which only their names pick. The scratch session comes first after the ones always shown.
    private func suggestions(_ prompt: String) -> [Target] {
        let lead = autoTarget
        var ids = ranking.ids
        if let pick = standing?.projectId { ids = ProjectRanker.placing(pick, sure: false, in: ids) }
        let ranked = Set(ids)
        var targets = ids.compactMap(project).map(Target.project)
            + rankedProjects(prompt: prompt).filter { !ranked.contains($0.id) }.map(Target.project)
        targets.removeAll { $0 == lead }
        if lead != .scratch { targets.insert(.scratch, at: min(ProjectRanker.shown - 1, targets.count)) }
        return targets
    }

    /// Ranks the projects for the words in the field.
    private func rank() { ranking = counted().rank(prompt) }

    /// The best projects for another box's words, best first and as many as the panel shows, for ParaDev Fleet's New
    /// Workspace (`LaunchRules`' `rank`). The panel's own list stays as it is.
    public func ranked(_ prompt: String) -> [Project] {
        Array(counted().rank(prompt).ids.compactMap(project).prefix(ProjectRanker.shown))
    }

    /// The ranker over the lists as they are now, its words counted once.
    private func counted() -> ProjectRanker {
        if let ranker { return ranker }
        let made = {
            let order = Dictionary(uniqueKeysWithValues: rankedProjects(prompt: "").enumerated().map { ($1.id, $0) })
            let profiles = profiles(titles: ProjectRanker.titles, idleToo: true).map { profile in
                var profile = profile
                profile.about = ProjectNotes.note(profile.id)?.about ?? ""
                return profile
            }
            return ProjectRanker(profiles.sorted { order[$0.id] ?? 0 < order[$1.id] ?? 0 })
        }()
        ranker = made
        return made
    }

    /// A list the ranking reads changed: counts its words again.
    private func rankAgain() {
        ranker = nil
        rank()
    }

    // MARK: Queue

    /// The field's placeholder.
    public var placeholder: String {
        if case .reply(let item) = level { return "Reply to \(item.name)…" }
        if case .message(let item) = level { return "Message to \(item.name)…" }
        if level == .jump { return "Describe the thread…" }
        if case .kept = level { return "Pick below…" }
        if case .item(let item) = level { return item.canReply ? "Type a reply, or pick below…" : "Pick below…" }
        return resting && !queue.isEmpty ? "Start a session, Tab to find a thread, ↓ for the queue…" : "Start a session, or Tab to find a thread…"
    }

    /// The back button's title under the field.
    public var backTitle: String {
        switch level {
        case .actions: "All projects"
        case .reply(let item): item.name
        case .message: "Jump to"
        case .kept(let one): one.name
        default: "Queue"
        }
    }

    /// The ranked queue: every Mac's staged workspaces but Parked.
    public var queue: [QueueItem] {
        items.filter { $0.stage != nil && $0.stage != .later && !wasSent($0) }
    }

    private var items: [QueueItem] {
        // Read even when the list is kept, as `index` does.
        let (workspaces, asks, actions, types, now) = (workspaces, asks, actions, types, now())
        if let rankedItems, abs(now.timeIntervalSince(rankedItems.at)) < Self.itemsKept { return rankedItems.items }
        let made = Queue.items(workspaces: workspaces, questions: asks, now: now, actions: actions, types: types)
        rankedItems = (now, made)
        return made
    }

    private func forgetLists() {
        threadIndex = nil
        rankedItems = nil
        forgetFound()
    }

    private func forgetFound() {
        spokenFound = nil
        snippets = ([], [:], [:])
    }

    func wasSent(_ item: QueueItem) -> Bool {
        guard item.stage?.asks == true else { return false }
        guard let q = item.question else { return sent.keys.contains { $0 == item.place || $0.hasPrefix(item.place + "|") } }
        return sent[Self.sentKey(item)] == q.id
    }

    /// The question's own: a workspace can have two on their way, each from its own terminal.
    static func sentKey(_ item: QueueItem) -> String { item.place + (item.question.map { "|" + $0.id } ?? "") }

    /// Nothing typed yet, at the top.
    var untyped: Bool { level == .top && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The field alone: nothing typed and ↓ not pressed.
    public var resting: Bool { untyped && !listOpen }

    /// Whether anything goes under the field. At rest, only what can't wait for ↓: a message or an answer that needs you, a
    /// call that's going, or a notice.
    public var showsList: Bool {
        !resting || !messages.isEmpty || !unsentReplies.isEmpty || parts.contains { $0.shows(in: self) } || notice != nil || setup != nil
    }

    /// The empty field shows the queue once ↓ is pressed, when there is one.
    public var showsQueue: Bool { untyped && listOpen && !queue.isEmpty }

    /// Workspaces whose name the typed words start, staged or not, at most three, above the new-session rows.
    public var matches: [QueueItem] {
        guard level == .top, mentionToken == nil, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return Array(items.filter { Queue.matches(query, name: $0.workspace.name) }.prefix(Self.maxMatches))
    }

    public static let maxMatches = 3

    private static func rowId(_ item: QueueItem) -> String { "q-" + item.id }

    /// Threads with the typed words in their messages and not all of them in their names.
    private var spoken: [QueueItem] {
        // Read even when the answer is kept, as `index` does.
        let index = index, texts = threadTexts
        guard level == .top, mentionToken == nil else { return [] }
        if spokenFound?.query != query { spokenFound = (query, Jump.said(query, in: index, texts: texts).map(\.id)) }
        guard let ids = spokenFound?.ids, !ids.isEmpty else { return [] }
        // The index's threads have no question: a live one's row in the queue does, so it can be answered from here too.
        let live = Dictionary(items.lazy.map { ($0.place, $0) }, uniquingKeysWith: { a, b in a.beside ? b : a })
        return ids.compactMap { index.byId[$0] }.map { live[$0.place] ?? $0 }.filter { !wasSent($0) }
    }

    private func snippet(_ item: QueueItem, words: Set<String>, begun: [String: String]) -> ThreadSnippet? {
        let texts = threadTexts[item.mac]
        if snippets.words != words || snippets.begun != begun { snippets = (words, begun, [:]) }
        if let known = snippets.byId[item.id] { return known }
        let id = item.workspace.id
        func source(_ texts: [String: String]?, _ words: [String: WordCounts]?) -> (text: String, words: WordCounts)? {
            guard let text = texts?[id], let words = words?[id] else { return nil }
            return (text, words)
        }
        let made = Jump.snippet(words, begun: begun, name: WordCounts(item.name), own: source(texts?.lines.own, texts?.prompts),
                                said: source(texts?.lines.said, texts?.said))
        snippets.byId[item.id] = .some(made)
        return made
    }

    private func queueRow(_ item: QueueItem) -> Row {
        Row(id: Self.rowId(item), title: item.workspace.name, detail: item.late ?? Queue.age(item.since, now: now()),
            symbol: "circle", kind: .queue(item))
    }

    /// One still on its way isn't yours to send again yet.
    private func isBack(_ kept: KeptPress) -> Bool { kept.isBack && !pressing.contains(kept.press) }

    /// The kept reply that Reply on this row opens with: your last one to the same question that didn't go in.
    private func kept(for item: QueueItem) -> KeptPress? {
        guard item.canReply, let q = item.question else { return nil }
        if let mine = pressed.last(where: { isBack($0) && $0.row == item.place && $0.question == q.id }) { return mine }
        // The launcher has no record of it, and the Inbox still has your words.
        guard q.isCodex, let word = q.answer, word.givesBack, let words = word.words else { return nil }
        return KeptPress(press: word.press, question: q.id, row: item.place, workspace: item.workspace.name, text: words, word: word)
    }

    /// Replies that didn't go in and that no row's Reply opens with: the question changed or left, or you wrote another.
    private var unsentReplies: [KeptPress] {
        let back = pressed.filter(isBack)
        guard !back.isEmpty else { return [] }
        let offered = Set(queue.compactMap { kept(for: $0)?.press })
        return back.filter { !offered.contains($0.press) }
    }

    /// Their rows, under the empty field's queue.
    private var replyRows: [Row] {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return unsentReplies.map(unsentRow)
    }

    private func unsentRow(_ kept: KeptPress) -> Row {
        Row(id: "unsent-" + kept.press, title: "Your reply to \(TaggedName(UrgentBoard.display(kept.workspace)).label)",
            detail: "↩ copies it", symbol: "doc.on.doc", kind: .unsent(kept))
    }

    private func itemRows(_ item: QueueItem) -> [Row] {
        var rows: [Row] = []
        let name = item.name
        if item.canReply {
            rows.append(Row(id: "reply", title: "Reply…", detail: kept(for: item) == nil ? "type an answer" : "your last reply is back",
                            symbol: "text.bubble", kind: .reply(item)))
        }
        if item.canTake {
            rows.append(Row(id: "take", title: "Take rec", detail: "from the queue", symbol: "checkmark.circle",
                            kind: .take(item), keys: "⌘↩"))
        }
        if item.canCompactBuild {
            rows.append(Row(id: "compact-build", title: "Go: compact + build", detail: item.question?.next ?? "",
                            symbol: "hammer", kind: .compactBuild(item)))
        }
        if let action = item.action {
            rows.append(Row(id: "action", title: "Open its action", detail: action, symbol: "play.fill", kind: .openAction(item)))
        }
        if paradev.upkeep != nil, item.stage == .review || item.question?.page != nil {
            rows.append(Row(id: "page", title: "Open page", detail: item.question?.page ?? "Pages", symbol: "doc.richtext",
                            kind: .openPage(item)))
        }
        rows.append(Row(id: "open", title: "Open \(name)", detail: "", symbol: "arrow.up.forward.app",
                        kind: .open(workspaceId: item.workspace.id, name: name, mac: item.mac), mac: item.mac))
        // Only the marks that change something: no "Urgent" on an urgent row, no "Clear" on an unmarked one.
        let current = item.priority
        if current != .urgent {
            rows.append(Row(id: "priority-urgent", title: "Priority: Urgent", detail: "", symbol: Priority.urgent.symbol,
                            kind: .priority(item, .urgent)))
        }
        if current != .high {
            rows.append(Row(id: "priority-high", title: "Priority: Important", detail: "", symbol: Priority.high.symbol,
                            kind: .priority(item, .high)))
        }
        if let current {
            rows.append(Row(id: "priority-clear", title: "Clear priority", detail: current.label, symbol: "xmark.circle",
                            kind: .priority(item, nil)))
        }
        return rows
    }

    private func answer(_ item: QueueItem, _ action: Answer.Action, text: String = "") -> Effect {
        guard let q = item.question, let hash = q.hash else {
            notice = "Fleet hasn't read this one yet"
            return .stay
        }
        // A typed name's match keeps its row while an answer from its terminal is on its way.
        guard !answering.contains(q.id) else {
            notice = Self.onItsWay.reason
            return .stay
        }
        // The panel stays open on the queue: the row leaves it and the highlight moves to the one that took its place,
        // so ⌘Return again answers the next.
        let index = queue.firstIndex { $0.id == item.id }
        let files = action == .reply ? attachments : []
        // The Inbox keeps Take rec and Reply by an id; compact + build goes as Claude's.
        let press = q.isCodex && action != .compactBuild ? PressWord.newPress() : nil
        if let press {
            let kept = change(adding: true) {
                // The words the field was opened with are in this press now, as you left them.
                if action == .reply, let offered { $0.removeAll { $0.press == offered } }
                $0.append(KeptPress(press: press, question: q.id, row: item.place, workspace: item.workspace.name, text: text, files: files))
            }
            // Codex may lose it after the launcher quit, so one that isn't on the disk never goes.
            guard kept else {
                notice = "Not sent: \(action == .reply ? "your reply" : "your answer") couldn't be saved on this Mac"
                return .stay
            }
            pressing.insert(press)
        } else if action == .reply {
            // Kept until the Inbox answers, so a launcher that ends first loses no words. Then it may have gone.
            let id = PressWord.newPress()
            let kept = change(adding: true) {
                if let offered { $0.removeAll { $0.press == offered } }
                $0.append(KeptPress(press: id, question: q.id, row: item.place, workspace: item.workspace.name, text: text, files: files,
                                    word: PressWord(press: id, state: .unclear, line: "May have been sent. Look in the session before you send it again")))
            }
            guard kept else {
                notice = "Not sent: your reply couldn't be saved on this Mac"
                return .stay
            }
            pressing.insert(id)
            replying[q.id] = id
        }
        offered = nil
        if press == nil {
            for part in parts { part.answerBegan(q, in: self) }
            answering.insert(q.id)
        }
        sent[Self.sentKey(item)] = q.id
        listOpen = true  // also from a typed name's match, before any ↓
        level = .top
        searched = ""
        query = ""
        caret = 0
        notice = nil
        changedRow = nil
        selection = min((index ?? 0) + messageRows.count, max(0, rows.count - 1))
        var answer = Answer(questionId: q.id, action: action, text: text, hash: hash, workspace: item.workspace.name, press: press)
        (answer.ask, answer.recommendation) = (q.ask, q.recommendation)
        if !files.isEmpty {
            (answer.files, answer.unchecked, answer.mac) = (files, unchecked, item.mac)
            // They went with these words, so the next prompt doesn't take them too.
            for file in files { detach(file) }
            offeredFiles = []
        }
        tellParts()
        return .answer(answer)
    }

    static let onItsWay = ActRefusal("An answer is already on its way")
    public static let noInbox = ActRefusal("This launcher doesn't read the Inbox")

    /// Sends a press on a Claude question and settles its row. Nil when it's in. With `again`, one refused because the
    /// screen moved since the last reading goes once more, when a fresh reading has the same question.
    public func send(_ answer: Answer, again: Bool) async -> ActRefusal? {
        guard let inbox else {
            finished(answer, refusal: Self.noInbox)
            return Self.noInbox
        }
        var refusal = await inbox.act(answer)
        if again, refusal?.mayHaveArrived == false, let next = await reread(after: answer) { refusal = await inbox.act(next) }
        finished(answer, refusal: refusal)
        return refusal
    }

    /// Where the panel's keys go, each a key and what it does, drawn as keycaps beside the section title.
    public var keyHints: [KeyHint] {
        let open = KeyHint("↩", "open"), jump = KeyHint("tab", "jump to"), route = KeyHint("⌘R", "route")
        if level == .jump {
            let row = selectedRow
            if case .complete? = row?.kind { return [] }
            if routing {
                let can = row != nil && !jumpHeld && !jumpScope.text.isEmpty
                let send = can && row.map(strays) != true
                return (send ? [KeyHint("↩", brought == nil ? "send" : "send again")] : []) + (can ? [KeyHint("⌘↩", "open")] : []) + [KeyHint("tab", "new session")]
            }
            if case .jumpTo(let item)? = row?.kind, item.workspace.archived {
                return [KeyHint("↩", "restore"), KeyHint("tab", "new session")]
            }
            return row == nil ? [KeyHint("tab", "new session")] : [open, KeyHint("⌘↩", "message"), KeyHint("tab", "new session")]
        }
        if case .message = level { return [KeyHint("↩", "send"), KeyHint("esc", "back")] }
        guard level == .top, let kind = selectedRow?.kind else { return [] }
        switch kind {
        case .unsent: return [KeyHint("↩", "copy")]
        case .queue(let item):
            return [open] + (item.canTake ? [KeyHint("⌘↩", "take rec")] : []) + [KeyHint("→", "more"), jump] + (query.isEmpty ? [] : [route])
        // ⌘Return here starts a session, so the way to a thread shows before it's mistaken for one.
        case .auto, .target: return [KeyHint("⌘↩", "open"), jump, route]
        case .kept(let one):
            if one.waiting { return [open, KeyHint("→", "more")] }
            return [KeyHint("↩", "bring back")] + (one.launch ? [] : [KeyHint("⌘↩", "open")]) + [KeyHint("→", "more")]
        default: return []
        }
    }

    /// `keyHints` as one line, as "↩ open   → more   tab jump to".
    public var keyHint: String? {
        let hints = keyHints
        return hints.isEmpty ? nil : hints.map { "\($0.keys) \($0.label)" }.joined(separator: "   ")
    }

    /// ⌘Return on a queue row.
    private func take(_ item: QueueItem) -> Effect {
        if let answer = item.question?.pending {
            notice = answer.line
            return .stay
        }
        if item.canTake { return answer(item, .take) }
        switch item.stage {
        case .grill?, .review?: notice = "\(item.stage == .grill ? "Grill" : "Review") questions take a reply: → then Reply"
        case .quick? where item.question == nil: notice = "Fleet hasn't read this one yet"
        case .quick?: notice = "No recommendation to take"
        default: notice = "Nothing waiting on you here"
        }
        return .stay
    }

    /// The most rows the top level shows, one per Cmd+number.
    public static let maxRows = 9

    /// Whether projects are hidden under the ones shown. The leading row, the projects and the scratch session are one
    /// more than the projects when something leads, since that project isn't listed twice.
    public var collapsed: Bool {
        guard level == .top, !resting, !expanded, mentionToken == nil, !showsQueue,
              namedTarget == nil else { return false }
        return projects.count + (autoTarget == nil ? 2 : 1) > ProjectRanker.shown
    }

    /// Shows the whole list.
    public func expand() {
        expanded = true
    }

    /// Selects the row under the pointer.
    public func select(_ index: Int) {
        if rows.indices.contains(index) { selection = index }
    }

    public var selectedRow: Row? {
        let rows = rows
        return rows.indices.contains(selection) ? rows[selection] : nil
    }

    private var autoRow: Row {
        guard let lead else {
            let title = prompt.isEmpty ? "Project from your prompt" : detecting ? "Finding the project…" : "Find the project on Return"
            return Row(id: "auto", title: title, detail: "", symbol: "wand.and.stars", kind: .auto)
        }
        let how = switch lead.result.source {
        case .screenshot where prompt.isEmpty: "screenshot"
        case .model where lead.result.confident && detection?.prompt == prompt: "detected"
        default: detecting ? "checking…" : "best guess"
        }
        return Row(id: "auto", title: lead.target.label, detail: how, symbol: "wand.and.stars", kind: .auto)
    }

    private func completionRow(_ picked: Mentioned) -> Row {
        switch picked {
        case .target(let target):
            let row = targetRow(target)
            return Row(id: "complete-" + row.id, title: row.title, detail: row.detail, symbol: row.symbol, kind: .complete(picked))
        case .agent(let agent):
            return Row(id: "complete-agent-" + agent.rawValue, title: agent.label, detail: "agent", symbol: "terminal",
                       kind: .complete(picked))
        case .model(let model):
            // Claude's aliases follow the newest release, so only Codex's rows can name the version they start.
            return Row(id: "complete-model-" + model.id, title: model.name,
                       detail: model.agent == .claude ? "Claude" : model.id,
                       symbol: model.agent == .claude ? "sparkle" : "hexagon", kind: .complete(picked))
        case .priority(let level):
            return Row(id: "complete-priority-" + level.rawValue, title: level.label.capitalized, detail: "priority",
                       symbol: level.symbol, kind: .complete(picked))
        case .mac(let mac):
            return Row(id: "complete-mac-" + mac.key, title: mac.label, detail: mac == here ? "this Mac" : loadNote(mac),
                       symbol: mac.symbol, kind: .complete(picked))
        }
    }

    /// The name that picks mac after the "@" or "/" in range: its label, else its key when the label reads as something
    /// else there (a project, an agent, a model).
    private func macName(_ mac: Mac, at range: NSRange) -> String {
        let trigger = (query as NSString).substring(with: NSRange(location: range.location, length: 1))
        return [mac.label, mac.key, mac.alias ?? mac.label].first { name in
            Self.mentions(in: trigger + name, projects: projects, macs: mentionMacs).first?.picked == .mac(mac)
        } ?? mac.label
    }

    /// "fix @Ga" becomes "fix @Garden ", and "/so" "/Sonnet ", with the caret after the space.
    private func complete(_ picked: Mentioned) {
        guard let token = mentionToken else { return }
        let name = switch picked {
        case .target(.project(let project)): "@" + project.name
        case .target(.scratch): "@" + Self.scratchNames[0]
        case .agent(let agent): "@" + agent.label
        case .model(let model): "/" + model.label
        case .priority(let level): "/" + level.label.capitalized
        // A Mac keeps the "@" or "/" you typed, with a name of its that picks it there.
        case .mac(let mac): (query as NSString).substring(with: NSRange(location: token.range.location, length: 1)) + macName(mac, at: token.range)
        }
        let text = query as NSString
        let spaced = NSMaxRange(token.range) < text.length && Self.isSpace(text, at: NSMaxRange(token.range))
        let inserted = name + (spaced ? "" : " ")
        let caret = token.range.location + inserted.utf16.count + (spaced ? 1 : 0)
        setQuery(text.replacingCharacters(in: token.range, with: inserted), caret: caret)
    }

    private func targetRow(_ target: Target) -> Row {
        switch target {
        case .project(let project):
            let detail = latest[project.id].map { Self.relative($0.activity, now: now()) } ?? ""
            return Row(id: project.id, title: project.name, detail: detail, symbol: "folder", kind: .target(target))
        case .scratch:
            return Row(id: "scratch", title: "Scratch session", detail: "no project", symbol: "sparkles", kind: .target(target))
        }
    }

    private func actionRows(for target: Target) -> [Row] {
        let routed = route(target)
        let chosen = agent ?? .claude
        let switched: Agent = chosen == .claude ? .codex : .claude
        var rows = [Row(id: "start-\(routed.key)", title: "Start on \(routed.label)", detail: loadNote(routed),
                        symbol: routed.symbol, kind: .start(target, chosen, routed))]
        if otherHas(target) {
            let other = route(target, flip: true)
            rows.append(Row(id: "start-\(other.key)", title: "Start on \(other.label)", detail: loadNote(other),
                            symbol: other.symbol, kind: .start(target, chosen, other)))
        }
        rows.append(Row(id: switched.rawValue, title: "Start with \(switched.label) on \(routed.label)", detail: "",
                        symbol: "terminal", kind: .start(target, switched, routed)))
        if let projectId = target.projectId, let latest = latest[projectId] {
            rows.append(Row(id: "open", title: "Open \(TaggedName(latest.workspace.name).label)",
                            detail: Self.relative(latest.activity, now: now()),
                            symbol: "arrow.up.forward.app", kind: .open(workspaceId: latest.workspace.id, name: latest.workspace.name, mac: latest.mac),
                            mac: latest.mac))
        }
        return rows
    }

    private func loadNote(_ mac: Mac) -> String {
        loads[mac].map { String(format: "%.1f/core", $0) } ?? ""
    }

    private func hostNote(_ mac: Mac) -> String {
        loads[mac].map { String(format: "%@ (%.1f/core)", mac.label, $0) } ?? mac.label
    }

    static func relative(_ date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(Int(seconds / 60))m ago"
        case ..<86400: return "\(Int(seconds / 3600))h ago"
        default: return "\(Int(seconds / 86400))d ago"
        }
    }

    /// A name in the header, cut so the keys beside it stay.
    nonisolated static func short(_ name: String, to length: Int = 36) -> String {
        name.count <= length ? name : name.prefix(length - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The list's section title: where Return starts the selected row.
    public var sectionTitle: String {
        switch level {
        case .actions(let target):
            return target.label
        case .item(let item):
            return "\(Self.short(item.name)) on \(item.mac.label)"
        case .kept(let one):
            return one.title(Self.short(one.name))
        case .reply(let item):
            return "Reply to \(Self.short(item.name))"
        case .message(let item):
            return "Message to \(Self.short(item.name)) on \(item.mac.label)"
        case .jump:
            if mentionToken != nil { return hosts.isOne ? "Pick a project" : "Pick a project or Mac" }
            let scope = jumpScope, place = scope.place
            if scope.routing, !scope.text.isEmpty {
                if jumpSearching { return "Finding the thread to send this to" + place + "…" }
                if jumpItems.isEmpty { return "No open thread fits" + place }
                if let item = retried(in: scope) {
                    if resent { return "New message to \(Self.short(item.name))" }
                    return brought?.mayHaveArrived == true ? "Send again to \(Self.short(item.name))" : "Not sent to \(Self.short(item.name)) yet"
                }
                if let retry { return "\(Self.short(retry.name)) isn't listed now, so pick another thread" }
                if finder != nil {
                    guard let picks = jumpPicks, picks.query == jumpText else { return "No answer from the model, so these only share words" }
                    if picks.ids.isEmpty { return "The model found none, so these only share words" }
                }
                return "Send to a thread" + place + ", best fit first"
            }
            if !scope.searches(hasPicture: hasPicture) { return "Recent threads" + place }
            let reading = readsPicture(for: scope)
            let items = jumpItems
            if items.isEmpty {
                return reading ? "Reading the screenshot…" : jumpSearching ? "Finding the thread…" : Self.noThread + place
            }
            let outside = items.contains { !scope.holds($0) } ? ", and one outside it" : ""
            return "Threads that fit" + place + outside + (reading ? " · reading the screenshot…" : jumpSearching ? " · asking the model…" : "")
        case .top:
            let target: Target
            if let token = mentionToken {
                let slash = (query as NSString).character(at: token.range.location) == 0x2F
                if hosts.isOne { return slash ? "Pick a model or priority" : "Pick a project or agent" }
                return slash ? "Pick a model, Mac or priority" : "Pick a project, Mac or agent"
            }
            if untyped, !queue.isEmpty {
                let queue = queue
                let waiting = queue.filter { $0.stage?.asks == true && $0.question?.pending == nil }.count
                let running = queue.filter { $0.stage == .running && !$0.beside }.count
                var title = "Waiting on you: \(waiting) · Running: \(running)"
                if let inboxProblem { title += " · \(inboxProblem)" }
                return title
            }
            if case .queue? = selectedRow?.kind { return "Workspaces" }
            if let refusal = pinnedRefusal { return refusal }
            guard let route = sessionRoute else { return "New session" }
            return route.lead + " on " + hostNote(route.mac)
        }
    }

    /// Where the selected new-session row starts, which the header draws as the Mac's icon.
    public struct SessionRoute: Equatable {
        /// "New session", or "New Codex session" with an agent or model picked.
        public let lead: String
        public let mac: Mac
        public let load: String
    }

    /// "Shed doesn't have Garden" while an "@Mac" names a Mac without the selected row's project, which Return
    /// then refuses.
    var pinnedRefusal: String? {
        guard level == .top, mentionToken == nil, !showsQueue, let pinned = pickedMac,
              case .target(let target)? = selectedRow?.kind, !has(pinned, target) else { return nil }
        return "\(pinned.label) doesn't have \(target.label)"
    }

    public var sessionRoute: SessionRoute? {
        guard level == .top, mentionToken == nil, !showsQueue else { return nil }
        let target: Target
        switch selectedRow?.kind {
        case .target(let picked): target = picked
        case .auto: target = autoTarget ?? .scratch
        default: return nil
        }
        let who = model.map { "\($0.label) " } ?? agent.map { "\($0.label) " } ?? ""
        if let pinned = pickedMac {
            guard has(pinned, target) else { return nil }
            return SessionRoute(lead: "New \(who)session", mac: pinned, load: loadNote(pinned))
        }
        let mac = route(target)
        return SessionRoute(lead: "New \(who)session", mac: mac, load: loadNote(mac))
    }

    // MARK: Keys

    /// Handles a key, or returns nil to let the text field have it. `held` says the key repeats from one long press: a
    /// Return acts once, on the row you pressed it for, and not on the one that comes under the highlight next.
    public func press(_ key: Key, held: Bool = false) -> Effect? {
        // Esc closes rather than goes back. The save goes on, and the message is sent or gets a row.
        if saving { return key == .escape ? .close : .stay }
        if held {
            switch key {
            case .enter, .commandEnter, .number: return .stay
            default: break
            }
        }
        let rows = rows
        switch key {
        case .up:
            guard !rows.isEmpty else { return .stay }
            // Up from the first row puts the list away again. A held key stops there.
            if untyped, selection == 0 {
                if !held { listOpen = false }
                return .stay
            }
            jumpMoved = true
            selection = (selection - 1 + rows.count) % rows.count
            return .stay
        case .down:
            if resting {
                listOpen = true
                selection = 0
                return .stay
            }
            if collapsed, selection >= rows.count - 1 {
                expand()
                selection = min(selection + 1, self.rows.count - 1)
                return .stay
            }
            guard !rows.isEmpty else { return .stay }
            jumpMoved = true
            selection = (selection + 1) % rows.count
            return .stay
        case .enter, .commandEnter:
            guard rows.indices.contains(selection), !jumpHeld, !routeJustSettled else { return .stay }
            if key == .enter, strays(rows[selection]) {
                notice = "Pick a thread with ↑ or ↓ first"
                return .stay
            }
            return run(rows[selection], alternate: key == .commandEnter)
        case .number(let n):
            guard rows.indices.contains(n - 1), !jumpHeld, !routeJustSettled else { return .stay }
            selection = n - 1
            return run(rows[n - 1], alternate: false)
        case .right:
            guard level == .top, let row = selectedRow else { return nil }
            if case .kept(let one) = row.kind {
                listOpen = true
                level = .kept(one)
                selection = 0
                notice = nil
                return .stay
            }
            if case .queue(let item) = row.kind {
                // The menu goes back to the queue, also from a typed name's match.
                listOpen = true
                openedAmong = rowIds(at: item.place)
                searched = query
                query = ""
                caret = 0
                level = .item(item)
                selection = 0
                notice = nil
                return .stay
            }
            let target: Target
            switch row.kind {
            case .target(let picked): target = picked
            case .auto:
                guard let detected = autoTarget else { return nil }
                target = detected
            default: return nil
            }
            menu = actionRows(for: target)
            level = .actions(target)
            selection = 0
            notice = nil
            return .stay
        case .left:
            // In Jump to, its message and a reply you have started, the field holds text, so Left moves the caret.
            if level == .jump { return nil }
            if case .message = level { return nil }
            if case .reply = level, !query.isEmpty { return nil }
            guard level != .top else { return nil }
            back()
            return .stay
        case .escape:
            if level != .top { back(); return .stay }
            return .close
        case .call:
            for part in parts { if let effect = part.call(in: self) { return effect } }
            return nil
        case .tab:
            // Tab completes "@Ga"; else it switches between new sessions and Jump to, keeping what's typed.
            if let row = selectedRow, case .complete = row.kind { return run(row, alternate: false) }
            switch level {
            case .top: enterJump()
            case .jump: leaveJump()
            default: return nil
            }
            return .stay
        case .route:
            guard level == .top || level == .jump else { return nil }
            if !held { toggleRoute() }
            return .stay
        }
    }

    /// The caret keeps its place in the message. Taking "route:" off goes back to where you added it.
    private func toggleRoute() {
        if let route = Self.routePrefix(query) {
            setQuery((query as NSString).substring(from: NSMaxRange(route)), caret: caret - NSMaxRange(route))
        } else {
            let prefix = "route: "
            setQuery(prefix + query, caret: caret + prefix.utf16.count)
        }
    }

    private func back() {
        let from = level
        if case .message(let item) = from {
            level = .jump
            query = jumpQuery
            caret = query.utf16.count
            notice = nil
            // Back on the thread you were messaging, held there as if you'd moved to it.
            selection = rows.firstIndex(where: { $0.kind == .jumpTo(item) }) ?? 0
            jumpMoved = true
            return
        }
        if from == .jump { return leaveJump() }
        level = .top
        notice = nil
        if case .reply = from {
            query = ""
            offered = nil
            attachments.removeAll { offeredFiles.contains($0) }
            offeredFiles = []
        }
        switch from {
        case .item where query.isEmpty, .reply:
            query = searched
            caret = query.utf16.count
            searched = ""
        default: break
        }
        switch from {
        case .actions(let target):
            hold(target)
        case .item(let item), .reply(let item):
            land(item, among: openedAmong)
        case .kept(let one):
            selection = rows.firstIndex(where: { $0.id == "kept-" + one.id.uuidString }) ?? 0
        case .top, .jump, .message:
            selection = 0
        }
    }

    /// `alternate` is ⌘Return, which opens the session a new-session row starts.
    private func run(_ row: Row, alternate: Bool) -> Effect {
        if alternate, changedRow == row.id {
            changedRow = nil
            notice = if case .queue = row.kind { "This row changed; ⌘↩ again to take the recommendation" } else { "The list changed; ⌘↩ again to go on" }
            return .stay
        }
        switch row.kind {
        case .auto:
            // Return starts the project the row shows, "checking…" or not. Only a row that names none asks the model after the press.
            if let target = autoTarget { return run(Row(id: "", title: "", detail: "", symbol: "", kind: .target(target)), alternate: alternate) }
            guard !prompt.isEmpty else {
                notice = "Type a prompt first"
                return .stay
            }
            return launch(LaunchPlan(target: .scratch, prompt: prompt, agent: agent ?? .claude, mac: here, detect: true,
                                     attachments: attachments, unchecked: unchecked, model: model, priority: pickedPriority, pinned: pickedMac, opens: alternate))
        case .target(let target):
            if let pinned = pickedMac {
                guard has(pinned, target) else {
                    notice = "\(pinned.label) doesn't have \(target.label)"
                    return .stay
                }
                return start(target, agent: agent ?? .claude, mac: pinned, opens: alternate)
            }
            return start(target, agent: agent ?? .claude, mac: route(target), opens: alternate)
        case .start(let target, let agent, let mac):
            return start(target, agent: agent, mac: mac, opens: alternate)
        case .open(let id, _, let mac):
            return .open(workspaceId: id, mac: mac)
        case .complete(let picked):
            complete(picked)
            return .stay
        case .queue(let item):
            return alternate ? take(item) : .open(workspaceId: item.workspace.id, mac: item.mac)
        case .reply(let item):
            level = .reply(item)
            let kept = kept(for: item)
            offered = kept?.press
            query = kept?.text ?? ""
            caret = query.utf16.count
            selection = 0
            // Its files come back with it, those still there.
            let files = (kept?.files ?? []).map { URL(fileURLWithPath: $0) }
            offeredFiles = files.filter { !attachments.contains($0) && FileManager.default.fileExists(atPath: $0.path) }
            attachments += offeredFiles
            let gone = files.filter { !FileManager.default.fileExists(atPath: $0.path) }.map(\.lastPathComponent)
            notice = gone.isEmpty ? kept?.word?.line
                : "\(gone.joined(separator: ", ")) \(gone.count == 1 ? "isn't" : "aren't") on this Mac any more, so the reply goes without \(gone.count == 1 ? "it" : "them")"
            return .stay
        case .unsent(let kept):
            return .copy(kept)
        case .take(let item):
            return take(item)
        case .compactBuild(let item):
            return answer(item, .compactBuild)
        case .openPage(let item):
            return .openPage(workspaceId: item.workspace.id, slug: item.question?.page, mac: item.mac)
        case .openAction(let item):
            return .openAction(workspaceId: item.workspace.id, mac: item.mac, actionId: item.actionId)
        case .priority(let item, let mark):
            // Back where the row was, as ← is: a search stays, since its result may be a Later or unstaged workspace
            // the queue leaves out. The highlight stays on the row, by id, as the hook's rename moves it.
            back()
            return .priority(workspaceId: item.workspace.id, level: mark, mac: item.mac)
        case .jumpTo(let item):
            if routing {
                guard !alternate else { return .open(workspaceId: item.workspace.id, mac: item.mac) }
                return message(jumpScope.text.isEmpty ? "" : jumpScope.sent, to: item)
            }
            if item.workspace.archived {
                guard !alternate else {
                    notice = "It's archived: Return restores it first"
                    return .stay
                }
                return .restore(workspaceId: item.workspace.id, mac: item.mac)
            }
            guard alternate else { return .open(workspaceId: item.workspace.id, mac: item.mac) }
            jumpQuery = query
            level = .message(item)
            query = ""
            caret = 0
            selection = 0
            notice = nil
            return .stay
        case .kept(let one):
            guard one.launch || !alternate && !one.waiting else { return .open(workspaceId: one.workspaceId, mac: one.mac(in: hosts)) }
            // The row is the first one, so a Return meant for the screenshot you just took lands on it. "Start again…" says it
            // outright.
            if level == .top, !takesBack(one, open: true) { return .stay }
            bringBack(one.id)
            return .stay
        case .discard(let one):
            back()
            if one.waiting { notice = "Forgotten here, but Codex may still send it" }
            return .discard(one)
        case .sendMessage(let item):
            return message(query.trimmingCharacters(in: .whitespacesAndNewlines), to: item)
        case .sendReply(let item):
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                notice = "Type a reply first"
                return .stay
            }
            return answer(item, .reply, text: text)
        }
    }

    private func message(_ text: String, to item: QueueItem) -> Effect {
        guard !text.isEmpty else {
            notice = "Type a message first"
            return .stay
        }
        // A leading ! is Claude Code's shell mode: the message would run as a command.
        guard !text.hasPrefix("!") else {
            notice = "A message can't start with !"
            return .stay
        }
        var message = ThreadMessage(id: retry?.id ?? UUID(), workspaceId: item.workspace.id, name: item.name, mac: item.mac, text: text,
                                    attachments: attachments, unchecked: unchecked,
                                    screenshotNames: attachments.compactMap { screenshots[$0]?.name })
        // A press made as the warning came up was meant for what the field said before.
        message.warned = warned.map { $0.id == message.id && now().timeIntervalSince($0.at) >= Self.routeRest } ?? false
        sending = (message, screenshots)
        return .message(message)
    }

    private func start(_ target: Target, agent: Agent, mac: Mac, opens: Bool) -> Effect {
        guard !prompt.isEmpty else {
            notice = "Type a prompt first"
            return .stay
        }
        // "Start with Codex" on a "/Sonnet" prompt drops the model: LaunchPlan keeps only the agent's own.
        return launch(LaunchPlan(target: target, prompt: sentPrompt, agent: agent, mac: mac, attachments: attachments,
                                 unchecked: unchecked, model: model, priority: pickedPriority, opens: opens))
    }

    // MARK: Jump to

    /// Every thread Jump to searches.
    public var threads: [QueueItem] { index.threads.map(\.item) }

    private var index: ThreadIndex {
        // Read even when the index is kept, so a view that draws it draws again when one of them changes.
        let (workspaces, archived, asks, types) = (workspaces, archived, asks, types)
        if let threadIndex { return threadIndex }
        let made = ThreadIndex(Jump.threads(workspaces: workspaces, archived: archived, questions: asks, now: now(), types: types))
        threadIndex = made
        return made
    }

    /// A description with the project and Mac its mentions narrow it to: "who is fixing this @fleet".
    private struct JumpScope {
        var target: Target?
        var mac: Mac?
        /// It follows "route:", so it's a message to send, not a description.
        var routing: Bool
        /// The description without those mentions.
        var text: String
        /// What a thread gets: `text` with the project's mention kept.
        var sent: String
        var description: Jump.Description

        func holds(_ item: QueueItem) -> Bool {
            // An archived thread has no agent to take a message.
            (target == nil || item.workspace.projectId == target?.projectId) && (mac == nil || item.mac == mac)
                && !(routing && item.workspace.archived)
        }

        /// Whether there's anything to search for: a mention alone lists its threads, and so does "who is fixing this
        /// @fleet" with no picture to say what "this" is.
        func searches(hasPicture: Bool) -> Bool {
            guard !text.isEmpty else { return false }
            return routing || description.describes || hasPicture || (target == nil && mac == nil)
        }

        /// Whether the attached pictures' words count: a message's pictures are part of it.
        var points: Bool { routing || description.points }

        /// " in Fleet on Shed", for the section title.
        var place: String { (target.map { " in \($0.label)" } ?? "") + (mac.map { " on \($0.label)" } ?? "") }
    }

    private var jumpScope: JumpScope {
        var text = jumpText
        let route = Self.routePrefix(text)
        if let route { text = (text as NSString).substring(from: NSMaxRange(route)) }
        if route != nil, retry != nil {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return JumpScope(routing: true, text: text, sent: text, description: Jump.Description(text))
        }
        let picks = Self.picks(text, projects: projects, macs: namedMacs, places: true)
        return JumpScope(target: picks.target, mac: picks.mac, routing: route != nil, text: picks.prompt, sent: picks.sent,
                         description: Jump.Description(picks.prompt))
    }

    /// Whether an attached picture has words, or may once it's read.
    private var hasPicture: Bool {
        pictures != nil && attachments.contains { pictureWords[$0]?.isEmpty != true }
    }

    /// What the list says while it has no rows.
    public var emptyText: String? {
        if setupShown != nil { return nil }
        guard level == .jump else { return resting ? nil : lastError ?? "Loading projects…" }
        if jumpSearching { return nil }
        let failed = hosts.all.filter { silent.contains($0) || archivedSilent.contains($0) || promptsSilent.contains($0) }.map(\.label)
        if !failed.isEmpty { return "No answer from \(failed.joined(separator: ", ")), so threads there may be missing" }
        return hosts.all.contains { workspaces[$0] == nil } ? "Loading threads…" : nil
    }

    /// Jump to's rows: the most recent threads before anything is described, else the model's picks for this description
    /// and then the word search's.
    public var jumpItems: [QueueItem] {
        let index = index, scope = jumpScope, text = jumpText
        guard scope.searches(hasPicture: hasPicture) else {
            return Array(Jump.recent(threads.filter(scope.holds)).prefix(Self.maxRows))
        }
        let picks = retried(in: scope).map { [$0.id] } ?? (jumpPicks?.query == text ? jumpPicks?.ids ?? [] : [])
        let local = jumpLocal?.query == text ? jumpLocal : nil
        // Narrowed here, by where each thread is now: a reading can move one after it was found.
        let found = Jump.merge(model: picks, local: local?.ids ?? [], byId: index.byId).filter(scope.holds)
        let ordered = scope.description.live ? found.filter { !$0.workspace.archived } + found.filter(\.workspace.archived) : found
        var rows = Array(ordered.prefix(Self.maxRows))
        // Something on screen can be fixed in another project than the one you name. The picture's best fit anywhere goes
        // second then, by the picture alone, so a typed word never brings in another project's thread.
        if scope.target != nil, !scope.routing, let best = local?.picture.flatMap({ index.byId[$0] }), !scope.holds(best),
           scope.mac == nil || best.mac == scope.mac {
            rows.insert(best, at: min(1, rows.count))
            if rows.count > Self.maxRows { rows.removeLast() }
        }
        return rows
    }

    /// The thread a message brought back was for, while it can still take one.
    private func retried(in scope: JumpScope) -> QueueItem? {
        guard scope.routing, let retry else { return nil }
        return index.threads.first { $0.item.workspace.id == retry.workspaceId && $0.item.mac == retry.mac && scope.holds($0.item) }?.item
    }

    /// Return would send a message brought back to a thread it wasn't for, which you haven't picked with an arrow.
    private func strays(_ row: Row) -> Bool {
        guard retry != nil, routing, !jumpMoved, case .jumpTo(let item) = row.kind else { return false }
        return item.id != retried(in: jumpScope)?.id
    }

    private func readsPicture(for scope: JumpScope) -> Bool { !pictureReads.isEmpty && scope.points }

    /// Nothing fits yet and an answer is on its way, so the list keeps the threads it had, dimmed: without them the panel
    /// shrank to a strip between two letters. They aren't an answer, so Return and ⌘ with a digit do nothing.
    /// After "route:" the word search's rows are held too until the model answers, since its first is rarely the thread
    /// and a message can't be taken back; moving the highlight picks a row at once.
    public var jumpHeld: Bool {
        guard level == .jump, mentionToken == nil else { return false }
        let scope = jumpScope
        guard jumpSearching || readsPicture(for: scope) else { return false }
        if scope.routing, jumpSearching, !jumpMoved { return true }
        return jumpItems.isEmpty
    }

    /// Notes what a finished search lists, before the next key and as each search ends, since a reading can start another
    /// for the same words.
    private var routeJustSettled: Bool {
        guard routing, !jumpMoved, let routeSettled else { return false }
        return (0..<Self.routeRest).contains(now().timeIntervalSince(routeSettled))
    }

    private func rememberShown() {
        if level == .jump, mentionToken == nil, !jumpHeld { jumpShown = jumpItems.map(\.id) }
    }

    private var heldItems: [QueueItem] {
        let byId = index.byId, scope = jumpScope
        if jumpShown == [] { return [] }
        let shown = (jumpShown ?? []).compactMap { byId[$0] }.filter(scope.holds)
        return shown.isEmpty ? Array(Jump.recent(threads.filter(scope.holds)).prefix(Self.maxRows)) : shown
    }

    private func jumpRow(_ item: QueueItem) -> Row {
        Row(id: "j-" + item.id, title: item.name, detail: Queue.age(item.workspace.activity, now: now()), symbol: "circle",
            kind: .jumpTo(item))
    }

    /// Back to new sessions with the text kept, so its project is detected again.
    private func leaveJump() {
        if let route = Self.routePrefix(query) {
            query = (query as NSString).substring(from: NSMaxRange(route))
            caret = max(0, caret - NSMaxRange(route))
        }
        routeOpened = false
        retry = nil
        level = .top
        selection = 0
        notice = nil
        scheduleDetection()
    }

    private func enterJump() {
        jumpShown = nil
        routeOpened = false
        level = .jump
        selection = 0
        jumpMoved = false
        notice = nil
        detectionPause?.cancel()
        detecting = false
        readPrompts()
        readArchived()
        scheduleJump()
    }

    /// Reads every Mac's prompts for the word search, at most once every two minutes.
    private func readPrompts() {
        // A hook that isn't there to ask isn't a Mac that didn't answer.
        if hookMissing { promptsSilent = [] }
        guard let transcripts, !hookMissing, promptsReadAt.map({ now().timeIntervalSince($0) > 120 }) ?? true else { return }
        promptsReadAt = now()
        for mac in hosts.all {
            Task { [weak self] in
                let rows = await transcripts.prompts(on: mac)
                guard let self else { return }
                if let rows { self.promptsSilent.remove(mac) } else { self.promptsSilent.insert(mac) }
                if let rows { self.apply(texts: rows, on: mac) }
            }
        }
    }

    public func apply(texts: ThreadTexts, on mac: Mac) {
        let changed = threadTexts[mac] != texts
        keepingSelection {
            threadTexts[mac] = texts
            forgetFound()
        }
        // The model reads these too after "route:", unless you have picked a row already.
        if routing, changed, !jumpMoved { return askAgain() }
        searchLocally()
    }

    /// The model reads which apps the pictures show after "route:".
    private func picturesChanged() { if routing { askAgain() } else { searchLocally() } }

    private func askAgain() {
        jumpPicks = nil
        scheduleJump()
    }

    /// Reads every Mac's archived list again, so a thread archived a minute ago, gone from the live list, is found.
    private func readArchived() {
        let paradev = paradev
        for mac in hosts.all where archivedReadAt[mac].map({ now().timeIntervalSince($0) > 30 }) ?? true {
            let started = now()
            Task { [weak self] in
                let list = try? await paradev.archived(on: mac)
                self?.apply(archived: list, on: mac, started: started)
            }
        }
    }

    /// Only words that ask, with nothing else to go on: "fix" may still be in a name.
    private func typedWords(_ description: Jump.Description) -> Set<String> {
        !description.describes && !hasPicture ? description.all : description.words
    }

    private func searchLocally() {
        let text = jumpText
        guard level == .jump || jumpLocal != nil else { return }
        let scope = jumpScope, description = scope.description
        var picture: Set<String> = []
        if scope.points, !scope.text.isEmpty {
            readPictures()
            for file in attachments { picture.formUnion(pictureWords[file] ?? []) }
        }
        let words = typedWords(description)
        let index = index
        let found = scope.searches(hasPicture: hasPicture)
            ? Jump.search(words, begun: scope.routing ? [:] : Jump.begun(scope.text, asking: !description.describes), picture: picture,
                          live: description.live, namesFirst: !scope.routing, in: index, texts: threadTexts) : []
        let best = picture.isEmpty ? nil
            : Jump.search([], picture: picture, live: description.live, in: index, texts: threadTexts).first
        keepingSelection { jumpLocal = (text, found.map(\.id), best?.id) }
    }

    /// Reads the attached pictures not read yet, and searches again as each comes back.
    private func readPictures() {
        guard let pictures else { return }
        for file in attachments where pictureWords[file] == nil && pictureReads[file] == nil {
            pictureReads[file] = Task { [weak self] in
                let text = await pictures.text(in: file)
                guard !Task.isCancelled, let self else { return }
                self.pictureWords[file] = Jump.pictureWords(text ?? "")
                self.pictureReads[file] = nil
                self.searchLocally()
                self.rememberShown()
            }
        }
    }

    /// Waits for the pictures being read, for tests and snapshots.
    public func waitForPictures() async {
        for read in Array(pictureReads.values) { await read.value }
    }

    /// A message is on disk with its screenshots, so they aren't offered again, however the send goes. `open` says the panel
    /// still shows it. One opened since may have attached them again, so they come off that draft.
    public func saved(_ message: ThreadMessage, open: Bool) {
        if open { usedScreenshots.formUnion(message.screenshotNames) } else { markUsed(message.screenshotNames) }
    }

    /// A message was refused after the panel closed: the next opening brings it back (`open()`). The `Outbox` has listed
    /// it by then; one it hasn't is listed here, so its words are never only in a call that ends.
    public func unsent(_ message: ThreadMessage) {
        if !messages.contains(where: { $0.id == message.id }) {
            var one = KeptMessage(message, at: now())
            one.state = .stopped
            apply(messages: [one] + messages)
        }
        returning = (message.id, now())
    }

    /// Return handed over a message, and it's being saved.
    public func saveStarted() {
        saving = true
        notice = nil
    }

    /// The save takes long enough to notice.
    public func saveSlow() {
        if saving { notice = "Saving it first. It's sent even if you close this." }
    }

    /// The message wasn't sent: it isn't on disk, or with `warned` it may have arrived already, which `why` says. The open
    /// field still has it, as the one listed under `id`.
    public func unsaved(_ message: ThreadMessage, as id: UUID, why: String, warned: Bool = false) {
        saving = false
        stays(message, as: id)
        resent = false
        returning = (id, now())
        if warned, self.warned?.id != id { self.warned = (id, now()) }
        notice = why
    }

    /// The message in the field was sent or discarded already. Another Return sends its words as a new one.
    public func ended(_ message: ThreadMessage, why: String) {
        saving = false
        stays(message, as: UUID())
        resent = true
        notice = why
    }

    /// An earlier Return is still sending the message in the field. It stays that message, so the next Return can't send
    /// its words a second time.
    public func underway(_ message: ThreadMessage) {
        saving = false
        stays(message, as: message.id)
        resent = false
        notice = Outbox.underway
    }

    private func stays(_ message: ThreadMessage, as id: UUID) {
        var message = message
        message.id = id
        retry = message
        sending = sending.map { (message, $0.screenshots) }
    }

    /// A message's file couldn't be deleted, so it's still in the list.
    public func discardFailed(_ why: String) { notice = "It couldn't be discarded: \(why)" }

    /// The description searched: the field, or the one a message field will go back to.
    private var jumpText: String {
        let text = if case .message = level { jumpQuery } else { query }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Workspaces arrived or left: searches again, and asks the model again only when there are threads it hasn't seen.
    private func threadsChanged() {
        let composing = if case .message = level { true } else { false }
        guard level == .jump || composing else { return }
        if Set(threads.filter(jumpScope.holds).map(\.id)).isSubset(of: jumpAsked) { return searchLocally() }
        jumpPicks = nil
        scheduleJump()
    }

    /// The word search at once, the model after a short pause in typing.
    private func scheduleJump() {
        jumpTask?.cancel()
        searchLocally()
        let text = jumpText, scope = jumpScope
        let threads = index.threads.filter { scope.holds($0.item) }
        jumpAsked = Set(threads.map(\.item.id))
        // The names can't answer "who is fixing this", and a half-typed "@fle" isn't a description yet.
        guard let finder, scope.routing ? !scope.text.isEmpty : scope.description.describes, mentionToken == nil, jumpPicks?.query != text,
              !(scope.routing && retry != nil) else {
            jumpSearching = false
            return
        }
        jumpSearching = true
        let debounce = debounce
        let names = Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        func project(_ item: QueueItem) -> String { item.workspace.projectId.flatMap { names[$0] } ?? "" }
        let list = threads.map { (id: $0.item.id, title: $0.title, project: project($0.item)) }
        let apps = screenshotApps.map(\.name), at = now()
        let open = !scope.routing ? [] : Jump.recent(threads.map(\.item)).prefix(GatewayThreadFinder.routed).map { item in
            RouteThread(id: item.id, title: item.name, project: project(item),
                        idleHours: item.workspace.activity.map { max(0, Int(at.timeIntervalSince($0) / 3600)) } ?? 999,
                        said: threadTexts[item.mac]?.excerpts[item.workspace.id] ?? ThreadExcerpt())
        }
        jumpTask = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            let ids = scope.routing ? await finder.route(scope.text, screenshots: apps, threads: open)
                : await finder.find(scope.text, threads: list)
            // Kept even when a message field opened meanwhile: jumpItems uses it only for this description.
            guard !Task.isCancelled, let self else { return }
            if scope.routing { self.routeSettled = self.now() }
            self.keepingSelection {
                self.jumpSearching = false
                if let ids { self.jumpPicks = (text, ids) }
            }
            self.rememberShown()
        }
    }

    /// Waits for a pending model search, for tests and snapshots.
    public func waitForJump() async {
        await jumpTask?.value
    }

    // MARK: Cache

    /// Notes a launch so its project ranks first next time, before Paradev reports the new workspace.
    public func noteLaunch(_ plan: LaunchPlan, workspace: CreatedWorkspace) {
        guard let projectId = plan.target.projectId else { return }
        let ws = Workspace(id: workspace.id, name: workspace.name ?? plan.prompt, projectId: projectId)
        latest[projectId] = (ws, plan.mac, now())
        rankAgain()
    }

    public func apply(projects: [Project]) {
        keepingSelection {
            self.projects = projects
            rankAgain()
        }
        projectsRead = true
        blocked = nil
    }
    public func apply(remoteProjects: [Project], for mac: Mac? = nil) {
        guard let mac = mac ?? hosts.other else { return }
        workerProjectIds[mac] = Set(remoteProjects.map(\.id))
    }
    public func apply(sick: Bool, for mac: Mac) { if sick { self.sick.insert(mac) } else { self.sick.remove(mac) } }
    public func apply(cap: Routing.Cap?) { self.cap = cap }
    public func apply(refreshed: Date) { refreshedAt = refreshed }
    public func apply(load: Double?, for mac: Mac) { loads[mac] = load }
    /// This Mac's load and cap as they are now, which only a choice between Macs needs.
    public func readLoad() {
        guard !hosts.isOne else { return }
        apply(load: Routing.localPerCore(), for: here)
        apply(cap: readCap())
    }

    /// The actions' board changed.
    public func apply(actions: [String: ActMark]) {
        if actions != self.actions { keepingSelection { self.actions = actions } }
    }

    /// `at` is when the reading began; nil is now. One that began before the last one applied says nothing new.
    public func apply(inbox reading: InboxReading, at: Date? = nil) {
        let at = at ?? now()
        if let asksReadAt, at < asksReadAt { return }
        asksReadAt = at
        inboxOff = reading.off
        unsure = unsure.filter { $0.value >= at }
        types = reading.types
        apply(asks: reading.questions)
    }

    public func apply(asks: [Ask]) {
        // Every reading may be the first to say how a press of yours went.
        named = Set(asks.compactMap { $0.isCodex ? $0.answer?.press : nil })
        keepingSelection {  // both at once: between them a reply has a row of its own
            for word in asks.compactMap({ $0.isCodex ? $0.answer : nil }) { hear(word) }
            self.asks = standing(asks)
        }
        inboxProblem = nil
        tellParts()
    }

    /// The questions changed, or were read again.
    private func tellParts() { for part in parts { part.asksChanged(in: self) } }

    // MARK: Presses on Codex questions

    /// Presses from before this run, or a snapshot's.
    public func keep(_ before: [KeptPress]) { pressed = before + pressed }

    /// Whether it's on the disk. `adding`: one that isn't saved isn't made here either, so your words stay where they were.
    @discardableResult
    func change(adding: Bool = false, _ edit: (inout [KeptPress]) -> Void) -> Bool {
        var next = pressed
        edit(&next)
        guard next != pressed else { return true }
        var saved = true
        do { try savePresses?(next) } catch {
            lastError = "Your replies couldn't be saved: \(error.localizedDescription)"
            saved = false
        }
        if saved || !adding { pressed = next }
        return saved
    }

    /// The questions with your own open press on each that a reading doesn't name: one read before the press reached
    /// the Inbox, or a press nobody has heard of yet.
    private func standing(_ asks: [Ask]) -> [Ask] {
        guard !pressed.isEmpty else { return asks }
        return asks.map { q in
            guard q.isCodex, let mine = pressed.last(where: { $0.question == q.id && !pressing.contains($0.press) }),
                  mine.word?.isOpen != false, q.answer?.press != mine.press else { return q }
            var q = q
            q.answer = mine.word ?? .unheard(mine.press)
            return q
        }
    }

    /// The Inbox's word on one press. One that's in, or a Take rec that isn't, needs keeping no more; a reply that isn't
    /// is yours again.
    private func hear(_ word: PressWord) {
        guard !pressing.contains(word.press), let kept = pressed.first(where: { $0.press == word.press }), kept.word != word else { return }
        change { all in
            guard let i = all.firstIndex(where: { $0.press == word.press }) else { return }
            if word.state == .sent || (word.givesBack && kept.text.isEmpty) { all.remove(at: i) } else { all[i].word = word }
        }
        if word.givesBack, kept.word?.givesBack != true { cameBack?(kept, word) }
    }

    /// The Inbox's word on the press just sent. A sent answer's question leaves, as Claude's does. Any other keeps its row,
    /// with the press's line.
    public func finished(_ answer: Answer, _ word: PressWord) {
        pressing.remove(word.press)
        let told = cameBack
        cameBack = nil  // The press's own toast says it.
        defer { cameBack = told }
        if word.state == .sent {
            hear(word)
            return finished(answer, refusal: nil)
        }
        answering.remove(answer.questionId)
        for part in parts { part.answerEnded(answer.questionId, in: self) }
        defer { tellParts() }
        keepingSelection {
            hear(word)
            sent = sent.filter { $0.value != answer.questionId }
            asks = asks.map { q in
                guard q.id == answer.questionId else { return q }
                // Another answer got in first, which is why this one didn't: that one stands.
                if word.givesBack, let other = q.answer, other.press != word.press, other.isOpen { return q }
                var q = q
                q.answer = word
                return q
            }
        }
        if word.givesBack { notice = "\(answer.workspace): \(word.line)" }
    }

    /// Whether your words are on the clipboard. Until they are, this is their last copy.
    public func copied(_ kept: KeptPress, _ done: Bool) {
        guard done else {
            notice = "Your reply couldn't be copied, so it's still here"
            return
        }
        keepingSelection { change { $0.removeAll { $0.press == kept.press } } }
        notice = "Copied your reply"
    }

    /// Asks the Inbox about each open press that its last reading didn't name.
    public func checkPresses() async {
        guard let inbox else { return }
        for kept in pressed where !pressing.contains(kept.press) && !named.contains(kept.press) && kept.word?.isOpen != false {
            guard let word = await inbox.check(kept.press, question: kept.question) else { continue }
            keepingSelection {
                hear(word)
                asks = asks.map { q in
                    guard q.id == kept.question, q.answer?.press == kept.press else { return q }
                    var q = q
                    q.answer = word
                    return q
                }
            }
        }
    }

    /// Keeps the highlight on the same row when a reading reorders the list, so Return and ⌘Return act on the
    /// row you were looking at. A row that left the list hands the highlight to the first row and says so.
    func keepingSelection(_ change: () -> Void) {
        let before = rows.indices.contains(selection) ? rows[selection] : nil
        let picked: Target? = if before?.kind == .auto { held } else { shownTarget(before) }
        let item: QueueItem? = if case .queue(let item)? = before?.kind { item } else { nil }
        let among = item.map { rowIds(at: $0.place) } ?? []
        change()
        guard let before else { return }
        if level == .jump {
            // Until you move it, the highlight stays on top as better answers arrive, so Return takes the best fit.
            // A row you picked that's gone leaves nothing picked, so a message isn't sent to whichever thread is first.
            let kept = jumpMoved ? rows.firstIndex(where: { $0.id == before.id }) : nil
            if jumpMoved, kept == nil {
                jumpMoved = false
                routeSettled = now()
            }
            selection = kept ?? 0
            return
        }
        guard level == .top else { return }
        if let picked {
            hold(picked)
        } else if let index = rows.firstIndex(where: { $0.id == before.id }) {
            selection = index
            // Another question, or the same on another screen: a ⌘Return now would answer something you haven't read.
            if case .queue(let after) = rows[index].kind, let item, item.question != nil,
               after.question?.id != item.question?.id || after.question?.hash != item.question?.hash {
                questionChanged()
            }
        } else if let item {
            land(item, among: among)
        } else if before.isKept {
            listChanged()  // It arrived.
        }
    }

    private func rowIds(at place: String) -> Set<String> { Set(items.lazy.filter { $0.place == place }.map(Self.rowId)) }

    /// The highlight back on `item`'s row, which may ask something else by now or be gone. A row its workspace didn't have
    /// before (`among`) is that row with a new question. One it had is another question, which you didn't pick.
    private func land(_ item: QueueItem, among: Set<String>) {
        if let index = rows.firstIndex(where: { $0.id == Self.rowId(item) }) {
            selection = index
            if case .queue(let after) = rows[index].kind, item.question != nil, after.question?.id != item.question?.id { questionChanged() }
            return
        }
        let new = rows.indices.filter { i in
            if case .queue(let shown) = rows[i].kind { shown.place == item.place && !among.contains(rows[i].id) } else { false }
        }
        guard new.count == 1 else { return listChanged() }
        selection = new[0]
        // A row that had no question to read gives you nothing to take back, unless it had changed already.
        if item.question != nil {
            questionChanged()
        } else if changedRow == Self.rowId(item) {
            changedRow = rows[selection].id
        }
    }

    private func questionChanged() {
        changedRow = selectedRow?.id
        notice = "The question in this row changed"
    }

    /// The row you were on is gone: the first row is one you haven't read.
    private func listChanged() {
        selection = 0
        changedRow = rows.first?.id
        notice = "The list changed"
    }

    /// Puts the highlight on a project you picked, wherever the list has it now.
    private func hold(_ target: Target) {
        kept = target
        let index = rows.firstIndex { shownTarget($0) == target }
        // Its project is gone: the leading row, never a workspace above it.
        selection = index ?? rows.firstIndex { $0.kind == .auto } ?? 0
        if index == nil { notice = "The list changed" } else if rows[selection].kind == .auto { held = target }
    }

    /// The project or scratch session a row starts.
    private func shownTarget(_ row: Row?) -> Target? {
        switch row?.kind {
        case .target(let target): target
        case .auto: autoTarget
        default: nil
        }
    }

    public func apply(inboxProblem: String) { self.inboxProblem = inboxProblem }

    /// The same question under a new hash, as the answer to send again. The Inbox's hash covers the whole screen
    /// tail, so a status line or spinner that moved after the last reading refuses a press, while its question id covers
    /// only the bottom of the screen (`questions.question_id`). What's asked or recommended can change above that part, so
    /// a press goes again only while the ask reads as it did to you, and a Take only while the recommendation does too, as
    /// on the phone. Any other goes back to you, with the new one shown.
    public func retry(_ answer: Answer) -> Answer? {
        guard let q = asks.first(where: { $0.id == answer.questionId }), !q.settled, q.open != false,
              let hash = q.hash, hash != answer.hash else { return nil }
        guard Self.same(answer.ask, q.ask), answer.action != .take || Self.same(answer.recommendation, q.recommendation) else { return nil }
        var again = answer
        again.hash = hash
        if answer.press != nil { again.press = PressWord.newPress() }
        return again
    }

    /// The same words but for how they're spaced. Words nobody could read are no match.
    private static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return a.split(whereSeparator: \.isWhitespace) == b.split(whereSeparator: \.isWhitespace)
    }

    /// The answered question's workspace, until `finished` drops the question.
    public func workspaceId(of answer: Answer) -> String? { asks.first { $0.id == answer.questionId }?.ws }

    /// Reads the Inbox afresh after a refusal, for `retry`.
    public func reread(after answer: Answer) async -> Answer? {
        let began = now()
        guard let inbox, let reading = try? await inbox.status() else { return nil }
        apply(inbox: reading, at: began)
        let again = retry(answer)
        // The refused press is over, and its words go with the new one.
        if let old = answer.press, let press = again?.press {
            let kept = change(adding: true) { all in
                if let i = all.firstIndex(where: { $0.press == old }) { all[i].press = press }
            }
            guard kept else { return nil }
            pressing.remove(old)
            pressing.insert(press)
        }
        return again
    }

    /// The Inbox's reply to a press. A sent answer's question leaves until the next reading; a refused one's row
    /// comes back, with the reason under the field.
    public func finished(_ answer: Answer, refusal: ActRefusal?) {
        let id = replying.removeValue(forKey: answer.questionId)
        answering.remove(answer.questionId)
        for part in parts { part.answerEnded(answer.questionId, in: self) }
        if refusal?.mayHaveArrived == true { unsure[answer.questionId] = now() }
        defer { tellParts() }
        guard let refusal else {
            keepingSelection {
                asks.removeAll { $0.id == answer.questionId }
                if let id {
                    pressing.remove(id)
                    change { $0.removeAll { $0.press == id } }
                }
            }
            return
        }
        let line = refusal.line
        keepingSelection {
            sent = sent.filter { $0.value != answer.questionId }
            // Your words are yours again, as after a Codex question's press that didn't go in.
            if let id {
                pressing.remove(id)
                change {
                    guard let i = $0.firstIndex(where: { $0.press == id }) else { return }
                    $0[i].word = PressWord(press: id, state: refusal.mayHaveArrived ? .unclear : .refused, line: line)
                }
            }
        }
        notice = refusal.mayHaveArrived ? "\(answer.workspace): \(line)" : "Not sent to \(answer.workspace): \(line)"
    }

    public func apply(workspaces list: [Workspace], on mac: Mac) {
        let before = workspaces[mac]
        keepingSelection {
            workspaces[mac] = list
            noteActivity(list, on: mac)
            if before != list { rankAgain() }
        }
        threadsChanged()
        // Once a sent row's workspace stops asking (Running, say), it no longer needs hiding.
        let asking = Set(Queue.items(workspaces: workspaces, questions: asks, now: now()).filter { $0.stage?.asks == true }.map(\.place))
        sent = sent.filter { asking.contains($0.key.split(separator: "|").prefix(2).joined(separator: "|")) }
        tellParts()
    }

    private func noteActivity(_ workspaces: [Workspace], on mac: Mac) {
        var merged = latest.filter { $0.value.mac != mac }
        for workspace in workspaces {
            guard let projectId = workspace.projectId, let activity = workspace.activity else { continue }
            if let existing = merged[projectId], existing.activity >= activity { continue }
            merged[projectId] = (workspace, mac, activity)
        }
        latest = merged
    }

    public func apply(about: [String: String]) { self.about = about }

    /// Shows the name and folder the stage hook just wrote, before the next `ws list` reads them back. A reading that
    /// started before this can't overwrite it, and a refresh in flight is followed by one more.
    public func renamed(workspace id: String, on mac: Mac, name: String, tags: String?) {
        mayHaveChanged(mac)
        guard var list = workspaces[mac], let index = list.firstIndex(where: { $0.id == id }) else { return }
        list[index].name = name
        list[index].tags = tags
        keepingSelection { workspaces[mac] = list }
    }

    /// Something may have changed a Mac's workspaces without saying what: a hook call that failed or timed out after it
    /// renamed. As `renamed` does, a `ws list` that started before this is dropped and a refresh in flight is followed by
    /// one more.
    public func mayHaveChanged(_ mac: Mac) {
        edits[mac, default: 0] += 1
        if refreshing { refreshAgain = true }
    }

    /// An archived list, or nil when the read failed, which keeps the last list. `started` is when the read began, since
    /// two can run at once and the older may answer last: it never replaces a newer list, nor clears a newer failure.
    public func apply(archived list: [Workspace]?, on mac: Mac, started: Date? = nil) {
        let started = started ?? now()
        if started >= archivedTriedAt[mac] ?? .distantPast {
            archivedTriedAt[mac] = started
            if list == nil { archivedSilent.insert(mac) } else { archivedSilent.remove(mac) }
        }
        guard let list, started >= archivedReadAt[mac] ?? .distantPast else { return }
        archivedReadAt[mac] = started
        guard archived[mac] != list else { return }
        keepingSelection {
            archived[mac] = list
            rankAgain()
        }
        threadsChanged()
    }

    /// What the detector sees, most sessions lately first: each project's note or README opening, how many sessions it
    /// got in two weeks, and its ten most recent workspace titles. A project with none in a month sends no titles.
    /// Reference checkouts and retired repos are left out (`ProjectNotes.detectable`).
    public var profiles: [ProjectProfile] { profiles(titles: 10, idleToo: false) }

    private func profiles(titles count: Int, idleToo: Bool) -> [ProjectProfile] {
        var recent: [String: [Workspace]] = [:]
        var seen: Set<String> = []
        for workspace in [workspaces, archived].flatMap({ $0.values.joined() }) where seen.insert(workspace.id).inserted {
            if let id = workspace.projectId { recent[id, default: []].append(workspace) }
        }
        let now = now()
        func started(_ workspace: Workspace, days: Int) -> Bool {
            workspace.created.map { now.timeIntervalSince($0) < Double(days) * 86400 } ?? false
        }
        return projects.filter(ProjectNotes.detectable).map { project in
            let list = recent[project.id] ?? []
            let live = list.contains { started($0, days: ProjectProfile.liveDays) }
            // By creation, then id: a session's activity moves every minute, which would miss the gateway's cache.
            let titles = list.sorted { ($0.created ?? .distantPast, $0.id) > ($1.created ?? .distantPast, $1.id) }
                .prefix(count).map {
                    // The gateway gets these. `idleToo`'s stay on this Mac, which matches them as typed.
                    String((idleToo ? $0.name : Redact.secrets($0.name)).prefix(ProjectProfile.titleLimit))
                }
            let limit = live ? ProjectProfile.aboutLimit : ProjectProfile.idleAboutLimit
            return ProjectProfile(id: project.id, name: project.name,
                                  about: ProjectNotes.note(project.id)?.about ?? String((about[project.id] ?? "").prefix(limit)),
                                  recent: live || idleToo ? titles : [],
                                  sessions: list.count { started($0, days: ProjectProfile.sessionDays) })
        }.sorted { ($1.sessions, $0.name, $0.id) < ($0.sessions, $1.name, $1.id) }
    }

    // MARK: Detection

    /// Asks the detector after a short pause in typing, shorter after a finished word, or after `longestWait` of typing
    /// without one, and sooner than that only while no sure answer stands. A prompt that starts with a project
    /// ("garden: …") or has an "@" mention has its target already.
    private func scheduleDetection() {
        detectionPause?.cancel()
        let prompt = prompt
        guard !prompt.isEmpty, namedTarget == nil else { return settleTyping() }
        // Back to words that have their answer.
        if let detection, detection.prompt == prompt { return settleTyping() }
        detecting = true
        // Back to words already asked about.
        if detections.contains(where: { $0.prompt == prompt }) { return }
        var wait = debounce
        if standing == nil {
            let since = unaskedSince ?? .now
            unaskedSince = since
            if query.last.map({ $0.isWhitespace || $0.isPunctuation }) == true { wait = wait * 3 / 7 }
            wait = max(.zero, min(wait, Self.longestWait - since.duration(to: .now)))
        }
        let rest = debounce - wait
        detectionPause = Task { [weak self] in
            try? await Task.sleep(for: wait)
            if let self, detections.count >= Self.mostAsks {
                try? await Task.sleep(for: rest)
            }
            guard !Task.isCancelled else { return }
            self?.ask(prompt)
        }
    }

    private func settleTyping() {
        detecting = false
        unaskedSince = nil
    }

    private func ask(_ prompt: String) {
        unaskedSince = nil
        detectionSerial += 1
        let serial = detectionSerial, apps = screenshotApps
        if detections.count > Self.mostAsks {
            drop(detections.removeLast())
        }
        let task = Task { await detect(prompt, apps: apps) }
        detections.append((serial, prompt, task))
        Task { [weak self] in
            let result = await task.value
            self?.answered(serial, prompt: prompt, result)
        }
    }

    /// Stops an ask nothing here needs, unless a launch waits on it.
    private func drop(_ ask: (serial: Int, prompt: String, task: Task<DetectionResult?, Never>)) {
        if !launched.contains(where: { $0.serial == ask.serial }) { ask.task.cancel() }
    }

    private func answered(_ serial: Int, prompt asked: String, _ result: DetectionResult?) {
        // Dropped, or the panel has moved on.
        guard let index = detections.firstIndex(where: { $0.serial == serial }) else { return }
        detections.remove(at: index)
        let current = asked == prompt
        // Nothing beats the answer for the words in the field; short of that, the newest counts.
        guard current || (serial > detectionSettled && detection?.prompt != prompt) else { return }
        // A name or a screenshot's app stands in for a model that didn't answer, not over a sure answer it gave before.
        let stale = result.map { $0.source != .model && standing != nil } ?? true
        func settle() {
            if !stale, let result, current || stands((asked, result)) {
                detection = (asked, result)
                detectionSettled = max(detectionSettled, serial)
            }
            if current { detecting = false }
        }
        // Elsewhere the highlight isn't on these rows.
        if level == .top { keepingSelection(settle) } else { settle() }
    }

    /// The screenshots changed, so no answer so far counts, nor one still out.
    private func forgetDetection() {
        detection = nil
        detections.forEach(drop)
        detections = []
    }

    /// The model's pick, or without one the project the prompt names, or the one a screenshot's app belongs to. Those
    /// two are wrong more often than right, so they're only ever a best guess.
    private func detect(_ prompt: String, apps: [ScreenshotApp]? = nil) async -> DetectionResult? {
        let apps = apps ?? screenshotApps, projects = projects
        let project = apps.lazy.compactMap { $0.project(in: projects) }.first
        if let result = await detector.detect(prompt: prompt, screenshots: apps.map(\.name), profiles: profiles) { return result }
        if let named = NameMatch.project(in: prompt, projects: projects.filter(ProjectNotes.detectable)) {
            return DetectionResult(projectId: named.id, confident: false, source: .name)
        }
        return project.map { DetectionResult(projectId: $0.id, confident: false, source: .screenshot) }
    }

    /// The project ParaDev Fleet's overlay may suggest for `text`, whose screenshots show `apps`: the one it starts with or
    /// mentions, else the detector's pick. Nil when nothing points anywhere.
    public func guess(_ text: String, apps: [ScreenshotApp]) async -> LaunchRules.Guess? {
        let (target, prompt, _) = Self.narrow(text, projects: projects, macs: sessionMacs)
        if let target {
            if case .project(let project) = target { return .init(project: project, sure: true, source: "prefix") }
            return .init(project: nil, sure: true, source: "prefix")
        }
        guard !prompt.isEmpty, let result = await detect(prompt, apps: apps) else { return nil }
        let project = result.projectId.flatMap { id in projects.first { $0.id == id } }
        if result.projectId != nil, project == nil { return nil }  // It left the list while the model thought.
        return .init(project: project, sure: result.confident, source: result.source.rawValue)
    }

    /// How a launched plan's project was picked: "picked by hand", or the detector's source and whether it was sure.
    public func how(_ plan: LaunchPlan) -> String {
        guard let result = picks[plan.prompt], target(for: result) == plan.target else { return "picked by hand" }
        return result.source.rawValue + (result.confident ? ", sure" : ", a guess")
    }

    /// Waits for the pending detections, for tests and snapshots.
    public func waitForDetection() async {
        await detectionPause?.value
        while let ask = detections.first {
            _ = await ask.task.value
            await Task.yield()
        }
    }

    /// Fills in a plan made before detection finished: the model's project, else the one the plan carries from the
    /// list, else a scratch session; then the "@Mac" you named when it has that project, else the Mac by the load rule.
    /// The ask its Return found or made is used.
    public func resolve(_ plan: LaunchPlan) async -> LaunchPlan {
        guard plan.detect else { return plan }
        var result: DetectionResult?, held = false
        if let index = launched.firstIndex(where: { $0.plan == plan && !$0.taken }) {
            launched[index].taken = true
            let launch = launched[index]
            result = await launch.task.value
            held = launch.held
            launched.removeAll { $0.serial == launch.serial && $0.taken }
        } else {
            result = await detect(plan.prompt)
        }
        // An unsure answer, or none, leaves the project the row showed at Return.
        // With screenshots, which the ranking can't see, an unsure one counts (`leads`), except that a screenshot's app
        // alone doesn't beat a sure answer you saw.
        if let ranked = plan.target.projectId, result.map({
            !$0.confident && ($0.source == .name || plan.attachments.isEmpty || ($0.source == .screenshot && held))
        }) ?? true {
            result = DetectionResult(projectId: ranked, confident: false, source: .ranking)
        }
        picks[plan.prompt] = result
        let target = result.map(target(for:)) ?? .scratch
        return LaunchPlan(target: target, prompt: plan.prompt, agent: plan.agent, mac: route(target, pinned: plan.pinned, words: plan.prompt),
                          attachments: plan.attachments, unchecked: plan.unchecked, model: plan.model, priority: plan.priority, pinned: plan.pinned, opens: plan.opens)
    }

    /// Reloads projects, workspaces, and both loads in parallel, applying each as it arrives. With `again`, a call
    /// while a refresh runs has it read once more instead of returning.
    public func refresh(again: Bool = false) async {
        guard !refreshing else {
            // A notice may have arrived after the running read's lists started: read once more after it.
            if again { refreshAgain = true }
            return
        }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshAgain = false
            let started = now()
            await readAll()
            refreshedAt = started
        } while refreshAgain
    }

    private func readAll() async {
        let started = edits
        let startedAt = now()
        findHook()
        readLoad()
        let paradev = paradev
        let here = here, workers = hosts.workers
        let nowSeconds = now().timeIntervalSince1970
        enum Result: Sendable {
            case projects([Project]), remoteProjects(Mac, [Project]), remoteLoad(Mac, Double?, sick: Bool, defaults: [Agent: ModelPick]?), failed(String, Setup?)
            case remoteProjectsFailed(Mac, String)
            case host(Mac, list: [Workspace]?, error: String?, setup: Setup? = nil, facts: HookFacts?)
            case inbox(InboxReading), inboxFailed(String)
            case archived(Mac, [Workspace]?)
        }
        let inbox = inbox
        let macs = hosts.all
        let hook = hook
        // The facts command lists every marked workspace the hook knows; these ids add the ones the rows show marked.
        let marked = Dictionary(uniqueKeysWithValues: macs.map { mac in
            (mac, (workspaces[mac] ?? []).filter { Priority.of(name: $0.name).level != nil }.map(\.id))
        })
        await withTaskGroup(of: Result.self) { group in
            group.addTask {
                do { return .projects(try await paradev.projects(on: here)) } catch {
                    return .failed(error.localizedDescription, (error as? ParadevError)?.setup)
                }
            }
            for mac in workers {
                group.addTask {
                    do { return .remoteProjects(mac, try await paradev.projects(on: mac)) } catch {
                        return .remoteProjectsFailed(mac, error.localizedDescription)
                    }
                }
            }
            if let inbox {
                group.addTask {
                    do { return .inbox(try await inbox.status()) } catch { return .inboxFailed("The Inbox didn't answer") }
                }
            }
            for mac in macs where archivedReadAt[mac].map({ startedAt.timeIntervalSince($0) >= Self.archivedEvery }) ?? true {
                group.addTask {
                    // A Mac that doesn't answer keeps its last list.
                    .archived(mac, try? await paradev.archived(on: mac))
                }
            }
            for mac in macs {
                let ids = marked[mac] ?? []
                group.addTask {
                    async let facts = LauncherModel.facts(hook, on: mac, ids: ids)
                    do {
                        let list = try await paradev.workspaces(on: mac)
                        return .host(mac, list: list, error: nil, facts: await facts)
                    } catch {
                        return .host(mac, list: nil, error: error.localizedDescription, setup: (error as? ParadevError)?.setup, facts: await facts)
                    }
                }
            }
            for mac in workers {
                group.addTask {
                    let result = await paradev.runner.run("/usr/bin/ssh", [
                        "-o", "BatchMode=yes", "-o", "ConnectTimeout=2", mac.sshAlias, Routing.remoteRead,
                    ], timeout: 6)
                    // The read's last step (the health check's time) may fail on a Mac without it; the load still counts.
                    let load = Routing.perCore(sysctl: result.output)
                    return .remoteLoad(mac, load, sick: Routing.sick(remote: result.output, now: nowSeconds),
                                       defaults: ModelPick.defaults(remote: result.output))
                }
            }
            for await result in group {
                switch result {
                case .projects(let list): apply(projects: list)
                case .remoteProjects(let mac, let list): apply(remoteProjects: list, for: mac)
                case .host(let mac, let list, let error, let setup, let facts):
                    if let error { lastError = error }
                    if mac == here { listBlocked = setup }
                    if list == nil { silent.insert(mac) } else { silent.remove(mac) }
                    // A local change landed after this read started, so the list may predate it.
                    let current = edits[mac, default: 0] == started[mac, default: 0] ? list : nil
                    if let current { apply(workspaces: current, on: mac) }
                    if current != nil || facts != nil, !mac.hostId.isEmpty { hostRead?(mac, current, facts, startedAt) }
                case .remoteLoad(let mac, let load, let sick, let defaults):
                    if let defaults { apply(defaults: defaults, on: mac) }
                    apply(load: load, for: mac)
                    apply(sick: sick, for: mac)
                case .failed(let message, let setup):
                    lastError = message
                    blocked = setup
                case .remoteProjectsFailed(let mac, let message):
                    // An old list could name a project that's gone, so that Mac has none until a list reads.
                    workerProjectIds[mac] = nil
                    lastError = message
                case .inbox(let reading): apply(inbox: reading, at: startedAt)
                case .archived(let mac, let list): apply(archived: list, on: mac, started: startedAt)
                case .inboxFailed(let message): apply(inboxProblem: message)
                }
            }
        }
        await checkPresses()
        let paths = projects.compactMap { project in project.path.map { (project.id, $0) } }
        let about = await Task.detached {
            Dictionary(paths.map { ($0.0, ProjectAbout.read(path: $0.1)) }, uniquingKeysWith: { a, _ in a })
        }.value
        apply(about: about)
        let images = await Task.detached { ProjectImages.load() }.value
        if images != self.images { self.images = images }
    }

    private nonisolated static func facts(_ hook: StageHook?, on mac: Mac, ids: [String]) async -> HookFacts? {
        await hook?.facts(on: mac, ids: ids)
    }
}
