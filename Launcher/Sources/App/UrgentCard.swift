import AppKit
import Carbon.HIToolbox
import LauncherCore
import SwiftUI

@Observable
final class UrgentCardState {
    var rows: [UrgentBoard.Wait] = []
    /// Waits past the rows the card draws.
    var more = 0
    /// Seconds left in the auto-jump countdown, nil when not counting.
    var countdown: Int?
    var now = Date()
    /// Footer keys whose registration worked: a key another app holds drops out of the footer.
    var jumpKey = true
    var dismissKey = true
    /// Small and clear at the arrow's tip: before it arrives, and as it leaves. The panel starts it true, since
    /// SwiftUI missed a change to true and back within one frame, and the first card appeared without growing.
    var arriving = false
    /// The arrow's tip from the card's left edge, nil in the corner (CardSpot).
    var arrow: CGFloat?
    /// Each workspace's prepared action label, drawn as ▶ on its row.
    var actions: [UrgentBoard.Key: String] = [:]
}

/// Pinned priority's card: a glass card that
/// comes out of Fleet's Pipeline item on the pointer's display (the top right corner when the item can't be found), one
/// row per wait, that never takes focus. Urgent ones come first, longest first, and stay until you act. Important ones
/// sit under them for a few seconds when `queue` gives them their turn. Fleet's Pipeline popover
/// takes its place while open, and closing the popover dismisses it. ⌃⌥L opens the top row, or with no rows
/// the toast that's up when a click on it opens a session, ⌃⌥⌫ hides the card, and with ParaDev in front and no
/// input or dictation for 5 s it counts down 3 s and opens the top urgent row.
/// `UrgentCard` in Core decides what shows; this draws it, plays the sounds, holds the keys and runs the poll.
final class UrgentCardPanel {
    private let panel: NSPanel
    private let state = UrgentCardState()
    private var card: UrgentCard
    /// `card.json` beside the board: what the user saw, so a restart keeps it.
    private let file: URL
    private var lastSaved: Data?
    private var waits: [UrgentBoard.Wait] = []
    /// The important waits, each held for its turn.
    let queue = ToastQueue()
    private let looks = QueueLooks()
    /// The `portable.card` dial, asked at every update, so turning it off takes a card that's up away at its next poll.
    var on: () -> Bool = { true }
    /// `--show-card`: the user counts as there, since a Mac being recorded has no one at its keyboard.
    var rehearsing = false
    /// The window has room for the most rows the card draws while they join and leave, and only the glass in it changes:
    /// growing with the glass made the whole card jump. At rest it's as tall as the glass, so clicks under it pass.
    private static let room: CGFloat = 480
    private var glassHeight: CGFloat = 80
    /// Counts the changes, so only the last one brings the window back to the glass.
    private var fits = 0
    /// Opens a wait's workspace; true once it opened.
    private let open: (UrgentBoard.Wait) async -> Bool
    private let launcherTakesKeys: () -> Bool
    /// The rows on screen, each time the card draws.
    var drew: ([UrgentBoard.Wait]) -> Void = { _ in }
    /// The card has left the screen with no rows left.
    var gone: () -> Void = {}
    /// The card came up, or moved.
    var moved: () -> Void = {}
    /// Its rows may have changed, and with them what ⌃⌥L opens.
    var drawn: () -> Void = {}
    /// Whether a toast that opens a session is up, and what opens it: ⌃⌥L does while the card has no rows.
    var toast: () -> Bool = { false }
    var openToast: () -> Void = {}
    /// The hint that toast draws, nil while ⌃⌥L wouldn't open it.
    var toastHint: KeyHint? { card.toastHint(keyHeld: state.jumpKey, now: .now) }
    /// Its glass on the screen, the arrow included, while it shows.
    var frame: CGRect? {
        guard showing else { return nil }
        let room = panel.frame.insetBy(dx: Look.shadowMargin, dy: Look.shadowMargin)
        return CGRect(x: room.minX, y: room.maxY - glassHeight, width: room.width, height: glassHeight)
    }
    private var jumpKey: Hotkey!
    private var dismissKey: Hotkey!
    /// Runs from the card's leaving until the dismiss key is let go.
    private var dismissRelease: Timer?
    /// Every 0.5 s while the card shows: idle time, dictation, ParaDev in front, the workspace you're in.
    private var poll: Timer?
    private var comeBack: Timer?
    private var dictation = Dictation()
    /// The last read's answer, so the log gets a line only when it changes. Starts as not dictating.
    private var heardLast: Bool? = false
    private static let microphone = DispatchQueue(label: "launcher.dictation", qos: .userInitiated)
    private var showing = false
    /// The display the card opened on, and when it last looked for the item there.
    private var display: CGDirectDisplayID?
    private var placedAt = Date.distantPast
    /// When the item was first not found while the card showed.
    private var lostAt: Date?
    /// Fleet restarts with every install, in a few seconds: the card waits this long for its item to come back.
    private static let itemReturns: TimeInterval = 20
    static let width: CGFloat = 380
    /// One system sound when an urgent wait joins the card or comes back, and a quieter one for an important one.
    static let sound = "Glass"
    static let importantSound = "Purr"
    /// How long rows take to join or leave a card that's up.
    static let settle: TimeInterval = 0.25
    /// Any key, click or pointer move.
    static let anyInput = CGEventType(rawValue: ~0)!

