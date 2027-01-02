import AppKit
import LauncherCore
import SwiftUI

/// What a toast says. A value, so the words on their way out keep saying the old thing while the new ones blend in.
struct ToastNote: Equatable {
    var title = ""
    var detail = ""
    var spinning = false
    var failed = false
    /// How many lines the detail may take, when not the usual. A call's problems show every reason whole: nothing else says why.
    var lines: Int?
    /// An error keeps a third line: its end can be the reason.
    var limit: Int { lines ?? (failed ? 3 : 2) }
    /// A symbol in place of the check or the warning: ▶ for a prepared action's open (ActToast).
    var symbol: String?
    /// Draws the symbol grey: nothing went wrong, and nothing happened either.
    var muted = false
    /// The queue's: a click opens the session.
    var queued = false
    /// An × dismisses it: the queue's, and one that stands.
    var closes = false
    /// A shortcut, as keycaps before the detail.
    var keys: String?
    var titleLines = 1
    /// Enough lines for a prepared action's label, 80 characters at most, in its widest letters: you can't do a step that's cut.
    static let wholeLabel = 5
    /// ⌃⌥L, at the end of the words, while it opens this toast.
    var hint: KeyHint?
    /// A starting session's, drawn with its project's picture and a ring in place of the symbol and the detail.
    var launch: LaunchNote?
}

@Observable
final class ToastState {
    /// Where the glass is.
    enum Pose {
        /// Behind the notch, or above the top edge of a display without one.
        case away
        /// The prompt's row in the launcher's panel, where a launch's toast starts (Flight).
        case prompt
        case out
    }

    var note = ToastNote()
    /// Counts the notes, so each one's words blend into the next's.
    var turn = 0
    var pose = Pose.away
    /// The prompt it starts as, and where that is in the window: down from the top edge, and off the middle.
    struct Start {
        let row: Flight.Prompt
        let top: CGFloat
        let x: CGFloat
    }
    var start: Start?
    /// Whether the prompt's words show.
    var prompted = false
    /// The words come after the glass opens and go before it closes.
    var words = false
    /// The menu bar's height on the toast's display, which the glass hangs under.
    var bar: CGFloat = 0
    /// The notch, or nil on a display without one.
    var notch: CGSize?
}

