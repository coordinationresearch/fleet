import SwiftUI

/// One key that works while a popover is open, as a click on its button would.
struct PopoverKey {
    /// The key as AppKit types it: lowercase for a letter, "\r" for Return.
    let key: Character
    /// What it does, in its button's words. A second press runs a `twice` key only while the words are still the same.
    let name: String
    /// The key takes two presses, since a stray one would move every session.
    var twice = false
    /// It runs with ⌘ even before the keys show, as ⌘R did here. No other key does, so a quick ⌘H or ⌘C stays macOS's own.
    var command = false
    /// The section its button is in. The key opens it and scrolls to it, so he sees what the key did.
    var section: String?
    let action: @MainActor () -> Void
}

#if os(macOS)
import AppKit

/// The four popovers' single keys (docs/adr/the-app.md). Each view lists its own with `popoverKeys`, and its buttons
/// draw them with `KeyCap` while he holds ⌘. A key works alone, or with that ⌘ still down once the keys show.
@MainActor @Observable
final class PopoverKeys {
    static let shared = PopoverKeys()

    /// ⌘ has been down by itself for a moment, so the buttons show their keys.
    var held = false
    /// The name of the key pressed once, waiting for its second press.
    var armed: String?

    /// Long enough that a quick ⌘C shows nothing.
    nonisolated static let hold: TimeInterval = 0.2
    /// How long the second press has.
    nonisolated static let again: TimeInterval = 2

    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    /// When the first press was made, on the events' own clock.
    @ObservationIgnored private var armedAt: TimeInterval = 0
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private let sources = NSHashTable<KeySourceView>.weakObjects()

    fileprivate func add(_ source: KeySourceView) {
        sources.add(source)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            MainActor.assumeIsolated { Self.shared.takes(event) } ? nil : event
        }
    }

    /// Forgets a held ⌘ and a first press, as a popover closes.
    func reset() {
        waiting?.cancel()
        waiting = nil
        if held { held = false }
        disarm()
    }

    func disarm() {
        expiry?.cancel()
        if armed != nil { armed = nil }
    }

    /// Whether the event was one of the keys, and has run.
    private func takes(_ event: NSEvent) -> Bool {
        guard let window = event.window ?? NSApp.keyWindow else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.type == .flagsChanged {
            // ⇧ joining a held ⌘ keeps the keys up, since + needs it.
            command(flags == .command || held && flags == [.command, .shift], in: window)
            return false
        }
        waiting?.cancel()
        waiting = nil
        // Some keyboards, a German one for example, type the brackets with ⌥.
        if flags == .option, let bracket = event.characters?.first, "[]".contains(bracket) {
            return press(bracket, isRepeat: event.isARepeat, at: event.timestamp, in: window)
        }
        let rest = flags.subtracting(.shift)
        guard rest.isEmpty || rest == .command, let key = event.charactersIgnoringModifiers?.lowercased().first,
              !flags.contains(.shift) || key == "+" else {
            disarm()
            return false
        }
        return press(key, isRepeat: event.isARepeat, quick: rest == .command && !held, at: event.timestamp, in: window)
    }

    /// ⌘ went down by itself in `window` (true), or up, or another modifier joined it.
    func command(_ down: Bool, in window: NSWindow) {
        guard down, !Self.typing(in: window), sources(in: window).contains(where: { !$0.keys().isEmpty }) else {
            waiting?.cancel()
            waiting = nil
            if held { held = false }
            return
        }
        guard !held, waiting == nil else { return }
        waiting = Task {
            try? await Task.sleep(for: .seconds(Self.hold))
            guard !Task.isCancelled else { return }
            waiting = nil
            held = true
        }
    }

    /// Runs `key` in `window`, or for a `twice` key waits for the second press. `quick` is a press with ⌘ before the keys
    /// showed. `at` is when he pressed it, so a press the app gets to late still counts from its own time. False when
    /// nothing there has the key.
    @discardableResult
    func press(_ key: Character, isRepeat: Bool = false, quick: Bool = false, at: TimeInterval = ProcessInfo.processInfo.systemUptime,
               in window: NSWindow) -> Bool {
        let sources = sources(in: window)
        guard !Self.typing(in: window), let hit = sources.lazy.flatMap({ $0.keys() }).first(where: { $0.key == key && (!quick || $0.command) }) else {
            disarm()
            return false
        }
        // A key held down is one press, so it can't be its own second one.
        guard !isRepeat else { return true }
        let second = armed == hit.name && at - armedAt <= Self.again
        disarm()
        if let section = hit.section { sources.first { $0.section == section }?.show() }
        if hit.twice, !second {
            armed = hit.name
            armedAt = at
            expiry = Task {
                try? await Task.sleep(for: .seconds(Self.again))
                if !Task.isCancelled { armed = nil }
            }
        } else {
            hit.action()
        }
        return true
    }

    private func sources(in window: NSWindow) -> [KeySourceView] { sources.allObjects.filter { $0.window === window } }

    /// Whether he's typing in a field there, such as the load cap's numbers.
    private static func typing(in window: NSWindow) -> Bool { (window.firstResponder as? NSText)?.isEditable == true }
}