    init(stateDir: URL, open: @escaping (UrgentBoard.Wait) async -> Bool, launcherTakesKeys: @escaping () -> Bool) {
        self.open = open
        self.launcherTakesKeys = launcherTakesKeys
        file = stateDir.appendingPathComponent("card.json")
        lastSaved = FileManager.default.contents(atPath: file.path)
        card = UrgentCard(saved: lastSaved)
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width + 2 * Look.shadowMargin, height: Self.room),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        // Under the status items' level, where Fleet's popovers open: the Pipeline popover opens over the card.
        panel.level = .mainMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        state.arriving = true
        let hosting = NSHostingView(rootView: UrgentCardView(state: state, onOpen: { [weak self] wait in self?.clicked(wait) },
                                                             onDismiss: { [weak self] in self?.dismissed() },
                                                             onHeight: { [weak self] height in
            self?.glassHeight = height
            self?.fitSoon()
        }))
        hosting.sizingOptions = []
        panel.contentView = hosting
        jumpKey = Hotkey(keyCode: UInt32(kVK_ANSI_L), modifiers: UInt32(controlKey | optionKey)) { [weak self] in self?.jump() }
        if jumpKey.status != noErr { log.error("Couldn't register Ctrl+Option+L: \(self.jumpKey.status)") }
        state.jumpKey = jumpKey.isRegistered
        // Held only while the card shows and the launcher's panel is closed, and until `releaseDismissKey` after, so it
        // never takes the key from other apps for long.
        dismissKey = Hotkey(keyCode: UInt32(kVK_Delete), modifiers: UInt32(controlKey | optionKey), registered: false) { [weak self] in
            self?.dismiss()
        }
        queue.scene = { [weak self] in self?.scene() ?? .init(busy: true) }
        queue.room = { [weak self] in self?.card.importantRoom ?? 1 }
        queue.draw = { [weak self] in self?.draw($0) ?? false }
        queue.redraw = { [weak self] in self?.important($0.items) }
        queue.hide = { [weak self] in self?.important([]) }
        queue.watch = { [weak self] on in self?.looks.run(on) { self?.queue.look() } }
        // The popover may be open as the launcher starts.
        card.popoverAtStart(PipelineSpot.item())
        DistributedNotificationCenter.default().addObserver(forName: PipelineSpot.popoverNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.readPopover() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
            MainActor.assumeIsolated {
                guard let self, self.card.quit(pid) else { return }
                self.changed()
            }
        }
    }

    /// Fleet's Pipeline popover opened in the card's place, or closed.
    private func readPopover() {
        guard card.popover(PipelineSpot.item(), now: .now) else { return }
        // Off the screen since the popover opened, so nothing is left to shrink away.
        let wasShowing = showing
        changed()
        if card.all.isEmpty, !wasShowing { gone() }
    }

    // MARK: Important waits

    /// Their turn: false with no display to draw on, or with the card turned off since the intake offered them.
    private func draw(_ turn: QueuedToast) -> Bool {
        guard on(), Self.pointerScreen() != nil else { return false }
        important(turn.items)
        if turn.sound { Chime.app.ring(Self.importantSound) }
        return true
    }

    /// The queue's own changes. They only draw: the queue already knows.
    private func important(_ items: [ToastItem]) {
        card.show(important: items.compactMap(\.wait), now: .now)
        render()
    }

    /// Every other change of the rows. The queue first hears which important rows the user removed, and takes back those
    /// that urgent ones left no place for.
    private func changed() {
        let kept = queue.keep(Set(card.important.map(\.key)), room: card.importantRoom)
        card.show(important: card.important.filter { kept.contains($0.key) }, now: .now)
        render()
    }

    private func scene() -> ToastQueue.Scene {
        // Fleet's popover has the card's place while it's open, and a row that leaves has it until it's gone.
        .here(busy: card.popover != nil || card.leaves(at: .now), pointerOver: !card.important.isEmpty && frame?.contains(NSEvent.mouseLocation) == true, rehearsing: rehearsing)
    }

    /// The actions' board changed: rows with a prepared action draw ▶.
    func show(actions: [UrgentBoard.Key: String]) {
        if state.actions != actions { state.actions = actions }
    }

    /// The board's waits after each notice, list and reconcile.
    func update(_ waits: [UrgentBoard.Wait]) {
        self.waits = waits
        // Off, it needs no workspace, and reading it can take seconds.
        let active = on() && (waits.contains { $0.level == .urgent } || !card.important.isEmpty) ? ActiveWorkspace.read() : nil
        apply(card.update(waits, active: active, on: on(), now: .now))
    }

    private func apply(_ change: UrgentCard.Change) {
        if change.sound { Chime.app.ring(Self.sound) }
        changed()
    }

    private func render() {
        state.now = .now
        if card.all.isEmpty {
            // The last rows stay drawn while the card shrinks away.
            state.countdown = nil
            hide()
        } else {
            let drawn = card.drawn
            if state.rows != drawn.rows || state.more != drawn.more {
                resize(to: Self.room)
                panel.contentView?.layoutSubtreeIfNeeded()
                fitSoon()
                withAnimation(showing && !reduceMotion ? .smooth(duration: Self.settle) : nil) { (state.rows, state.more) = drawn }
            }
            if card.shows {
                show()
                drew(state.rows.filter { $0.level == .urgent })
            } else {
                state.countdown = nil
                hide()
            }
        }
        holdDismissKey()
        armComeBack()
        save()
        drawn()
        // The ping's toast gets its hint once the card has gone.
        if card.leaves(at: .now) {
            DispatchQueue.main.asyncAfter(deadline: .now() + UrgentCard.leaving + 0.02) { [weak self] in self?.drawn() }
        }
    }

    private func save() {
        let data = card.saved
        guard data != lastSaved else { return }
        do {
            try data.write(to: file, options: .atomic)
            lastSaved = data
        } catch {
            log.error("Couldn't save card.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func pollTick() {
        // The item moves as its neighbors change width.
        if Date().timeIntervalSince(placedAt) >= 2 { place(now: .now) }
        // Just turned off: it goes now, not after that read.
        let active = on() && ActiveWorkspace.paradevFrontmost ? ActiveWorkspace.read() : nil
        // After ParaDev answered, which can take seconds: the answer about dictation ages meanwhile.
        let now = Date(), frontmost = ActiveWorkspace.paradevFrontmost
        let change = card.update(waits, active: active, on: on(), now: now)
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: Self.anyInput)
        let heard = dictation.answer(at: now)
        readDictation()
        switch card.tick(frontmost: frontmost, idle: idle, heard: heard, now: now) {
        case .counting(let left):
            // It stays at 1 while the last answer about dictation is on its way.
            state.countdown = max(1, Int(left.rounded(.up)))
        case .jump(let wait):
            state.countdown = nil
            log.notice("Auto-jump to \(wait.key.ws.prefix(8), privacy: .public)")
            go(wait)
        case .cancelled, .none:
            state.countdown = nil
        }
        apply(change)
    }

    /// Asks whether the user is dictating, for the next poll. Only an urgent row counts down, so only then.
    private func readDictation() {
        guard !card.rows.isEmpty, dictation.startsRead() else { return }
        let asked = Date()
        Self.microphone.async { [weak self] in
            let answer = Dictation.read()
            DispatchQueue.main.async { self?.heard(answer, asked: asked) }
        }
    }

    private func heard(_ answer: Bool?, asked: Date) {
        let before = heardLast
        heardLast = answer
        dictation.ended(answer, asked: asked)
        // The countdown waits on this answer: used now, before the user can start to talk.
        if showing, card.due(at: asked) { pollTick() }
        guard before != answer else { return }
        switch answer {
        case true?: log.notice("Dictating: the urgent card won't open a session")
        case false?: log.notice("Not dictating")
        case nil: log.error("Couldn't read whether the user is dictating: the urgent card won't open a session")
        }
    }

    private func jump() {
        switch card.press(toast: toast(), now: .now) {
        case .wait(let wait): go(wait)
        case .toast: openToast()
        case nil: break
        }
    }

    private func dismiss() {
        // Still held just after the card left: the press does nothing, also to rows behind Fleet's popover.
        guard card.shows else { return }
        // A press while the launcher's panel is open does nothing, and lets go of the key so the next one reaches it.
        guard card.dismissKey(launcherOpen: launcherTakesKeys(), now: .now) else {
            holdDismissKey()
            return
        }
        changed()
    }

    /// A click on the ×.
    private func dismissed() {
        card.dismiss(now: .now)
        changed()
    }

    /// A row whose open is still running takes no second one.
    private func clicked(_ wait: UrgentBoard.Wait) {
        guard card.willOpen(wait.key) else { return }
        go(wait)
    }

    /// Opens a wait the card has marked opening. It counts as seen only once the open succeeds; a failed one leaves
    /// the row on the card.
    private func go(_ wait: UrgentBoard.Wait) {
        Task {
            if await open(wait) {
                apply(card.opened(wait, now: .now))
            } else {
                card.openFailed(wait.key)
                changed()
            }
        }
    }

    /// Takes or lets go of ⌃⌥⌫, at each render and as the launcher's panel opens or starts to close: it's the panel's while
    /// open.
    func holdDismissKey() {
        if launcherTakesKeys() {
            releaseDismissKey(after: 0)
        } else if card.shows {
            dismissRelease?.invalidate()
            dismissRelease = nil
            guard !dismissKey.isRegistered else { return }
            if dismissKey.register() != noErr {
                log.error("Couldn't register Ctrl+Option+Delete: \(self.dismissKey.status)")
                state.dismissKey = false
            } else {
                state.dismissKey = true
            }
        } else if dismissRelease == nil {
            releaseDismissKey(after: 1)
        }
    }

    /// Lets go of ⌃⌥⌫ `delay` seconds from now, and only once Delete is up: a second after the card has left, or at once
    /// as the launcher's panel opens. In a text box the same keys delete a word, so a held press, a second one or one just
    /// as a row leaves must not reach the app behind, nor a held one the panel's field.
    private func releaseDismissKey(after delay: TimeInterval) {
        dismissRelease?.invalidate()
        dismissRelease = nil
        guard dismissKey.isRegistered else { return }
        if delay == 0, !Self.deleteIsDown { return dismissKey.unregister() }
        let timer = Timer(fire: .now + max(delay, 0.05), interval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !Self.deleteIsDown else { return }
                self.dismissRelease?.invalidate()
                self.dismissRelease = nil
                // The panel may have closed over the card meanwhile: then the key stays the card's.
                guard !self.card.shows || self.launcherTakesKeys() else { return }
                self.dismissKey.unregister()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        dismissRelease = timer
    }

    private static var deleteIsDown: Bool { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Delete)) }

    /// Wakes for the next wait due back, or the next step that runs out. The 60 s reconcile also does both, so a missed timer costs a
    /// minute.
    private func armComeBack() {
        comeBack?.invalidate()
        comeBack = nil
        guard let at = [card.nextComeBack, card.nextExpiry].compactMap(\.self).min() else { return }
        let timer = Timer(fire: max(at, .now) + 0.05, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.update(self.waits)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        comeBack = timer
    }

    private static func pointerScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func show() {
        guard !showing else { return }
        showing = true
        panel.ignoresMouseEvents = false
        display = nil
        place(now: .now)
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { state.arriving = true }
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.showing else { return }
            withAnimation(self.reduceMotion ? .easeOut(duration: 0.18) : .smooth(duration: 0.35)) { self.state.arriving = false }
        }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
        readDictation()
    }

    /// Hangs the card from the Pipeline item. While it shows, an item gone for `itemReturns` sends it to the corner, and
    /// an unplugged display sends it to the pointer's.
    private func place(now: Date) {
        placedAt = now
        let held = NSScreen.screens.first { $0.displayID == display }
        guard let screen = held ?? Self.pointerScreen() else { return }
        let first = held == nil
        display = screen.displayID
        let spot = PipelineSpot.card(on: screen, width: Self.width)
        if spot.arrow != nil {
            lostAt = nil
        } else if !first {
            let lost = lostAt ?? now
            lostAt = lost
            guard now.timeIntervalSince(lost) >= Self.itemReturns else { return }
        }
        if state.arrow != spot.arrow { state.arrow = spot.arrow }
        let corner = NSPoint(x: spot.left - Look.shadowMargin, y: spot.top + Look.shadowMargin)
        if abs(panel.frame.minX - corner.x) > 0.5 || abs(panel.frame.maxY - corner.y) > 0.5 { panel.setFrameTopLeftPoint(corner) }
        moved()
    }

    private func hide() {
        guard showing else { return }
        showing = false
        placedAt = .distantPast
        lostAt = nil
        // A click on the leaving card reaches what's under it.
        panel.ignoresMouseEvents = true
        withAnimation(.easeIn(duration: 0.2)) { state.arriving = true }
        poll?.invalidate()
        poll = nil
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.showing else { return }
                self.panel.orderOut(nil)
                if self.card.all.isEmpty { self.gone() }
            }
        })
    }

    /// Brings the window back to the glass once its rows have settled.
    private func fitSoon() {
        fits += 1
        let fitting = fits
        DispatchQueue.main.asyncAfter(deadline: .now() + 2 * Self.settle) { [weak self] in
            guard let self, self.fits == fitting else { return }
            self.resize(to: self.glassHeight + 2 * Look.shadowMargin)
        }
    }

    private func resize(to height: CGFloat) {
        let frame = panel.frame
        guard abs(height - frame.height) > 0.5 else { return }
        panel.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height), display: panel.isVisible)
    }
}

