import Carbon.HIToolbox

/// A global hotkey through Carbon's RegisterEventHotKey, which needs no
/// Accessibility permission. An event tap that consumes the same keys (as
/// Hammerspoon's can) stops presses from reaching it.
final class Hotkey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void
    /// When the press being handled went down, in seconds since boot.
    fileprivate(set) static var pressed: TimeInterval?
    private(set) var status: OSStatus = noErr
    /// Each hotkey's own ID, since every handler on the app target sees every press.
    fileprivate let id: UInt32
    private static var nextID: UInt32 = 1

    private let keyCode: UInt32
    private let modifiers: UInt32
    private let isTestKey: Bool

    /// Set in an ad hoc build on the daily Mac, where the installed launcher holds these keys: only a test key registers,
    /// and any other reads as taken by another app.
    static var testKeysOnly = false

    /// `registered: false` installs the handler only, for a key that `register()` holds later.
    init(keyCode: UInt32, modifiers: UInt32, registered: Bool = true, isTestKey: Bool = false, action: @escaping () -> Void) {
        self.isTestKey = isTestKey
        self.action = action
        self.keyCode = keyCode
        self.modifiers = modifiers
        id = Self.nextID
        Self.nextID += 1
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        status = InstallEventHandler(GetApplicationEventTarget(), hotkeyHandler, 1, &spec,
                                     Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        if status == noErr, registered { register() }
    }

    fileprivate static let signature: OSType = 0x5044_4C4E // "PDLN"

    fileprivate func fire() { action() }

    var isRegistered: Bool { hotKeyRef != nil }

    /// Holds the key until `unregister()`. Its status says whether another app has it.
    @discardableResult
    func register() -> OSStatus {
        guard hotKeyRef == nil, handlerRef != nil else { return status }
        guard isTestKey || !Self.testKeysOnly else {
            status = OSStatus(eventHotKeyExistsErr)
            return status
        }
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr { hotKeyRef = nil }
        return status
    }

    /// Lets the key reach other apps again. The handler stays, so the object lives until the app quits, as every
    /// hotkey here does.
    func unregister() {
        guard let hotKeyRef else { return }
        UnregisterEventHotKey(hotKeyRef)
        self.hotKeyRef = nil
    }
}

/// Carbon delivers hotkey events on the main thread.
/// A press that belongs to another hotkey passes on to the next handler.
private let hotkeyHandler: EventHandlerUPP = { _, event, userData in
    guard let userData, let event else { return OSStatus(eventNotHandledErr) }
    var pressed = EventHotKeyID()
    let read = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                 nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
    guard read == noErr else { return OSStatus(eventNotHandledErr) }
    let address = Int(bitPattern: userData), down = GetEventTime(event)
    return MainActor.assumeIsolated {
        let hotkey = Unmanaged<Hotkey>.fromOpaque(UnsafeRawPointer(bitPattern: address)!).takeUnretainedValue()
        guard pressed.signature == Hotkey.signature, pressed.id == hotkey.id else { return OSStatus(eventNotHandledErr) }
        Hotkey.pressed = down
        hotkey.fire()
        Hotkey.pressed = nil
        return noErr
    }
}
