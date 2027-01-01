import SwiftUI

/// Low / Automatic / High for one Mac's current power source, in the Battery popover and in each Mac's
/// section of the Macs popover. Where fleet-powermode isn't installed it shows the mode and a
/// "Copy install command" instead, as the fan row does. It changes nothing until clicked.
struct PowerPicker: View {
    var power: PowerMode
    /// The Battery popover, at 360 pt, puts the caption in its heading instead.
    var caption = true
    /// The mode to select: what he just picked (`MacsStore.shownPower`) before the Mac reads it.
    var picked: String?
    var set: (String) -> Void
    #if os(macOS)
    @FocusState private var focused: Bool
    /// Handing the keyboard focus to the control that replaced the last one.
    @State private var refocus: Task<Void, Never>?
    #endif

    #if os(macOS)
    /// Whether a key or the mouse went down after `began`, in seconds since the Mac started.
    private static func pressed(since began: TimeInterval) -> Bool {
        let elapsed = ProcessInfo.processInfo.systemUptime - began
        return [CGEventType.keyDown, .leftMouseDown].contains { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < elapsed }
    }
    #endif

    /// A mode's key, its word's first letter: L, A or H.
    static func key(_ mode: String) -> Character { PowerMode.word(mode).lowercased().first ?? "?" }

    /// The picker's keys, or none where its helper isn't installed. The mode it's on already has nothing to do.
    static func keys(_ power: PowerMode, picked: String?, section: String, set: @escaping (String) -> Void) -> [PopoverKey] {
        guard power.installed else { return [] }
        return power.offered.map { mode in
            PopoverKey(key: key(mode), name: PowerMode.word(mode), section: section) { if mode != picked ?? power.current { set(mode) } }
        }
    }

    var body: some View {
        if power.installed {
            Picker("", selection: Binding(get: { picked ?? power.current ?? "auto" }, set: { set($0) })) {
                ForEach(power.offered, id: \.self) { KeySegment(PowerMode.word($0), Self.key($0)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
            #if os(macOS)
            // A new control as the keys come and go: the old one keeps a segment's words beside its picture ("Low L Low").
            .id(PopoverKeys.shared.held)
            // The new one takes the old one's keyboard focus, so the arrow keys still change the mode.
            .focused($focused)
            .onChange(of: PopoverKeys.shared.held) {
                guard focused || refocus != nil else { return }
                refocus?.cancel()
                focused = false
                refocus = Task {
                    // Focus asked for before the new control is in the window is dropped, so it's asked for until it holds,
                    // or until he presses a key or clicks, which may have moved it on purpose.
                    let began = ProcessInfo.processInfo.systemUptime
                    for _ in 0..<10 {
                        focused = true
                        try? await Task.sleep(for: .milliseconds(30))
                        if Task.isCancelled { return }
                        if focused || Self.pressed(since: began) { break }
                    }
                    refocus = nil
                }
            }
            #endif
            if caption, !power.caption.isEmpty { Text(power.caption).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            Spacer(minLength: 0)
        } else {
            Text("\(power.current.map(PowerMode.word) ?? "Unknown") · control not installed")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            #if os(macOS)
            // The install runs in a Mac's Terminal, so the phone has no Copy (docs/plans/fleet-iphone.md, technical call 3).
            if let cmd = power.install {
                Button("Copy install command") { Platform.copy(cmd) }.controlSize(.small)
            }
            #endif
        }
    }
}

/// One Mac's power mode in words, where there's nowhere to send a new one.
struct PowerReading: View {
    var power: PowerMode
    var caption = true

    var body: some View {
        Text(power.current.map(PowerMode.word) ?? "Unknown").font(.caption.weight(.semibold)).lineLimit(1)
        if caption, !power.caption.isEmpty { Text(power.caption).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        Spacer(minLength: 0)
    }
}