/// A small glass toast at the top of the pointer's display, so launch feedback
/// needs no notification permission. It never takes focus. Clicking a
/// "Started" toast opens the workspace; clicking any other one dismisses it.
/// On Return it starts as the prompt and flies up; any other toast grows out
/// of the notch. Its words blend into the next ones, and it leaves by closing back
/// into the notch. The window reaches the display's top edge and stays put:
/// only the glass inside it moves.
///
/// It shows two kinds. A launch, a send, an error, an action or a call shows at
/// once in place of whatever is up. A session's ping comes through `queue`,
/// which waits for the others and for the user to be at the Mac (ToastQueue).
/// Important sessions are the card's (UrgentCard.swift).
///
/// A prepared action you opened stands: any other toast shows over it for its
/// own time, and then it comes back, until its step ends or you dismiss it.
final class Toaster: NSObject, LaunchReporter {
    private let panel: NSPanel
    private let state = ToastState()
    /// Opens a session from its toast.
    var openWorkspace: (String, Mac) async throws -> Void
    let model: LauncherModel
    private var onClick: (() -> Void)?
    private var dismissal: Task<Void, Never>?
    private var generation = 0
    /// Whether the toast is up or arriving, as opposed to gone or leaving.
    var showing = false
    /// On its way from the launcher's panel, in a window that reaches down to it.
    var flying = false
    /// Counts the toasts that came up, so a late step of one's arrival leaves the next one alone.
    private var arrivals = 0
    /// Until when the last note's words may still show, so a click could mean either one.
    private var blendsUntil: TimeInterval = 0
    /// Counts the glass's height changes, so only the last one shrinks the window.
    private var fits = 0
    /// The glass's height once it's out.
    private var height: CGFloat = 70
    /// Pings, which wait for their turn.
    let queue = ToastQueue()
    /// The queue's toast while it's up.
    private var queued: QueuedToast?
    /// A click on the toast that's up opens a session, and so does ⌃⌥L: the queue's, a launch's, a sent message's.
    private var opensSession = false {
        didSet { if oldValue, !opensSession { hintUntil = ProcessInfo.processInfo.systemUptime + Self.settle } }
    }
    /// Until when the hint of one that just gave up its place may still show.
    private var hintUntil: TimeInterval = 0
    /// What its toast stands for: something you have to do, until it's done.
    var standing: (record: Standing, note: ToastNote)?
    struct Standing {
        var key: UrgentBoard.Key
        var id: String
        /// When the user pressed.
        var since: Date
        /// Whether the session's Mac could say that it was still the action.
        var reading = ActReading.current
        var unsure: Bool { reading != .current }
    }
    /// The standing toast is the one that's up.
    var stands = false
    /// The ✓s still to show, one after the other.
    var ticks = Ticks<(note: ToastNote, seconds: Double?)>()
    private let looks = QueueLooks()
    /// `--show-toast`: the user counts as there, since a Mac being recorded has no one at its keyboard.
    var rehearsing = false
    /// Opens a queued toast's workspace.
    var open: (UrgentBoard.Key) -> Void = { _ in }
    /// The urgent card's frame while it shows. A queued toast keeps beside it.
    var card: () -> CGRect? = { nil }
    /// The hint of the key that opens a session's toast now, nil while none does (UrgentCard.toastHint).
    var hint: () -> KeyHint? = { nil }
    /// Quieter than the urgent card's Glass.
    static let sound = "Purr"
    /// A project's picture by its ID, for a launch's toast.
    var picture: (String) -> NSImage? = { _ in nil }
    static let width: CGFloat = 360
    /// The glass hangs this far under the menu bar.
    static let gap: CGFloat = 12
    /// How long the glass takes to change shape or leave, with its spring settled.
    static let settle: TimeInterval = 0.55
    /// How long the old words take to go when the note changes.
    static let blend: TimeInterval = 0.4
    /// How long after the glass starts out of the notch its words can be read.
    static let arrive: TimeInterval = 0.44
    /// How long new glass sits behind the notch before it comes out.
    static let warmup: TimeInterval = 0.05
    /// How long a started session's toast stays.
    static let startedSeconds: Double = 3

    init(launcher: Launcher, model: LauncherModel) {
        openWorkspace = { try await launcher.open(workspace: $0, on: $1) }
        self.model = model
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width + 2 * Look.shadowMargin, height: 130 + Look.shadowMargin),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The view draws the shadow in a clear margin (`GlassShadow`).
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: ToastView(state: state, onTap: { [weak self] in self?.tapped() },
                                                        onDismiss: { [weak self] in self?.dismissed() },
                                                        onHeight: { [weak self] height in self?.fit(height: height) }))
        hosting.sizingOptions = []
        panel.contentView = hosting
        queue.scene = { [weak self] in self?.scene() ?? .init(busy: true) }
        queue.draw = { [weak self] in self?.draw($0) ?? false }
        queue.redraw = { [weak self] in self?.redraw($0) }
        queue.hide = { [weak self] in self?.hide() }
        queue.watch = { [weak self] in self?.watch($0) }
    }

    func finding(_ plan: LaunchPlan, id: UUID) {
        show(note(plan, .finding, id: id))
    }

    func launchStarted(_ plan: LaunchPlan, id: UUID) {
        show(note(plan, .naming, id: id))
    }

    /// Only the launch's own toast takes the name. Another toast over it, or a click that closed it, isn't undone.
    func launchNamed(_ plan: LaunchPlan, id: UUID, title: String) {
        guard showing, state.note.launch?.id == id, state.note.launch?.step == .naming else { return }
        blend(note(plan, .creating, id: id, title: title))
    }

    /// A launch's toast at `step`.
    func note(_ plan: LaunchPlan, _ step: LaunchNote.Step, id: UUID, title: String = LaunchNote.starting, exists: Bool = false) -> ToastNote {
        Self.note(plan, step, id: id, title: title, picture: plan.target.projectId.flatMap(picture), exists: exists)
    }

    static func note(_ plan: LaunchPlan, _ step: LaunchNote.Step, id: UUID = UUID(), title: String = LaunchNote.starting, picture: NSImage?,
                     exists: Bool = false) -> ToastNote {
        ToastNote(title: title, launch: LaunchNote(plan, step, id: id, picture: picture, exists: exists))
    }

    func launchSucceeded(_ plan: LaunchPlan, id: UUID, workspace: CreatedWorkspace, title: String) {
        model.noteLaunch(plan, workspace: workspace)
        let how = model.how(plan)
        log.notice("Created \(workspace.id, privacy: .public) on \(plan.mac.label, privacy: .public) in \(plan.target.label, privacy: .public) (\(how, privacy: .public))")
        let note = self.note(plan, .started, id: id, title: workspace.name ?? title, exists: workspace.alreadyExists)
        // ⌘Return's own open is the only one: a click while it's pending would bring the workspace back later.
        if plan.opens { show(note, for: Self.startedSeconds) } else { show(note, for: Self.startedSeconds, opening: workspace.id, on: plan.mac) }
        // A refused open replaces this toast with its error.
        if plan.opens { open(workspace.id, on: plan.mac) }
    }

    func launchFailed(_ plan: LaunchPlan, message: String) {
        log.error("Create failed for \(plan.target.label, privacy: .public): \(message, privacy: .public)")
        let what = plan.target.projectId == nil ? "the scratch session" : "the \(plan.target.label) session"
        show(title: "Couldn't start \(what)", detail: message, failed: true, for: 15)
    }

    func launchSkipped(_ plan: LaunchPlan, arguments: [String]) {
        let line = arguments.map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ")
        log.notice("Dry run: paradev \(line, privacy: .public)")
        show(title: "Dry run: \(plan.target.label) on \(plan.mac.label)", detail: line, for: 8)
    }

    private func tick(_ next: (note: ToastNote, seconds: Double?)) {
        show(next.note, for: next.seconds)
        ticks.up = true
    }

    /// A ✓. One that comes while another is up waits until that one's time is over.
    func finished(_ note: ToastNote, for seconds: Double?) {
        if let first = ticks.add((note, seconds)) { tick(first) }
    }

    /// The standing toast's step is over, or the user answered in its workspace.
    func takeDownStep() {
        guard standing != nil else { return }
        standing = nil
        if stands { hide() }
    }

    func show(error message: String) {
        show(title: "Paradev launcher", detail: message, failed: true, for: 10)
    }

    /// A message Jump to or "route:" typed into a thread's agent. A click opens the thread.
    func sent(_ message: ThreadMessage) {
        show(Self.sent(message), for: 5, opening: message.workspaceId, on: message.mac)
    }

    /// Codex is taking a message, which can take a minute. The answer's toast takes this one's place.
    func sending(_ message: ThreadMessage) { show(Self.sending(message)) }

    /// A message with a row, or one sent again, had arrived.
    func arrived(_ message: ThreadMessage) {
        show(Self.arrived(message), for: 5, opening: message.workspaceId, on: message.mac)
    }

    /// The same, but Codex only has it in its queue, so it can still be lost.
    func waiting(_ message: ThreadMessage) {
        show(Self.waiting(message), for: 5, opening: message.workspaceId, on: message.mac)
    }

    /// A message has a row now: not sent, or nobody can say. A click brings it back, or opens the thread to check. A session's
    /// prompt has no thread, so a click brings it back.
    func kept(_ one: KeptMessage, on mac: Mac, bringBack: @escaping () -> Void) {
        guard one.mayHaveArrived, !one.launch else { return show(Self.kept(one), for: 15, onClick: bringBack) }
        show(Self.kept(one), for: 15, opening: one.workspaceId, on: mac)
    }

    static func sending(_ message: ThreadMessage) -> ToastNote {
        ToastNote(title: "Sending to \(message.name)", detail: line(message), spinning: true)
    }

    static func sent(_ message: ThreadMessage) -> ToastNote {
        ToastNote(title: "Sent to \(message.name)", detail: line(message))
    }

    static func arrived(_ message: ThreadMessage) -> ToastNote {
        ToastNote(title: "Sent to \(message.name)", detail: "It arrived, so there's nothing to send again.")
    }

    static func waiting(_ message: ThreadMessage) -> ToastNote {
        ToastNote(title: "Waiting in \(message.name)", detail: "Codex has it in its queue, so there's nothing to send again.")
    }

    static func kept(_ one: KeptMessage) -> ToastNote {
        // One line for most names. Wide letters wrap, so the "?" always shows.
        ToastNote(title: one.toastTitle, detail: one.toast, failed: true, lines: 5, titleLines: 3)
    }

    private static func line(_ message: ThreadMessage) -> String {
        message.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }

    /// A press the Inbox refused after the panel closed.
    func refused(_ answer: Answer, reason: String) {
        show(title: "Not confirmed: \(answer.workspace)", detail: reason, failed: true, for: 10)
    }

    /// On Return, the launch's first toast starts as the prompt's row and flies to its place. `covered` runs once its
    /// glass is over the panel, for the panel to close.
    func fly(_ plan: LaunchPlan, id: UUID, from prompt: Flight.Prompt, covered: @escaping () -> Void) {
        if queued != nil {
            letGo()
            queue.cut()
        }
        stands = false
        generation += 1
        dismissal?.cancel()
        opensSession = false
        onClick = nil
        arrivals += 1
        let arrival = arrivals
        (showing, flying) = (true, true)
        // The panel's display, which the pointer may have left since.
        let screen = NSScreen.screens.first { NSMouseInRect(NSPoint(x: prompt.frame.midX, y: prompt.frame.midY), $0.frame, false) }
        place(on: screen)
        // Down to the prompt and as wide, with the toast's own middle.
        let spot = panel.frame, half = max(abs(prompt.frame.minX - spot.midX), abs(prompt.frame.maxX - spot.midX)) + Look.shadowMargin
        let bottom = min(spot.minY, prompt.frame.minY - Look.shadowMargin)
        panel.setFrame(NSRect(x: spot.midX - half, y: bottom, width: 2 * half, height: spot.maxY - bottom), display: false)
        let first = note(plan, plan.detect ? .finding : .naming, id: id)
        still {
            state.note = first
            state.turn += 1
            state.start = .init(row: prompt, top: spot.maxY - prompt.frame.maxY, x: prompt.frame.midX - spot.midX)
            (state.pose, state.words, state.prompted) = (.prompt, false, true)
        }
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.display()
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + Flight.lift) { [weak self] in
            covered()
            guard let self, self.arrivals == arrival else { return }
            withAnimation(Flight.path) { self.state.pose = .out }
            withAnimation(Flight.promptGoes) { self.state.prompted = false }
            withAnimation(Flight.wordsCome) { self.state.words = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + Flight.landed) { [weak self] in
                guard let self, self.arrivals == arrival else { return }
                self.flying = false
                self.state.start = nil
                if self.showing { self.place(on: screen) }
            }
        }
    }

    private func still(_ change: () -> Void) {
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant, change)
    }

    /// Whether what shows is what a click or ⌃⌥L would act on.
    private var settled: Bool { !flying && ProcessInfo.processInfo.systemUptime >= blendsUntil }

    private static func screen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func open(_ id: String, on mac: Mac) {
        Task {
            do { try await openWorkspace(id, mac) } catch { show(error: error.localizedDescription) }
        }
    }

    func show(title: String, detail: String, spinning: Bool = false, failed: Bool = false, lines: Int? = nil,
              symbol: String? = nil, muted: Bool = false, for seconds: Double?, onClick: (() -> Void)? = nil) {
        show(ToastNote(title: title, detail: detail, spinning: spinning, failed: failed, lines: lines, symbol: symbol, muted: muted),
             for: seconds, onClick: onClick)
    }

    /// Shows a session's note: a click opens it, and so does ⌃⌥L while the urgent card has no rows.
    func show(_ note: ToastNote, for seconds: Double, opening id: String, on mac: Mac) {
        show(note, for: seconds, opening: { [weak self] in self?.open(id, on: mac) })
    }

    func show(_ note: ToastNote, for seconds: Double, opening: @escaping () -> Void) {
        var note = note
        note.hint = hint()
        show(note, for: seconds, onClick: opening)
        opensSession = true
    }

    /// Shows the note until the next one, or for `seconds`.
    func show(_ note: ToastNote, for seconds: Double? = nil, onClick: (() -> Void)? = nil) {
        let wasAside = queued != nil || stands
        if queued != nil {
            letGo()
            queue.cut()
        }
        stands = false
        ticks.up = false
        generation += 1
        opensSession = false
        self.onClick = onClick
        dismissal?.cancel()
        if showing {
            // One beside the urgent card gives its place up for the middle, where the launcher's panel flies to.
            if wasAside, let screen = Self.screen(),
               abs(panel.frame.minX + Look.shadowMargin - (screen.frame.midX - Self.width / 2)) > 0.5 { place() }
            if note != state.note { blend(note) }
        } else {
            appear(note)
        }
        if let seconds {
            dismissal = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { self?.hide() }
            }
        }
    }

    /// The words change in the glass that's up.
    func blend(_ note: ToastNote) {
        blendsUntil = ProcessInfo.processInfo.systemUptime + Self.blend
        // The same launch a step on: its picture and ring stay, and its changed words blend by themselves (LaunchWords).
        let same = note.launch != nil && note.launch?.id == state.note.launch?.id
        withAnimation(reduceMotion ? .easeOut(duration: 0.18) : ToastView.morph) {
            state.note = note
            if !same { state.turn += 1 }
        }
    }

    // MARK: The queue's toasts

    static func note(_ toast: QueuedToast, hint: KeyHint?) -> ToastNote {
        ToastNote(title: toast.first.title, detail: AskWords.fit(toast.first.body, ToastWords.fits), lines: ToastWords.queuedLines,
                  symbol: toast.first.symbol, queued: true, closes: true, titleLines: ToastNote.wholeLabel, hint: hint)
    }

    /// Whether ⌃⌥L is this toast's. One fading out or being replaced keeps the key until its hint is gone, and a press
    /// then does nothing: it must not open a hidden urgent wait instead.
    var takesKey: Bool { opensSession || ProcessInfo.processInfo.systemUptime < hintUntil }

    /// The queue's toast gives up its place, to nothing or to another toast.
    private func letGo() {
        queued = nil
        opensSession = false
    }

    /// ⌃⌥L: the same as a click on the toast.
    func openByKey() {
        guard opensSession else { return }
        tapped()
    }

    /// The card's rows came or went, and with them whether ⌃⌥L opens the toast.
    func hintMayHaveChanged() {
        guard showing, opensSession else { return }
        let hint = hint()
        guard state.note.hint != hint else { return }
        withAnimation(.easeOut(duration: 0.18)) { state.note.hint = hint }
    }

    /// False with no display to draw on, or no room beside the urgent card.
    private func draw(_ toast: QueuedToast) -> Bool {
        queued = toast
        guard let screen = Self.screen(), left(on: screen) != nil else {
            queued = nil
            return false
        }
        generation += 1
        dismissal?.cancel()
        onClick = { [weak self] in self?.open(toast.first.key) }
        opensSession = true
        if stands, showing {  // Over the standing one, in its place.
            stands = false
            blend(Self.note(toast, hint: hint()))
            cardMoved()
        } else {
            appear(Self.note(toast, hint: hint()))
        }
        if toast.sound { Chime.app.ring(Self.sound) }
        return true
    }

    /// The queue changed the words of the toast that's up.
    private func redraw(_ toast: QueuedToast) {
        guard queued != nil, showing else { return }
        queued = toast
        onClick = { [weak self] in self?.open(toast.first.key) }
        blend(Self.note(toast, hint: hint()))
    }

    private func scene() -> ToastQueue.Scene {
        let glass = NSRect(x: panel.frame.minX + Look.shadowMargin, y: panel.frame.maxY - state.bar - Self.gap - height, width: Self.width, height: height)
        return .here(busy: panel.isVisible && queued == nil && !stands,
                     pointerOver: queued != nil && glass.contains(NSEvent.mouseLocation), rehearsing: rehearsing)
    }

    private func watch(_ on: Bool) {
        looks.run(on) { [weak self] in self?.queue.look() }
    }

    /// The glass's left edge: the middle, or beside the urgent card for a queued or standing toast. nil when there's no
    /// room there.
    private func left(on screen: NSScreen) -> CGFloat? {
        let middle = screen.frame.midX - Self.width / 2
        guard queued != nil || stands else { return middle }
        // Room for the tallest one, since the glass's height comes after its place.
        return ToastSpot.left(width: Self.width, height: 160, top: screen.visibleFrame.maxY - Self.gap, screen: screen.frame, card: card())
    }

    /// The urgent card came up or moved: a queued or standing toast it would touch moves beside it. With no room there a
    /// queued one waits, and a standing one stays where it is.
    func cardMoved() {
        guard queued != nil || stands, showing, let screen = panel.screen else { return }
        guard let left = left(on: screen) else {
            if stands { return }
            queue.cut()
            return hide()
        }
        let x = left - Look.shadowMargin
        guard abs(panel.frame.minX - x) > 0.5 else { return }
        state.notch = nil
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: panel.frame.minY), size: panel.frame.size), display: true, animate: !reduceMotion)
    }

    private func dismissed() {
        guard showing, settled else { return }
        dropStanding()
        hide()
    }

    /// The user dismissed the standing toast itself, so it doesn't come back.
    private func dropStanding() {
        if stands { standing = nil }
    }

    /// Out of the notch.
    private func appear(_ note: ToastNote) {
        showing = true
        arrivals += 1
        let arrival = arrivals
        flying = false
        // Glass takes about three frames to reach the screen. They pass behind the notch, so the first
        // glass seen is still coming out of it.
        let wait = reduceMotion ? 0 : Self.warmup
        blendsUntil = ProcessInfo.processInfo.systemUptime + wait + (reduceMotion ? 0.18 : Self.arrive)
        place()
        still {
            state.note = note
            state.turn += 1
            state.start = nil
            (state.pose, state.words) = (.away, false)
        }
        panel.orderFrontRegardless()
        // On the next turn of the run loop, since SwiftUI misses a change there and back within one frame.
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.showing, self.arrivals == arrival else { return }
            if self.reduceMotion {
                withAnimation(.easeOut(duration: 0.18)) { (self.state.pose, self.state.words) = (.out, true) }
            } else {
                withAnimation(.spring(duration: 0.5, bounce: 0.24)) { self.state.pose = .out }
                // Once the glass is tall enough for the last line.
                withAnimation(.easeOut(duration: 0.2).delay(0.24)) { self.state.words = true }
            }
        }
    }

    /// The window at the top edge of a display, the pointer's by default.
    private func place(on display: NSScreen? = nil) {
        guard let screen = display ?? Self.screen() else { return }
        let middle = screen.frame.midX - Self.width / 2, left = left(on: screen) ?? middle
        state.bar = screen.frame.maxY - screen.visibleFrame.maxY
        // Beside the urgent card it's not under the notch, so it drops from the top edge.
        state.notch = left == middle ? screen.notch : nil
        let size = NSSize(width: Self.width + 2 * Look.shadowMargin, height: windowHeight)
        panel.setFrame(NSRect(x: left - Look.shadowMargin, y: screen.frame.maxY - size.height, width: size.width, height: size.height),
                       display: false)
    }

    private var windowHeight: CGFloat { state.bar + Self.gap + height + Look.shadowMargin }

    private func tapped() {
        // A second click as it leaves does nothing, nor does one while two notes' words show or before the first one's do: it
        // could open the wrong session.
        guard showing, settled else { return }
        let action = onClick
        dropStanding()
        hide()
        action?()
    }

    /// The words go, then the glass closes into the notch. Over a standing toast, that one's words come back instead.
    func hide() {
        generation += 1
        let hiding = generation
        dismissal?.cancel()
        onClick = nil
        opensSession = false
        if queued != nil {
            letGo()
            queue.closed()
        }
        if let next = ticks.next() { return tick(next) }
        if let standing, !stands, showing {
            stands = true
            blend(standing.note)
            return cardMoved()
        }
        (showing, stands) = (false, false)
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.2)) { (state.pose, state.words) = (.away, false) }
        } else {
            withAnimation(.easeOut(duration: 0.12)) { state.words = false }
            withAnimation(.spring(duration: 0.38, bounce: 0).delay(0.05)) { state.pose = .away }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { [weak self] in
            guard let self, self.generation == hiding else { return }
            self.panel.orderOut(nil)
        }
    }

    /// Keeps the window as tall as the glass needs: taller at once, shorter only when the glass has finished shrinking.
    private func fit(height: CGFloat) {
        guard height > 0, abs(height - self.height) > 0.5 else { return }
        self.height = height
        fits += 1
        let fitting = fits
        if windowHeight > panel.frame.height { return resize() }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { [weak self] in
            guard let self, self.fits == fitting else { return }
            self.resize()
        }
    }

    private func resize() {
        let frame = panel.frame, height = windowHeight
        // One that's flying takes its size as it lands.
        guard !flying, abs(frame.height - height) > 0.5 else { return }
        panel.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height), display: panel.isVisible)
    }
}