struct UrgentCardView: View {
    let state: UrgentCardState
    let onOpen: (UrgentBoard.Wait) -> Void
    var onDismiss: () -> Void = {}
    let onHeight: (CGFloat) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    /// From the glass to the words and marks on every side, between two rows, and from the last row to the keys. The
    /// paddings below are smaller than it because a line's own height holds the rest.
    private static let margin: CGFloat = 16
    /// How far a row's fill sits inside the glass, and the row's padding inside its fill.
    private static let inset: CGFloat = 8
    private static let rowPadding: CGFloat = 5
    /// The dots and stars, then the words.
    private static let markWidth: CGFloat = 12
    private static let markGap: CGFloat = 8
    /// Concentric with the card's corner.
    private static let rowShape = RoundedRectangle(cornerRadius: CardShape.cornerRadius - inset, style: .continuous)

    private var shape: CardShape { CardShape(arrow: state.arrow) }
    /// Where the card grows from and shrinks to: the arrow's tip, or the corner.
    private var origin: UnitPoint { state.arrow.map { UnitPoint(x: $0 / UrgentCardPanel.width, y: 0) } ?? .topTrailing }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Clipped, so rows that join or leave stay above the footer and inside the glass as it changes height.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(state.rows.enumerated()), id: \.element.key) { index, wait in
                    row(wait, counting: index == 0 && state.countdown != nil)
                        // Out before the rows slide, and in once they have, so no two rows' words cross.
                        .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.12).delay(0.14)),
                                                removal: .opacity.animation(.easeOut(duration: 0.06))))
                }
                if state.more > 0 {
                    Text("and \(state.more) more")
                        .font(.subheadline)
                        .foregroundStyle(Look.cardFaint(colorScheme))
                        .padding(.leading, Self.inset + Self.markWidth + Self.markGap).padding(.vertical, Self.rowPadding)
                }
            }
            .padding(.horizontal, Self.inset)
            .clipped()
            HStack(spacing: 0) {
                footer
                Spacer(minLength: 0)
                dismiss
            }
            .font(.subheadline)
            .frame(height: 15)
            .padding(.horizontal, Self.margin).padding(.top, 8).padding(.bottom, Self.margin)
        }
        .padding(.top, Self.inset + (state.arrow == nil ? 0 : CardShape.arrowHeight))
        .frame(width: UrgentCardPanel.width, alignment: .leading)
        .modifier(PanelGlass(shape: shape, tint: Look.glassTint(colorScheme)))
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { onHeight($0) }
        .modifier(GlassShadow(shape: shape))
        .scaleEffect(reduceMotion ? 1 : state.arriving ? (state.arrow == nil ? 0.96 : 0.3) : 1, anchor: origin)
        .opacity(state.arriving ? 0 : 1)
        .padding(Look.shadowMargin)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// The × and its key, one button.
    private var dismiss: some View {
        HStack(spacing: 7) {
            if state.dismissKey { KeyCaps("⌃⌥⌫") }
            Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
        }
        .foregroundStyle(Look.cardFaint(colorScheme))
        .fixedSize()
        // Takes clicks past what it draws, without moving anything.
        .padding(8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onDismiss)
        .accessibilityLabel("Dismiss")
        .accessibilityAddTraits(.isButton)
        .padding(-8)
    }

    /// The one difference between an urgent row and an important one.
    private func mark(_ level: Priority) -> some View {
        Image(systemName: level.symbol)
            // Heavy, so the "!" still reads on a screen that isn't Retina.
            .font(.system(size: 11, weight: level == .urgent ? .heavy : .regular)).symbolRenderingMode(.monochrome)
            .foregroundStyle(Look.mark(level, colorScheme))
            .accessibilityLabel(level.label.capitalized)
    }

    /// A card with one row has room for all of its ask, cut at a word. With more, each takes a line.
    private func ask(_ wait: UrgentBoard.Wait) -> String {
        let ask = AskWords.whole(wait.ask)
        return state.rows.count > 1 ? ask : AskWords.fit(ask) { Self.fits($0, beside: wait.failed ? Self.signWidth : 0) }
    }

    /// A turn that stopped on an error has a red sign before its words, and the words in the name's ink. They aren't red
    /// themselves: red words are hard to read over a warm wallpaper. The sign takes the width of the name's emoji, so the
    /// words start under the name's.
    @ViewBuilder private func askLine(_ wait: UrgentBoard.Wait) -> some View {
        if wait.failed {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Look.red)
                    .frame(width: Self.nameWidth("🧪"))
                    .frame(width: Self.signWidth, alignment: .leading)
                    .accessibilityHidden(true)
                Text(ask(wait)).foregroundStyle(Look.cardName(colorScheme))
            }
        } else {
            Text(ask(wait)).foregroundStyle(Look.cardAsk(colorScheme))
        }
    }

    /// The name's emoji and the space after it.
    private static let signWidth = nameWidth("🧪 ")
    private static func nameWidth(_ text: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize, weight: .semibold)
        return NSAttributedString(string: text, attributes: [.font: font]).size().width
    }

    private static let askLines = 3
    private static func fits(_ text: String, beside sign: CGFloat) -> Bool {
        // The card's width less its margins, the mark and its gap.
        let width = UrgentCardPanel.width - 2 * margin - markWidth - markGap - sign
        func height(_ text: String) -> CGFloat { Look.textHeight(text, width: width) }
        return height(text) <= height(Array(repeating: "A", count: askLines).joined(separator: "\n"))
    }

    private func row(_ wait: UrgentBoard.Wait, counting: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Self.markGap) {
            mark(wait.level)
                .frame(width: Self.markWidth, height: Self.markWidth)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
            // The age sits on the name's line, so the ask runs the row's whole width.
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(TaggedName(wait.name).label)
                        .fontWeight(.semibold)
                        .foregroundStyle(Look.cardName(colorScheme))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    times(wait)
                }
                askLine(wait)
                    .font(.callout)
                    .lineLimit(state.rows.count > 1 ? 1 : Self.askLines)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Self.margin - Self.inset).padding(.vertical, Self.rowPadding)
        .background(counting ? Look.selectedFill : .clear, in: Self.rowShape)
        .contentShape(Rectangle())
        .onTapGesture { onOpen(wait) }
        .help(wait.ask)
    }

    /// An age of two digits, so "4m" and "14m" leave the deadlines before them at one edge.
    private static let ageWidth: CGFloat = {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .regular)
        return ceil(NSAttributedString(string: "00m", attributes: [.font: font]).size().width)
    }()

    /// Its action, its deadline and how long it has waited. The ages end at one edge, and the deadlines before them too. A step
    /// that runs out has only the time left, in orange after a sand timer, as in the sidebar.
    private func times(_ wait: UrgentBoard.Wait) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let action = state.actions[wait.key] { ActionMark(label: action) }
            if let due = wait.due, wait.step != nil {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    StepTimer()
                    Text(Deadline.left(due, now: state.now))
                }
                .foregroundStyle(Look.tone(.soon, colorScheme))
            } else {
                if let due = wait.due {
                    Text("by " + Deadline.time(due, now: state.now)).foregroundStyle(Look.cardAsk(colorScheme))
                }
                Text(Queue.age(wait.since, now: state.now))
                    .foregroundStyle(Look.cardFaint(colorScheme))
                    .frame(minWidth: Self.ageWidth, alignment: .trailing)
            }
        }
        .font(.subheadline)
        .monospacedDigit()
        .fixedSize()
    }

    @ViewBuilder private var footer: some View {
        if let left = state.countdown {
            // The red is in the mark: red words are hard to read over a warm wallpaper.
            HStack(spacing: Self.markGap) {
                mark(.urgent).frame(width: Self.markWidth).accessibilityHidden(true)
                Text("Opening in \(left)s")
                    .fontWeight(.semibold)
                    .foregroundStyle(Look.cardName(colorScheme))
                    .monospacedDigit()
            }
        } else if state.jumpKey {
            HStack(spacing: 5) {
                KeyCaps("⌃⌥L")
                Text("open")
            }
            .foregroundStyle(Look.cardFaint(colorScheme))
            .fixedSize()
        }
    }
}

