#if os(macOS)
import AppKit
import Carbon.HIToolbox
import os

private let log = Logger(subsystem: "Fleet", category: "hotkey")

/// A system-wide shortcut through Carbon's hot keys, which need no
/// accessibility permission. ⌘⌃] opens Quotas' popover, ⌘⌃[ Pipeline's,
/// ⌘⌃; Macs' and ⌘⌃' Battery's.
@MainActor
final class HotKey {
    // Only `deinit` reads these off the main actor, when nothing else can.
    private nonisolated(unsafe) var ref: EventHotKeyRef?
    private nonisolated(unsafe) var handler: EventHandlerRef?
    private let action: () -> Void
    private let id: UInt32
    private let keyCode: Int
    private let modifiers: Int
    private static var nextID: UInt32 = 1

    init(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        self.keyCode = keyCode
        self.modifiers = modifiers
        id = Self.nextID
        Self.nextID += 1
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        // Every handler sees every hot key, so each passes on the ones that aren't its own.
        InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let data, let event else { return OSStatus(eventNotHandledErr) }
            let hotKey = Unmanaged<HotKey>.fromOpaque(data).takeUnretainedValue()
            var pressed = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            guard pressed.id == hotKey.id else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                log.notice("hot key \(hotKey.id) pressed; front \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?", privacy: .public)")
                hotKey.action()
            }
            return noErr
        }, 1, &spec, me, &handler)
        Self.all.removeAll { $0.key == nil }
        Self.all.append(Weak(key: self))
        if !Self.isSuspended { register() }
        Self.swallowWhileActive()
    }

    /// The handler holds this unretained, so it can't outlive it.
    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }

    private func register() {
        guard ref == nil else { return }
        let id = EventHotKeyID(signature: OSType(0x5154_4153), id: self.id) // "QTAS"
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(), 0, &ref)
        if status != noErr { ref = nil }
        log.notice("hot key \(self.id) key \(self.keyCode) registered: \(status)")
    }

    private struct Weak { weak var key: HotKey? }
    private static var all: [Weak] = []
    private(set) static var isSuspended = false
    /// Whether macOS has this one now.
    var isRegistered: Bool { ref != nil }

    /// Turns every one of Fleet's shortcuts off, and lets their keys through to its windows, until `resume`.
    static func suspend() {
        isSuspended = true
        for key in all.compactMap(\.key) {
            if let ref = key.ref { UnregisterEventHotKey(ref) }
            key.ref = nil
        }
    }

    static func resume() {
        isSuspended = false
        for key in all.compactMap(\.key) { key.register() }
    }

    /// Whether one of Fleet's shortcuts has these keys now, so its action has already run.
    static func takes(code: UInt16, flags: UInt) -> Bool {
        all.compactMap(\.key).contains { $0.isRegistered && $0.keyCode == Int(code) && Self.flags($0.modifiers) == flags }
    }

    private static var monitor: Any?

    private static func flags(_ carbon: Int) -> UInt {
        var f: NSEvent.ModifierFlags = []
        if carbon & cmdKey != 0 { f.insert(.command) }
        if carbon & controlKey != 0 { f.insert(.control) }
        if carbon & optionKey != 0 { f.insert(.option) }
        if carbon & shiftKey != 0 { f.insert(.shift) }
        return f.rawValue
    }

    /// While a Fleet popover is open, Fleet is the active app and the shortcut's key also reaches
    /// the popover's window. Nothing there handles it, so macOS beeped (⌘⌃+ with Macs open).
    /// The hot key has already acted, so the copy is dropped.
    private static func swallowWhileActive() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let f = event.modifierFlags.intersection([.command, .control, .option, .shift]).rawValue
            if !isSuspended, event.modifierFlags.contains(.control) { log.notice("keyDown \(event.keyCode) flags \(f) reached Fleet") }
            return takes(code: event.keyCode, flags: f) ? nil : event
        }
    }
}
#endif
