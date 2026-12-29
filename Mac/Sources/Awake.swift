import Foundation
import os

/// Adrafinil's state, as `adrafinil status --json` prints it. Adrafinil keeps a Mac awake with the lid closed while an agent
/// turn works; Fleet's hooks (`hooks/adrafinil.sh`) acquire and release its holds. The Battery popover's Lid row and
/// the wake nudge read it. A few ms a read with its daemon up.
struct AwakeState: Codable, Equatable, Sendable {
    var isBlocking: Bool
    var helperConnected: Bool
    var lidClosed: Bool
    var paused: Bool
    var cpuTemperatureCelsius: Double?
    var warnings: [String]
    /// How many holds are open: one per working turn, subagent or background command.
    var holds: Int
    /// The thermal cutout, from Adrafinil's config.json; 80 °C, its default, when the file doesn't set it.
    var cutoutCelsius: Double = AwakeState.defaultCutout

    static let defaultCutout = 80.0
    static let cli = "/Applications/Adrafinil.app/Contents/Helpers/adrafinil"
    static let app = URL(fileURLWithPath: "/Applications/Adrafinil.app")
    static let socket = Readers.home.appendingPathComponent("Library/Application Support/Adrafinil/cli.sock").path
    static let config = Readers.home.appendingPathComponent("Library/Application Support/Adrafinil/config.json")

    /// `assertions` is Adrafinil's list of holds. Encoding writes `holds` and `cutoutCelsius` instead, which Adrafinil's
    /// status doesn't print, so a state written out reads back the same.
    private enum CodingKeys: String, CodingKey {
        case isBlocking, helperConnected, lidClosed, paused, cpuTemperatureCelsius, warnings, assertions, holds, cutoutCelsius
    }

    private struct Hold: Decodable {}

    init(isBlocking: Bool, helperConnected: Bool, lidClosed: Bool = false, paused: Bool = false,
         cpuTemperatureCelsius: Double? = nil, warnings: [String] = [], holds: Int, cutoutCelsius: Double = AwakeState.defaultCutout) {
        self.isBlocking = isBlocking
        self.helperConnected = helperConnected
        self.lidClosed = lidClosed
        self.paused = paused
        self.cpuTemperatureCelsius = cpuTemperatureCelsius
        self.warnings = warnings
        self.holds = holds
        self.cutoutCelsius = cutoutCelsius
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isBlocking = try c.decode(Bool.self, forKey: .isBlocking)
        helperConnected = try c.decode(Bool.self, forKey: .helperConnected)
        lidClosed = try c.decodeIfPresent(Bool.self, forKey: .lidClosed) ?? false
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        cpuTemperatureCelsius = try c.decodeIfPresent(Double.self, forKey: .cpuTemperatureCelsius)
        warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
        holds = try c.decodeIfPresent(Int.self, forKey: .holds) ?? c.decodeIfPresent([Hold].self, forKey: .assertions)?.count ?? 0
        cutoutCelsius = try c.decodeIfPresent(Double.self, forKey: .cutoutCelsius) ?? AwakeState.defaultCutout
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(isBlocking, forKey: .isBlocking)
        try c.encode(helperConnected, forKey: .helperConnected)
        try c.encode(lidClosed, forKey: .lidClosed)
        try c.encode(paused, forKey: .paused)
        try c.encode(cpuTemperatureCelsius, forKey: .cpuTemperatureCelsius)
        try c.encode(warnings, forKey: .warnings)
        try c.encode(holds, forKey: .holds)
        try c.encode(cutoutCelsius, forKey: .cutoutCelsius)
    }

    static func parse(_ status: Data, config: Data?) -> AwakeState? {
        guard var s = try? JSONDecoder().decode(AwakeState.self, from: status) else { return nil }
        if let config, let d = try? JSONSerialization.jsonObject(with: config) as? [String: Any],
           let c = d["thermalThresholdCelsius"] as? Double {
            s.cutoutCelsius = c
        }
        return s
    }

    /// Nil where Adrafinil isn't installed or its daemon doesn't answer.
    static func read() async -> AwakeState? {
        guard FileManager.default.isExecutableFile(atPath: cli),
              let data = await withCheckedContinuation({ done in
                  DispatchQueue.global(qos: .utility).async { done.resume(returning: ask(socket)) }
              }) else { return nil }
        return parse(data, config: try? Data(contentsOf: config))
    }

    /// The status over the socket Adrafinil's CLI uses, waiting up to `wait` seconds in all. The CLI hangs up after 2 s,
    /// and on a busy Mac the daemon then dies answering a closed connection (docs/facts.md, 2026-12-29). So a read that
    /// gives up leaves a thread on its connection until the daemon answers or stops, up to `linger` seconds. While one
    /// waits the daemon is still stuck, so it isn't asked again and at most one thread is ever left.
    static func ask(_ path: String, wait: TimeInterval = 20, linger: TimeInterval = 900) -> Data? {
        guard !leftOn.withLock({ $0.contains(path) }) else { return nil }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        limit(fd, SO_SNDTIMEO, wait)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < room else { close(fd); return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        let request = Data(#"{"op":"status"}"#.utf8)
        let framed = withUnsafeBytes(of: UInt32(request.count).bigEndian) { Data($0) } + request
        guard connected == 0, framed.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == framed.count else {
            close(fd)
            return nil
        }
        var answer = Data()
        let end = uptime() + wait
        while let more = receive(fd, until: end) {
            answer.append(more)
            let size = answer.count < 4 ? nil : answer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            if let size, size > 1 << 20 { break }
            if let size, answer.count >= 4 + size {
                close(fd)
                return status(in: answer.dropFirst(4).prefix(size))
            }
            if more.isEmpty {
                close(fd)
                return nil
            }
        }
        leftOn.withLock { _ = $0.insert(path) }
        Thread.detachNewThread {
            let end = uptime() + linger
            while let more = receive(fd, until: end), !more.isEmpty {}
            close(fd)
            leftOn.withLock { _ = $0.remove(path) }
        }
        return nil
    }

    /// The sockets a read that gave up still has a thread on.
    private static let leftOn = OSAllocatedUnfairLock(initialState: Set<String>())

    /// The status an answer carries in base64.
    private static func status(in body: Data) -> Data? {
        guard let body = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let status = body["statusJSON"] as? String else { return nil }
        return Data(base64Encoded: status)
    }

    /// The next bytes, none once the daemon has closed its side, or nil once `end` has passed.
    private static func receive(_ fd: Int32, until end: TimeInterval) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let left = end - uptime()
            guard left > 0 else { return nil }
            limit(fd, SO_RCVTIMEO, left)
            let got = recv(fd, &buffer, buffer.count, 0)
            if got >= 0 { return Data(buffer[0..<got]) }
            if errno == ECONNRESET { return Data() }
            if errno != EINTR && errno != EAGAIN { return nil }
        }
    }

    private static func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func limit(_ fd: Int32, _ option: Int32, _ seconds: TimeInterval) {
        let whole = max(seconds, 0.001)  // zero would wait forever
        var time = timeval(tv_sec: Int(whole), tv_usec: Int32((whole - whole.rounded(.down)) * 1e6))
        setsockopt(fd, SOL_SOCKET, option, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Whether a closed lid keeps this Mac awake while an agent works.
    var ready: Bool { helperConnected && !paused }

    /// The Lid row's text and level (0 plain, 1 amber). Nil state means Adrafinil isn't running. Short enough for two
    /// lines beside the Open Adrafinil button; Adrafinil's own warnings show in full on hover.
    static func detail(_ s: AwakeState?) -> (text: String, level: Int) {
        guard let s else { return ("Adrafinil is off, so a closed lid sleeps this Mac", 1) }
        if !s.helperConnected { return ("Approve Adrafinil's helper: a closed lid still sleeps this Mac", 1) }
        if s.paused { return ("Adrafinil is paused, so a closed lid sleeps this Mac", 1) }
        let temp = s.cpuTemperatureCelsius.map { Int($0.rounded()) }
        let cutout = Int(s.cutoutCelsius)
        if let t = temp, t >= cutout { return ("Thermal cutout: CPU \(t)°C, limit \(cutout)°C", 1) }
        let tail = temp.map { " · CPU \($0)°C, cutout \(cutout)°C" } ?? ""
        if let w = s.warnings.first { return (w, 1) }
        if s.isBlocking { return ("\(s.holds) hold\(s.holds == 1 ? "" : "s") keep\(s.holds == 1 ? "s" : "") it awake closed" + tail, 0) }
        return ("Idle: a closed lid sleeps it until a turn starts" + tail, 0)
    }
}