/// Looks at a queue each second while something in it waits or shows.
final class QueueLooks {
    private var timer: Timer?

    func run(_ on: Bool, _ look: @escaping @MainActor () -> Void) {
        timer?.invalidate()
        timer = nil
        guard on else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated { look() } }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}

extension ToastQueue.Scene {
    /// This Mac now. `rehearsing` counts the user as there.
    static func here(busy: Bool, pointerOver: Bool, rehearsing: Bool) -> Self {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return .init(busy: busy,
                     idle: rehearsing ? 0 : CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: UrgentCardPanel.anyInput),
                     locked: !rehearsing && (session?["CGSSessionScreenIsLocked"] as? Bool ?? false),
                     asleep: !rehearsing && CGDisplayIsAsleep(CGMainDisplayID()) != 0,
                     pointerOver: pointerOver)
    }
}

/// A key and what it does, small and quiet, on a toast.
struct KeyHintLabel: View {
    let hint: KeyHint
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            KeyCaps(hint.keys)
            Text(hint.label)
        }
        .font(.caption)
        .foregroundStyle(Look.quiet(colorScheme))
        .fixedSize()
    }
}

private extension NSScreen {
    /// The same for a display while it's connected, where NSScreen objects are remade at each change.
    var displayID: CGDirectDisplayID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
}