extension Chime {
    /// The launcher's one player, for its toasts and the card.
    static let app = Chime { NSSound(named: $0)?.play() }
}

private extension NSScreen {
    /// The camera housing's size, nil on a display without one.
    var notch: CGSize? {
        guard safeAreaInsets.top > 0, let left = auxiliaryTopLeftArea, let right = auxiliaryTopRightArea, right.minX > left.maxX else { return nil }
        return CGSize(width: right.minX - left.maxX, height: safeAreaInsets.top)
    }
}

/// A toast's symbol and words, without its glass.
struct ToastWords: View {
    let note: ToastNote
    var onDismiss: () -> Void = {}
    @Environment(\.colorScheme) private var colorScheme

    /// The lines a queued toast gives what's asked, and whether a text fits them.
    static let queuedLines = 3
    static func fits(_ text: String) -> Bool {
        // The toast's width less its padding, the symbol and the gap.
        func height(_ text: String) -> CGFloat { Look.textHeight(text, width: Toaster.width - 2 * 16 - 18 - 12) }
        return height(text) <= height(Array(repeating: "A", count: queuedLines).joined(separator: "\n"))
    }

    var body: some View {
        if let launch = note.launch { LaunchWords(note: note, launch: launch) } else { plain }
    }

    private var plain: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if note.spinning {
                    // A ProgressView draws near-black on this glass.
                    Image(systemName: "progress.indicator")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeat(.continuous))
                        .accessibilityLabel("In progress")
                } else {
                    Image(systemName: note.symbol ?? (note.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(tint)
                }
            }
            .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(note.title)
                    .fontWeight(.semibold)
                    .lineLimit(note.titleLines)
                    .padding(.trailing, note.closes ? 20 : 0)
                if let hint = note.hint {
                    // Beside a detail that fits on one line, else on a line of its own.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            words.fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 0)
                            KeyHintLabel(hint: hint)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            words
                            HStack(spacing: 0) {
                                Spacer(minLength: 0)
                                KeyHintLabel(hint: hint)
                            }
                        }
                    }
                } else {
                    words
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(width: Toaster.width)
        .overlay(alignment: .topTrailing) {
            if note.closes { dismiss }
        }
        // Its whole text's height, whatever the window's is now, so `onHeight` can grow the window to it.
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var words: some View {
        if note.queued {
            // Not selectable: a click anywhere on it opens the session.
            if !note.detail.isEmpty { detail }
        } else {
            detail.textSelection(.enabled)
        }
    }

    private var detail: some View {
        HStack(alignment: .top, spacing: 5) {  // The caps stay on the first line of words that wrap.
            if let keys = note.keys { KeyCaps(keys) }
            Text(note.detail).lineLimit(note.limit)
        }
        .font(.callout)
        .foregroundStyle(Look.quiet(colorScheme))
    }

    /// Yellow means ⭐ and green means done, so a ping's symbol and a standing toast's take the title's color.
    private var tint: AnyShapeStyle {
        if note.closes { return AnyShapeStyle(.primary) }
        return note.failed ? AnyShapeStyle(.orange) : note.muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(Look.green)
    }

    private var dismiss: some View {
        Image(systemName: "xmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Look.quiet(colorScheme))
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
            .onTapGesture(perform: onDismiss)
            .accessibilityLabel("Dismiss")
            .accessibilityAddTraits(.isButton)
            .padding([.top, .trailing], 4)
    }
}

/// A toast at rest, for `--snapshot`.
struct ToastCard: View {
    let note: ToastNote
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Look.cornerRadius, style: .continuous)
        ToastWords(note: note)
            .modifier(PanelGlass(shape: shape, tint: Look.glassTint(colorScheme)))
            .modifier(GlassShadow(shape: shape))
            .padding(Look.shadowMargin)
    }
}

