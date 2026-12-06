#if DEBUG
import AppKit
import SwiftUI

/// `Fleet Dev --screenshots <dir>` draws the README's pictures offscreen and quits. scripts/screenshots.py runs it
/// in a made-up home folder, so no real account, Mac or battery shows.
@MainActor
enum Screenshots {
    static var directory: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--screenshots"), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    static func run(store: UsageStore, to dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fixture = Readers.home.appendingPathComponent("macs.json")
        guard let data = try? Data(contentsOf: fixture), let reading = try? JSONDecoder().decode(MacsReading.self, from: data) else {
            FileHandle.standardError.write(Data("No macs.json in \(Readers.home.path): run scripts/screenshots.py\n".utf8))
            exit(1)
        }
        await store.refreshUsage()
        await store.refreshSpend()
        write(PopoverView(store: store, scrolls: false), to: dir.appendingPathComponent("quotas.png"))

        let macs = MacsStore(reading: reading)
        macs.selected = reading.macs.first?.key
        if let first = reading.macs.first { await macs.readLong(first) }
        write(MacsView(store: macs, scrolls: false), to: dir.appendingPathComponent("macs.png"))

        let battery = demoBattery(now: .now)
        write(BatteryView(store: battery, macs: macs), to: dir.appendingPathComponent("battery.png"))

        let bar = HStack(spacing: 14) {
            Image(nsImage: MacsItemController.image(reading))
            Image(nsImage: StatusItemController.image(claude: store.claude, others: store.others, expected: store.expected, burn: StatusItemController.pace(store)))
            Image(nsImage: BatteryItemController.image(battery.reading, minutes: battery.minutesLeft?.minutes, limit: battery.limitState))
        }
        write(bar.padding(.horizontal, 12).padding(.vertical, 5), to: dir.appendingPathComponent("menubar.png"))
        NSApp.terminate(nil)
    }

    /// A laptop on battery at 62%, after a day mostly on the charger.
    private static func demoBattery(now: Date) -> BatteryStore {
        let r = BatteryReading(pct: 62, external: false, charging: false, full: false, remainingMAh: 4890, maxMAh: 7883, designMAh: 8579,
                               cycles: 128, volts: 11.9, amps: -2.4, celsius: 30.2, macMinutes: 205, adapter: nil, telemetryW: nil,
                               notChargingReason: nil)
        let t = now.timeIntervalSince1970
        let recent = (0...36).map { i -> BatterySample in
            let wobble = Double(i % 3) - 1
            return BatterySample(t: t - Double(36 - i) * 10, pct: r.pct, draw: r.drawW + wobble, batt: r.batteryW - wobble, ac: false)
        }
        var pct = 100.0
        var day: [BatterySample] = []
        for m in stride(from: 1440, to: 0, by: -1) {
            let x = Double(m)
            let onBattery = m < 110 || (m > 780 && m < 860)
            let draw: Double = onBattery ? 28 + 6 * sin(x / 11) : 40 + 25 * max(0, sin(x / 170)) + Double(m % 4)
            pct = onBattery ? max(62, pct - draw / 75) : min(100, pct + 0.6)
            day.append(BatterySample(t: t - x * 60, pct: Int(pct), draw: draw, batt: onBattery ? -draw : 0, ac: !onBattery))
        }
        let users = [("swift-frontend", 92.0), ("WindowServer", 41.0), ("node", 38.0), ("Safari", 17.0), ("Claude Code", 9.5)]
            .enumerated().map { EnergyUser(pid: 1000 + $0.offset, command: $0.element.0, power: $0.element.1) }
        return BatteryStore(reading: r, recent: recent, day: day, users: users, now: now)
    }

    /// Draws the view in a window that never comes on screen, at 2x, so AppKit's controls draw too.
    private static func write(_ view: some View, to url: URL) {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: .now + 0.8)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif
