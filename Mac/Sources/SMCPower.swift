import Foundation
#if os(macOS)
import IOKit
#endif

/// The Mac's power from the SMC, which measures it continuously, where macOS updates the battery's IOKit readings about
/// once a minute. Reading needs no root. The keys match what BatteryReading calls the same things: on 2026-12-14 `PDTR`
/// and PowerTelemetryData's SystemPowerIn both read 135.4 W, and `PSTR` moved around its SystemLoad.
struct SMCPower: Equatable, Sendable {
    /// Watts coming in from the adapter (`PDTR`).
    var adapterIn: Double?
    /// Watts the whole system draws (`PSTR`).
    var system: Double?
    /// The battery's watts, positive while charging (`B0AV` times `B0AC`).
    var battery: Double?

    /// The draw as BatteryReading.drawW counts it: the larger of the two on the charger, the battery's drain off it.
    func draw(external: Bool) -> Double? {
        guard external else { return battery.map { max(0, -$0) } }
        return [adapterIn, system].compactMap { $0 }.filter { $0 > 0 }.max()
    }

    /// Nil where no key reads, as on the iPhone.
    @MainActor
    static func read() -> SMCPower? {
        #if os(macOS)
        let smc = SMC.shared
        let volts = smc.integer("B0AV").map { Double(UInt16(bitPattern: $0)) / 1000 }, amps = smc.integer("B0AC").map { Double($0) / 1000 }
        let p = SMCPower(adapterIn: smc.float("PDTR"), system: smc.float("PSTR"),
                         battery: volts.flatMap { v in amps.map { v * $0 } })
        return p.adapterIn == nil && p.system == nil && p.battery == nil ? nil : p
        #else
        return nil
        #endif
    }
}

#if os(macOS)
/// Reads SMC keys through the AppleSMC user client, as macmon does. One connection, opened at the first read. The calls
/// pass the driver's 80-byte struct, whose fields sit at fixed offsets.
@MainActor
private final class SMC {
    static let shared = SMC()

    private static let size = 80, sizeAt = 28, typeAt = 32, resultAt = 40, commandAt = 42, bytesAt = 48
    private static let readValue: UInt8 = 5, readInfo: UInt8 = 9
    private var connection: io_connect_t = 0

    private init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        if IOServiceOpen(service, mach_task_self_, 0, &connection) != KERN_SUCCESS { connection = 0 }
    }

    /// A finite `flt ` key's value.
    func float(_ key: String) -> Double? {
        guard let (type, bytes) = value(key), type == "flt ", bytes.count == 4 else { return nil }
        let v = Double(bytes.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
        return v.isFinite ? v : nil
    }

    /// A 2-byte key's value (`si16`, or `ui16` by its bits).
    func integer(_ key: String) -> Int16? {
        guard let (type, bytes) = value(key), type == "si16" || type == "ui16", bytes.count == 2 else { return nil }
        return bytes.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }
    }

    private func value(_ key: String) -> (type: String, bytes: [UInt8])? {
        var input = [UInt8](repeating: 0, count: Self.size)
        for (i, b) in key.utf8.reversed().enumerated() { input[i] = b }
        input[Self.commandAt] = Self.readInfo
        guard let info = call(input) else { return nil }
        let count = info[Self.sizeAt..<Self.typeAt].withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        guard (1...32).contains(count) else { return nil }
        let type = String(decoding: info[Self.typeAt..<Self.typeAt + 4].reversed(), as: UTF8.self)
        for i in Self.sizeAt..<Self.typeAt { input[i] = info[i] }
        input[Self.commandAt] = Self.readValue
        guard let out = call(input) else { return nil }
        return (type, Array(out[Self.bytesAt..<Self.bytesAt + count]))
    }

    private func call(_ input: [UInt8]) -> [UInt8]? {
        guard connection != 0 else { return nil }
        var out = [UInt8](repeating: 0, count: Self.size), size = Self.size
        guard IOConnectCallStructMethod(connection, 2, input, Self.size, &out, &size) == KERN_SUCCESS, out[Self.resultAt] == 0 else { return nil }
        return out
    }
}
#endif