struct ToastView: View {
    let state: ToastState
    let onTap: () -> Void
    let onDismiss: () -> Void
    let onHeight: (CGFloat) -> Void
    /// The glass's change from one note's size to the next's.
    static let morph = Animation.spring(duration: Toaster.blend, bounce: 0.18)
    @State private var height: CGFloat = 70
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // With Reduce Motion the glass stays at its spot and only fades.
        let small = state.pose == .away && !reduceMotion
        let start = state.pose == .prompt ? state.start : nil
        let shape = RoundedRectangle(cornerRadius: small ? 10 : Look.cornerRadius, style: .continuous)
        let notch = state.notch ?? CGSize(width: 184, height: 32)
        // Its own size, not its words': they're laid out whole, so nothing reflows while the glass changes shape.
        // Closed, it's well inside the notch: glass draws about 8 points past its shape.
        let width = start?.row.frame.width ?? (small ? notch.width - 44 : Toaster.width)
        Color.clear
            .frame(width: width, height: start?.row.frame.height ?? (small ? notch.height - 14 : height))
            .overlay(alignment: .top) {
                ZStack(alignment: .top) {
                    ToastWords(note: state.note, onDismiss: onDismiss)
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { new in
                            withAnimation(state.pose == .out && !reduceMotion ? Self.morph : nil) { height = new }
                            onHeight(new)
                        }
                        .id(state.turn)
                        .transition(reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
                }
                .opacity(state.words ? 1 : 0)
            }
            .overlay(alignment: .leading) {
                if let start = state.start { FlyingPrompt(prompt: start.row, width: width).opacity(state.prompted ? 1 : 0) }
            }
            .clipShape(shape)
            // On Return it covers the launcher's panel, so it starts in that panel's darker tint and eases to its own as it flies.
            .modifier(PanelGlass(shape: shape, tint: start == nil ? Look.glassTint(colorScheme) : Look.panelTint(colorScheme)))
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .modifier(GlassShadow(shape: shape, shown: !small))
            // Closed, the notch hides it, so it needs no fade there. Its window goes once it's closed.
            .opacity(state.pose != .away || small ? 1 : 0)
            // Closed, it's behind the notch, or past the top edge where there's none.
            .offset(x: start?.x ?? 0)
            .padding(.top, start?.top ?? (!small ? state.bar + Toaster.gap : state.notch == nil ? -notch.height : 2))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