/// The card's outline: a rounded rectangle, with a popover's arrow on top when it hangs from the Pipeline item.
nonisolated struct CardShape: InsettableShape {
    var arrow: CGFloat?
    private var inset: CGFloat = 0
    static let arrowHeight: CGFloat = 10
    private static let arrowHalf: CGFloat = 13
    static let cornerRadius: CGFloat = 18

    init(arrow: CGFloat?) { self.arrow = arrow }

    func inset(by amount: CGFloat) -> CardShape {
        var shape = self
        shape.inset += amount
        return shape
    }

    func path(in rect: CGRect) -> Path {
        var body = rect
        if arrow != nil {
            body.origin.y += Self.arrowHeight
            body.size.height -= Self.arrowHeight
        }
        body = body.insetBy(dx: inset, dy: inset)
        let card = Path(roundedRect: body, cornerRadius: max(0, Self.cornerRadius - inset), style: .continuous)
        guard let arrow else { return card }
        // Curved into the card and at the tip, as macOS draws a popover's.
        let x = rect.minX + arrow, half = Self.arrowHalf - inset, tip = rect.minY + inset, base = body.minY
        var point = Path()
        point.move(to: CGPoint(x: x - half, y: base + 1))
        point.addLine(to: CGPoint(x: x - half, y: base))
        point.addCurve(to: CGPoint(x: x, y: tip), control1: CGPoint(x: x - half * 0.5, y: base), control2: CGPoint(x: x - half * 0.3, y: tip))
        point.addCurve(to: CGPoint(x: x + half, y: base), control1: CGPoint(x: x + half * 0.3, y: tip), control2: CGPoint(x: x + half * 0.5, y: base))
        point.addLine(to: CGPoint(x: x + half, y: base + 1))
        point.closeSubpath()
        return card.union(point)
    }
}