/// Holds a view's keys, and a section's place, in the popover's window. It draws nothing and takes no clicks.
private final class KeySourceView: NSView {
    var keys: () -> [PopoverKey] = { [] }
    var section: String?
    var isOpen = true
    var toggle: () -> Void = {}

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() { if window != nil { PopoverKeys.shared.add(self) } }

    /// The scroll still to come, one for every section, so an earlier key's can't undo a later one's.
    private static var scrolling: Task<Void, Never>?

    /// Opens the section if it's closed, then scrolls its top into view once it has drawn, its rows all the way open.
    func show() {
        let opens = !isOpen
        if opens { toggle() }
        Self.scrolling?.cancel()
        Self.scrolling = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.05 + (opens && !Platform.reduceMotion ? Animation.foldTime : 0)))
            // Closed again before it had opened: he has moved on.
            guard !Task.isCancelled, let self, isOpen || !opens else { return }
            scrollToVisible(NSRect(x: 0, y: 0, width: bounds.width, height: min(bounds.height, 160)))
        }
    }
}

private struct KeySource: NSViewRepresentable {
    var keys: () -> [PopoverKey]
    var section: String?
    var isOpen = true
    var toggle: () -> Void = {}

    func makeNSView(context: Context) -> KeySourceView { KeySourceView() }
    func updateNSView(_ view: KeySourceView, context: Context) {
        view.keys = keys
        view.section = section
        view.isOpen = isOpen
        view.toggle = toggle
    }
}
#endif

extension View {
    /// Keys that work while this view's popover is open. `keys` is read at each press, so it lists only what a click could
    /// do then. `phone` has the ones a keyboard connected to the iPhone presses too, while this view has the focus.
    @ViewBuilder func popoverKeys(phone: String = "", _ keys: @escaping () -> [PopoverKey]) -> some View {
        #if os(macOS)
        background(KeySource(keys: keys))
        #else
        if phone.isEmpty { self } else {
            onKeyPress(keys: Set(phone.map { KeyEquivalent($0) }), phases: .down) { press in
                guard let hit = keys().first(where: { $0.key == press.key.character }), !hit.twice,
                      hit.command || !press.modifiers.contains(.command) else { return .ignored }
                hit.action()
                return .handled
            }
        }
        #endif
    }

    /// The key in this view's place while he holds ⌘, so nothing beside it moves.
    @ViewBuilder func keyOver(_ key: Character?) -> some View {
        #if os(macOS)
        if let key { opacity(PopoverKeys.shared.held ? 0 : 1).overlay { KeyCap(key) } } else { self }
        #else
        self
        #endif
    }

    /// A fold's place for the keys of the buttons inside it, and its own key when it has one.
    func sectionKey(_ key: Character?, _ name: String, open: Bool, toggle: @escaping () -> Void) -> some View {
        #if os(macOS)
        background(KeySource(keys: {
            guard let key else { return [] }
            return [PopoverKey(key: key, name: name, section: open ? nil : name) { if open { toggle() } }]
        }, section: name, isOpen: open, toggle: toggle))
        #else
        self
        #endif
    }
}

