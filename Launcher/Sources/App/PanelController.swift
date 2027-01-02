import AppKit
import UniformTypeIdentifiers
import LauncherCore
import SwiftUI

/// The glass panel: borderless and non-activating, so it takes typing while the
/// app underneath stays frontmost. It opens on the display under the pointer,
/// where `Placement` puts it, at once, fades out over
/// 120 ms, and takes the content's height. While it's closed, `prepare()` keeps
/// it drawn, so a press only has to put it on screen.
final class PanelController: NSObject, NSWindowDelegate {
    /// The glass's width. The window is `margin` larger on each side.
    static var width: CGFloat { Look.width }
    static var margin: CGFloat { Look.shadowMargin }
    /// The glass, inside the window's shadow margin.
    private var glass: NSRect {
        let frame = panel.frame.insetBy(dx: Self.margin, dy: Self.margin)
        return NSRect(x: frame.minX, y: frame.maxY - glassHeight, width: frame.width, height: glassHeight)
    }
    private var glassHeight: CGFloat = 400 - 2 * PanelController.margin
    /// While the list opens or closes, the window reaches the display's bottom: one sized to each frame of the glass is a
    /// frame behind it and cuts its edge off.
    private var roomy = false
    private var rooms = 0

    private let panel: KeyPanel
    private let model: LauncherModel
    private let state = PanelState()
    private let perform: (Effect) -> Void
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    /// When the pointer last moved over the panel, for hover selection.
    private var pointerMovedAt: TimeInterval = 0
    /// Bumped on each show and hide, so a finished fade-out can't hide a panel that reopened.
    private(set) var generation = 0
    /// The app that was frontmost when the panel opened, which gets focus back on Esc or Return.
    private var previousApp: NSRunningApplication?
    /// The visible frame of the display the panel opened on, and its top edge there.
    private var visible: CGRect?
    private var top: CGFloat = 0
    /// Told how long each opening took, once its first frame is due.
    var opened: ((OpenTime) -> Void)?
    /// The opening being timed: when its key was pressed, when the panel started on it and was laid out, in seconds since
    /// boot, and the main thread's processor time when it started.
    private var timing: (pressed: TimeInterval, started: TimeInterval, built: TimeInterval, worked: TimeInterval)?
    private var frames: CADisplayLink?

    init(model: LauncherModel, images: ProjectImageCache, perform: @escaping (Effect) -> Void) {
        self.model = model
        self.perform = perform
        panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width + 2 * Self.margin, height: 400),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.title = AppDelegate.name
        panel.isFloatingPanel = true
        panel.level = .modalPanel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The view draws the shadow in a clear margin (`GlassShadow`).
        panel.hasShadow = false
        panel.delegate = self
        panel.acceptsMouseMovedEvents = true

        let root = LauncherView(model: model, panel: state, images: images,
                                onHeight: { [weak self] height in self?.fit(height: height) },
                                onEffect: { [weak self] effect in self?.perform(effect) },
                                pointerMoved: { [weak self] in
                                    guard let self else { return false }
                                    return ProcessInfo.processInfo.systemUptime - self.pointerMovedAt < 0.25
                                },
                                onDrop: { [weak self] providers in self?.receive(providers) ?? false },
                                onAttach: { [weak self] in self?.pickAttachments() })
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.wantsLayer = true
        panel.contentView = hosting

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            // A second Return under the flying toast would launch twice.
            if self.leaving { return nil }
            // The text is being saved as it was on Return.
            if self.model.saving, event.keyCode != 53 { return nil }
            return self.handle(event) ? nil : event
        }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            if let self, event.window === self.panel { self.pointerMovedAt = event.timestamp }
            return event
        }
    }

    var isVisible: Bool { panel.isVisible && panel.alphaValue > 0 && !leaving }
    /// The launch's toast lifts off the panel, which closes in a moment (`fly`).
    private var leaving = false

    /// Whether keys go to the panel: from its opening until it starts to close, as the app behind gets focus back.
    private(set) var takesKeys = false {
        didSet { if takesKeys != oldValue { keysMoved() } }
    }
    /// `takesKeys` changed.
    var keysMoved: () -> Void = {}

    /// `pressed` is when the key went down, in seconds since boot; without a key the opening counts from now. `list` opens
    /// it on the queue.
    func show(query: String, list: Bool = false, pressed: TimeInterval? = nil) {
        let started = CACurrentMediaTime(), worked = Self.processorTime
        // One still fading out, or under the flying toast, opens again.
        let wasOpen = isVisible
        generation += 1
        dropFileDialog()
        leaving = false
        roomy = false
        Self.still {
            state.lifted = false
            model.open(query, list: list)
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            visible = frame
            top = Placement.top(in: frame, tallest: Look.tallest)
            panel.setFrame(window(around: Placement.frame(top: top, height: glass.height, width: Self.width, in: frame)), display: false)
        }
        panel.ignoresMouseEvents = false
        // The launcher activates because dictation
        // (Wispr Flow, FluidVoice, macOS) types into the active app.
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = front }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        takesKeys = true
        // SwiftUI may not have built the field yet on the first opening.
        panel.contentView?.layoutSubtreeIfNeeded()
        focusField()
        DispatchQueue.main.async { [weak self] in self?.focusField() }
        appear()
        if !wasOpen { time(pressed: pressed ?? started, started: started, worked: worked) }
    }

    /// Draws the closed panel as it will open. SwiftUI leaves a closed window's changes until it shows, so without this
    /// each press waited for every row to be built.
    func prepare() {
        guard !panel.isVisible, let content = panel.contentView else { return }
        content.needsLayout = true
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
    }

    /// Once the panel is off the screen, clears it for the next opening and draws that.
    private func closed() {
        guard !panel.isVisible else { return }
        Self.still { model.reset() }
        prepare()
    }

    /// Changes the model without the view's animations, which would still be running when the panel shows.
    private static func still(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }

    /// Shows the panel at full strength at once, also when it was still fading out.
    private func appear() {
        panel.contentView?.layer?.removeAnimation(forKey: Self.zoomKey)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().alphaValue = 1
        }
        panel.alphaValue = 1
    }

    /// Times the opening to its first frame: the display link's first tick comes after this turn's drawing is handed over.
    private func time(pressed: TimeInterval, started: TimeInterval, worked: TimeInterval) {
        timing = (pressed, started, CACurrentMediaTime(), worked)
        frames?.invalidate()
        frames = panel.contentView?.displayLink(target: self, selector: #selector(frameDue(_:)))
        frames?.add(to: .main, forMode: .common)
    }

    /// The main thread's processor time so far, in seconds.
    private static var processorTime: TimeInterval { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }

    @objc private func frameDue(_ link: CADisplayLink) {
        link.invalidate()
        frames = nil
        guard let timing else { return }
        self.timing = nil
        func ms(_ seconds: TimeInterval) -> Int { max(0, Int((seconds * 1000).rounded())) }
        opened?(OpenTime(at: Date.now.timeIntervalSince1970, waited: ms(timing.started - timing.pressed),
                         built: ms(timing.built - timing.started), work: ms(Self.processorTime - timing.worked),
                         // A new link's first tick can carry a frame time from before the panel was built.
                         total: ms(max(link.targetTimestamp, CACurrentMediaTime()) - timing.pressed)))
    }

    func hide(restoringFocus: Bool = false) {
        guard panel.isVisible, !leaving else { return }
        takesKeys = false
        if restoringFocus, NSApp.isActive, let previousApp {
            previousApp.activate()
        }
        previousApp = nil
        generation += 1
        dropFileDialog()
        let hiding = generation
        panel.ignoresMouseEvents = true
        fade(to: 0, scale: 0.97, duration: 0.12, timing: .easeIn) { [weak self] in
            guard let self, self.generation == hiding else { return }
            self.panel.orderOut(nil)
            self.panel.contentView?.layer?.removeAnimation(forKey: Self.zoomKey)
            self.panel.ignoresMouseEvents = false
            self.closed()
        }
    }

    /// After Return: the prompt's row lifts off as the launch's toast (Flight), and the rest of the panel fades under
    /// it. `launch` takes the row, and what to do once the toast's glass covers it.
    func fly(_ launch: (Flight.Prompt, _ covered: @escaping () -> Void) -> Void) {
        guard isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let editor = panel.firstResponder as? PromptTextView,
              let row = editor.enclosingScrollView?.frame.height else {
            return hide(restoringFocus: true)
        }
        generation += 1
        dropFileDialog()
        let closing = generation
        leaving = true
        takesKeys = false
        // Clicks fall through the toast's window, and a double-click's second one would launch twice.
        panel.ignoresMouseEvents = true
        let height = row + 2 * Look.headerPadding
        let start = CGRect(x: glass.minX, y: glass.maxY - height, width: glass.width, height: height)
        launch(.init(text: editor.shownLines, fontSize: editor.font?.pointSize ?? PromptEditor.largest, frame: start)) { [weak self] in
            guard let self, self.generation == closing else { return }
            self.fade(to: 0, scale: 1, duration: 0.12, timing: .easeOut)
            // Once it has landed: closing a window of glass, or drawing the next opening, would hold up its frames.
            DispatchQueue.main.asyncAfter(deadline: .now() + Flight.landed) { [weak self] in
                guard let self, self.generation == closing else { return }
                self.leaving = false
                self.panel.orderOut(nil)
                self.panel.ignoresMouseEvents = false
                self.panel.contentView?.layer?.removeAnimation(forKey: Self.zoomKey)
                self.state.lifted = false
                self.closed()
            }
        }
        // The same words are on the toast now. Under its glass these would show as a blur behind them.
        state.lifted = true
        if NSApp.isActive, let previousApp { previousApp.activate() }
        previousApp = nil
    }

    private static let zoomKey = "zoom"

    /// The close: the panel fades to
    /// `alpha` while its content scales about its center to `scale`.
    private func fade(to alpha: CGFloat, scale: CGFloat, duration: TimeInterval,
                      timing: CAMediaTimingFunctionName, completion: @escaping @MainActor () -> Void = {}) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.alphaValue = alpha
            completion()
            return
        }
        if let layer = panel.contentView?.layer {
            let zoom = CABasicAnimation(keyPath: "transform")
            zoom.fromValue = layer.presentation()?.transform ?? layer.transform
            zoom.toValue = Self.transform(scale: scale, of: layer)
            zoom.duration = duration
            zoom.timingFunction = CAMediaTimingFunction(name: timing)
            zoom.fillMode = .forwards
            zoom.isRemovedOnCompletion = false
            layer.add(zoom, forKey: Self.zoomKey)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: timing)
            panel.animator().alphaValue = alpha
        } completionHandler: {
            MainActor.assumeIsolated { completion() }
        }
    }

    /// Scales `layer` about its center, wherever its anchor point is.
    private static func transform(scale: CGFloat, of layer: CALayer) -> CATransform3D {
        let dx = (0.5 - layer.anchorPoint.x) * layer.bounds.width
        let dy = (0.5 - layer.anchorPoint.y) * layer.bounds.height
        let centered = CATransform3DMakeTranslation(dx, dy, 0)
        return CATransform3DTranslate(CATransform3DScale(centered, scale, scale, 1), -dx, -dy, 0)
    }

    /// The alerts' opens still running, or done in the last 3 seconds, since the app can take the focus a moment later.
    private var opensAway = 0

    /// Opens a workspace from an alert, whose app takes the focus. What he's writing here stays for the next opening.
    func keepingDraft(_ open: () async throws -> Void) async rethrows {
        opensAway += 1
        defer { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.opensAway -= 1 } }
        try await open()
    }

    private func lostFocus(away: Bool) {
        if away, takesKeys { model.keepDraft() }
        hide()
    }

    func windowDidResignKey(_ notification: Notification) {
        if fileDialog != nil { return }
        let away = opensAway > 0
        // A press in Finder or on a screenshot's thumbnail takes focus before it
        // drags a file here, so a press waits for its release to decide.
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return lostFocus(away: away) }
        let showing = generation
        waitForRelease(showing, away: away)
    }

    private func waitForRelease(_ showing: Int, away: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.generation == showing, self.panel.isVisible else { return }
            if NSEvent.pressedMouseButtons & 1 != 0 { return self.waitForRelease(showing, away: away) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.generation == showing, !self.panel.isKeyWindow else { return }
                self.lostFocus(away: away)
            }
        }
    }

    // MARK: Attachments

    /// Keeps dropped files and images and attaches them, then takes focus back.
    private func receive(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
                    guard let url, let kept = Attachments.keep(file: url) else { return }
                    DispatchQueue.main.async { self?.model.attach([kept]) }
                }
            } else if provider.canLoadObject(ofClass: NSImage.self) {
                handled = true
                _ = provider.loadObject(ofClass: NSImage.self) { [weak self] image, _ in
                    guard let image = image as? NSImage, let kept = Attachments.keep(image: image) else { return }
                    DispatchQueue.main.async { self?.model.attach(image: kept) }
                }
            }
        }
        if handled { refocus() }
        return handled
    }

    /// Cmd+V with copied files, or an image and no text, attaches them instead of typing.
    private func pasteAttachments() -> Bool {
        let board = NSPasteboard.general
        if let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !files.isEmpty {
            model.attach(files.compactMap(Attachments.keep(file:)))
            return true
        }
        guard board.string(forType: .string) == nil, let image = NSImage(pasteboard: board),
              let kept = Attachments.keep(image: image) else { return false }
        model.attach(image: kept)
        return true
    }

    /// This opening's file dialog, which takes the keys without closing the panel.
    private var fileDialog: NSOpenPanel?

    /// The dialog closes with the opening it was for, so its files never go to the next one's prompt.
    private func dropFileDialog() {
        let dialog = fileDialog
        fileDialog = nil
        dialog?.cancel(nil)
    }

    /// ⋯ → Attach files.
    private func pickAttachments() {
        guard fileDialog == nil else { return }
        let dialog = NSOpenPanel()
        dialog.allowsMultipleSelection = true
        dialog.prompt = "Attach"
        dialog.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        fileDialog = dialog
        dialog.begin { [weak self] answer in
            guard let self, self.fileDialog === dialog else { return }
            self.fileDialog = nil
            if answer == .OK { self.model.attach(dialog.urls.compactMap(Attachments.keep(file:))) }
            self.refocus()
        }
    }

    private func refocus() {
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in self?.focusField() }
    }

    /// Keeps the top edge in place as rows come and go.
    private func fit(height: CGFloat) {
        guard height > 0, abs(height - glassHeight) > 0.5 else { return }
        let old = glass
        glassHeight = height
        place(top: old.maxY, x: old.minX)
    }

    private func place(top edge: CGFloat, x: CGFloat) {
        var frame = visible.map { Placement.frame(top: top, height: glassHeight, width: Self.width, in: $0) }
            ?? NSRect(x: x, y: edge - glassHeight, width: Self.width, height: glassHeight)
        if roomy, let bottom = visible?.minY, bottom < frame.minY {
            frame = NSRect(x: frame.minX, y: bottom, width: frame.width, height: frame.maxY - bottom)
        }
        let window = window(around: frame)
        if window != panel.frame { panel.setFrame(window, display: panel.isVisible) }
    }

    /// Before the list opens or closes. The window comes back to the glass once it has settled.
    private func makeRoom() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        roomy = true
        rooms += 1
        let room = rooms
        place(top: glass.maxY, x: glass.minX)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2 * Look.unroll) { [weak self] in
            guard let self, self.rooms == room, self.roomy else { return }
            self.roomy = false
            self.place(top: self.glass.maxY, x: self.glass.minX)
        }
    }

    private func window(around glass: NSRect) -> NSRect {
        glass.insetBy(dx: -Self.margin, dy: -Self.margin)
    }

    private func focusField() {
        guard panel.isKeyWindow, !(panel.firstResponder is PromptTextView),
              let editor = Self.prompt(in: panel.contentView) else { return }
        panel.makeFirstResponder(editor)
    }

    private static func prompt(in view: NSView?) -> PromptTextView? {
        guard let view else { return nil }
        if let editor = view as? PromptTextView { return editor }
        for subview in view.subviews {
            if let editor = prompt(in: subview) { return editor }
        }
        return nil
    }

    /// Returns true when the launcher used the key, false to let the field have it.
    private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let command = modifiers.contains(.command)
        let newLine = modifiers.contains(.shift) || modifiers.contains(.option)
        // By its letter and before the keys that go by position, so ⌘R is the key marked R on any layout.
        let isRoute = modifiers.subtracting(.capsLock) == .command && event.characters(byApplyingModifiers: .command) == "r"
        let key: Key?
        switch Int(event.keyCode) {
        case _ where isRoute: key = .route
        case 126: key = .up
        case 125: key = .down
        case 36 where newLine, 76 where newLine:
            // A new line in the prompt, which grows to five lines before it scrolls.
            guard let editor = panel.firstResponder as? NSTextView else { return false }
            editor.insertNewlineIgnoringFieldEditor(nil)
            return true
        case 36, 76: key = command ? .commandEnter : .enter
        case 53: key = .escape
        case 48 where modifiers.isEmpty: key = .tab
        case 2 where modifiers == .command: key = .call
        case 9 where command && !modifiers.contains(.shift):
            return pasteAttachments()
        case 124: key = caretAtEnd ? .right : nil
        case 123: key = .left
        default:
            if command, let digit = event.charactersIgnoringModifiers.flatMap(Int.init), (1...9).contains(digit) {
                key = .number(digit)
            } else {
                key = nil
            }
        }
        let wasOpen = model.listOpen
        guard let key, let effect = model.press(key, held: event.isARepeat) else { return false }
        if model.listOpen != wasOpen { makeRoom() }
        perform(effect)
        return true
    }

    /// Right opens a row's actions only when it wouldn't move the caret.
    private var caretAtEnd: Bool {
        guard let editor = panel.firstResponder as? NSTextView else { return true }
        let range = editor.selectedRange()
        return range.length == 0 && range.location >= (editor.string as NSString).length
    }
}

private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
