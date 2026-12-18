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

    var body: some View {
        if power.installed {
            Picker("", selection: Binding(get: { picked ?? power.current ?? "auto" }, set: { set($0) })) {
                ForEach(power.offered, id: \.self) { Text(PowerMode.word($0)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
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
