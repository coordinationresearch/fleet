// worker-fans: read a Mac's fans, force them to maximum or a percent of it, or hand them back to macOS.
//
//   worker-fans status    JSON: each fan's actual, min, max and target rpm and mode (needs no root)
//   worker-fans max       force every fan to its maximum rpm (root)
//   worker-fans auto      hand every fan back to macOS's automatic control (root)
//   worker-fans set N     force every fan to N% of its maximum, N from 30 to 100, never under its minimum (root)
//
// Apple Silicon M1–M4 forced mode: write Ftst=1 (thermalmonitord yields), then F{n}Md=1 and
// F{n}Tg=<rpm as a little-endian float>. Automatic: F{n}Md=0, F{n}Tg=0, then Ftst=0. Keys, data
// types and the unlock sequence follow Stats (github.com/exelban/stats, SMC/smc.swift; MIT, Copyright (c) 2019
// Serhiy Mytrovtsiy).
// Installed root-owned at /usr/local/sbin/worker-fans by install-fans.sh; source in
// ~/.local/share/fleet/mac-load/fans/. Build: swiftc -O worker-fans.swift -o worker-fans
import Foundation
import IOKit

typealias Bytes32 = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)

struct KeyData {
    struct Vers { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0; var release: UInt16 = 0 }
    struct PLimit { var version: UInt16 = 0, length: UInt16 = 0; var cpu: UInt32 = 0, gpu: UInt32 = 0, mem: UInt32 = 0 }
    struct KeyInfo { var dataSize: UInt32 = 0; var dataType: UInt32 = 0; var dataAttributes: UInt8 = 0 }
    var key: UInt32 = 0
    var vers = Vers()
    var pLimit = PLimit()
    var keyInfo = KeyInfo()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: Bytes32 = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}

struct Value {
    let key: String
    var size: UInt32 = 0
    var type = ""
    var bytes = [UInt8](repeating: 0, count: 32)
}

func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
func fromFourCC(_ v: UInt32) -> String {
    String(bytes: [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)], encoding: .ascii) ?? "?"
}

final class SMC {
    var conn: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess else { return nil }
    }

    deinit { IOServiceClose(conn) }

    private func call(_ input: inout KeyData, _ output: inout KeyData) -> kern_return_t {
        var outSize = MemoryLayout<KeyData>.stride
        return IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<KeyData>.stride, &output, &outSize)
    }

    func read(_ key: String) -> Value? {
        var input = KeyData(), output = KeyData()
        input.key = fourCC(key)
        input.data8 = 9  // key info
        guard call(&input, &output) == kIOReturnSuccess, output.result == 0, output.keyInfo.dataSize > 0 else { return nil }
        var v = Value(key: key)
        v.size = output.keyInfo.dataSize
        v.type = fromFourCC(output.keyInfo.dataType)
        input.keyInfo.dataSize = output.keyInfo.dataSize
        input.data8 = 5  // read bytes
        output = KeyData()
        guard call(&input, &output) == kIOReturnSuccess, output.result == 0 else { return nil }
        withUnsafeBytes(of: output.bytes) { raw in
            for i in 0..<min(Int(v.size), 32) { v.bytes[i] = raw[i] }
        }
        return v
    }

    func write(_ v: Value) -> Bool {
        var input = KeyData(), output = KeyData()
        input.key = fourCC(v.key)
        input.data8 = 6  // write bytes
        input.keyInfo.dataSize = v.size
        withUnsafeMutableBytes(of: &input.bytes) { raw in
            for i in 0..<32 { raw[i] = v.bytes[i] }
        }
        return call(&input, &output) == kIOReturnSuccess && output.result == 0
    }

    func writeRetrying(_ v: Value, attempts: Int = 10, delay: UInt32 = 50_000) -> Bool {
        for i in 0..<attempts {
            if write(v) { return true }
            if i < attempts - 1 { usleep(delay) }
        }
        return false
    }

    func number(_ key: String) -> Double? {
        guard let v = read(key) else { return nil }
        switch v.type {
        case "flt ": return Double(v.bytes.withUnsafeBytes { $0.load(as: Float.self) })
        case "fpe2": return Double((Int(v.bytes[0]) << 6) + (Int(v.bytes[1]) >> 2))
        case "ui8 ": return Double(v.bytes[0])
        case "ui16": return Double(Int(v.bytes[0]) << 8 | Int(v.bytes[1]))
        case "ui32": return Double(UInt32(v.bytes[0]) << 24 | UInt32(v.bytes[1]) << 16 | UInt32(v.bytes[2]) << 8 | UInt32(v.bytes[3]))
        default: return nil
        }
    }

    func modeKey(_ id: Int) -> String { read("F\(id)md") != nil ? "F\(id)md" : "F\(id)Md" }

    func setByte(_ key: String, _ value: UInt8, attempts: Int = 10, delay: UInt32 = 50_000) -> Bool {
        guard var v = read(key) else { return false }
        if v.bytes[0] == value { return true }
        v.bytes[0] = value
        return writeRetrying(v, attempts: attempts, delay: delay)
    }

    func setTarget(_ id: Int, _ rpm: Double) -> Bool {
        guard var v = read("F\(id)Tg") else { return false }
        if v.type == "flt " {
            let b = withUnsafeBytes(of: Float(rpm)) { Array($0) }
            for i in 0..<4 { v.bytes[i] = b[i] }
        } else if v.type == "fpe2" {
            let s = Int(rpm)
            v.bytes[0] = UInt8(s >> 6 & 255)
            v.bytes[1] = UInt8((s << 2) & 255)
        } else {
            return false
        }
        return writeRetrying(v)
    }

    var fanCount: Int { Int(number("FNum") ?? 0) }

    /// Forced mode on one fan: a direct mode write (M5+), else the Ftst unlock (M1–M4).
    func force(_ id: Int) -> Bool {
        let mk = modeKey(id)
        if setByte(mk, 1, attempts: 1) { return true }
        guard let ftst = read("Ftst") else { return false }
        if ftst.bytes[0] != 1 {
            guard setByte("Ftst", 1, attempts: 100) else { return false }
            usleep(3_000_000)  // thermalmonitord yields control
        }
        return setByte(mk, 1, attempts: 300, delay: 100_000)
    }

    func automatic() -> Bool {
        var ok = true
        for id in 0..<fanCount {
            if !setByte(modeKey(id), 0) { ok = false }
            _ = setTarget(id, 0)
        }
        if read("Ftst") != nil, !setByte("Ftst", 0) { ok = false }
        return ok
    }
}

func status(_ smc: SMC) -> [String: Any] {
    var fans: [[String: Any]] = []
    for id in 0..<smc.fanCount {
        fans.append([
            "id": id,
            "actual": Int(smc.number("F\(id)Ac") ?? -1),
            "min": Int(smc.number("F\(id)Mn") ?? -1),
            "max": Int(smc.number("F\(id)Mx") ?? -1),
            "target": Int(smc.number("F\(id)Tg") ?? -1),
            "mode": Int(smc.read(smc.modeKey(id))?.bytes[0] ?? 255),
        ])
    }
    var out: [String: Any] = ["fans": fans]
    if let f = smc.read("Ftst") { out["ftst"] = Int(f.bytes[0]) }
    out["forced"] = fans.contains { ($0["mode"] as? Int) == 1 }
    return out
}

func printJSON(_ obj: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    print(String(decoding: data, as: UTF8.self))
}

let args = CommandLine.arguments
// The percent is checked here too, not only in sudoers: a whole number from 30 to 100 and nothing after it.
let setPercent: Int? = args.count == 3 && args[1] == "set" ? Int(args[2]).flatMap { (30...100).contains($0) ? $0 : nil } : nil
guard (args.count == 2 && ["status", "max", "auto"].contains(args[1])) || setPercent != nil else {
    FileHandle.standardError.write("usage: worker-fans status|max|auto|set 30-100\n".data(using: .utf8)!)
    exit(2)
}
guard let smc = SMC() else {
    FileHandle.standardError.write("worker-fans: can't open AppleSMC\n".data(using: .utf8)!)
    exit(1)
}
switch args[1] {
case "status":
    printJSON(status(smc))
case "max", "set":
    guard geteuid() == 0 else { FileHandle.standardError.write("worker-fans: \(args[1]) needs root\n".data(using: .utf8)!); exit(1) }
    let percent = Double(setPercent ?? 100)
    var ok = smc.fanCount > 0
    for id in 0..<smc.fanCount {
        let mx = smc.number("F\(id)Mx") ?? 0
        let target = max(smc.number("F\(id)Mn") ?? 0, (mx * percent / 100).rounded())
        if mx <= 0 || !smc.force(id) || !smc.setTarget(id, target) { ok = false }
    }
    if !ok {
        _ = smc.automatic()  // never leave a fan forced at a target this tool didn't finish setting
        FileHandle.standardError.write("worker-fans: couldn't force \(Int(percent))%; back to automatic\n".data(using: .utf8)!)
        printJSON(status(smc))
        exit(1)
    }
    printJSON(status(smc))
case "auto":
    guard geteuid() == 0 else { FileHandle.standardError.write("worker-fans: auto needs root\n".data(using: .utf8)!); exit(1) }
    let ok = smc.automatic()
    printJSON(status(smc))
    exit(ok ? 0 : 1)
default:
    exit(2)
}