/// A key as Planner and the launcher draw one: 15 points tall in the color of the words beside it. It shows only while he holds ⌘, and never on the phone.
struct KeyCap: View {
    let key: String
    /// Drawn without ⌘ held, for a button that asks for its key again.
    var always = false

    init(_ key: Character, always: Bool = false) {
        self.key = key == "\r" ? "↩" : key == "-" ? "−" : String(key).uppercased()
        self.always = always
    }

    var body: some View {
        #if os(macOS)
        if always || PopoverKeys.shared.held {
            let shape = RoundedRectangle(cornerRadius: 4)
            Text(verbatim: key).font(.system(size: 9.5, weight: .medium)).monospacedDigit().opacity(0.8)
                .offset(y: key == "↩" ? 1 : 0)
                .lineLimit(1).padding(.horizontal, 3)
                .frame(minWidth: 15, minHeight: 15, maxHeight: 15)
                .background(.foreground.opacity(0.06), in: shape)
                .overlay(shape.strokeBorder(.foreground.opacity(0.18), lineWidth: 1))
                .fixedSize()
                // Shorter than any line it sits in, so nothing moves up or down when the keys show.
                .padding(.vertical, -4)
                .accessibilityHidden(true)
        }
        #endif
    }
}

/// A button's words, then its key while he holds ⌘.
struct KeyLabel: View {
    let words: String
    let key: Character
    var gap: CGFloat = 6
    init(_ words: String, _ key: Character, gap: CGFloat = 6) { self.words = words; self.key = key; self.gap = gap }
    var body: some View {
        HStack(spacing: gap) {
            Text(words)
            KeyCap(key)
        }
    }
}

/// What a key does and the key, both only while he holds ⌘: for a key with no button on the screen.
struct KeyHint: View {
    let words: String
    let key: Character
    init(_ words: String, _ key: Character) { self.words = words; self.key = key }
    var body: some View {
        #if os(macOS)
        if PopoverKeys.shared.held { KeyLabel(words, key, gap: 4) }
        #endif
    }
}

/// "Press O again", for a button whose key was pressed once.
struct PressAgain: View {
    let key: Character
    var body: some View {
        HStack(spacing: 4) {
            Text("Press")
            KeyCap(key, always: true)
            Text("again")
        }
        .lineLimit(1).fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Press \(String(key).uppercased()) again")
    }
}

/// A small button with a key. While a `twice` key waits for its second press the button is yellow and says so; a click
/// always runs it.
struct KeyButton: View {
    let words: String
    let key: Character
    let action: () -> Void

    init(_ words: String, _ key: Character, action: @escaping () -> Void) {
        self.words = words
        self.key = key
        self.action = action
    }

    var body: some View {
        #if os(macOS)
        if PopoverKeys.shared.armed == words {
            Button { PopoverKeys.shared.disarm(); action() } label: {
                PressAgain(key: key).font(.system(size: 11)).foregroundStyle(Theme.ink.opacity(0.88))
                    .padding(.horizontal, 8).frame(height: 19)
                    .background(Theme.saverOut, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
        } else {
            Button(action: action) { KeyLabel(words, key) }
        }
        #else
        Button(words, action: action)
        #endif
    }
}

/// A segmented picker's segment with its key. A segment draws one text or one image, so while he holds ⌘ the words and
/// the key are a picture of both.
struct KeySegment: View {
    let words: String
    let key: Character
    init(_ words: String, _ key: Character) { self.words = words; self.key = key }

    var body: some View {
        #if os(macOS)
        if PopoverKeys.shared.held, let image = Self.image(words, key) {
            Image(nsImage: image).accessibilityLabel(words)
        } else {
            Text(words)
        }
        #else
        Text(words)
        #endif
    }

    #if os(macOS)
    private static var images: [String: NSImage] = [:]

    private static func image(_ words: String, _ key: Character) -> NSImage? {
        if let image = images[words] { return image }
        let renderer = ImageRenderer(content: HStack(spacing: 5) {
            Text(words).font(.system(size: 11))
            KeyCap(key, always: true)
        }.padding(.vertical, 1).padding(.horizontal, 3).foregroundStyle(Theme.ink))
        renderer.scale = 2
        let image = renderer.nsImage
        image?.isTemplate = true
        images[words] = image
        return image
    }
    #endif
}
