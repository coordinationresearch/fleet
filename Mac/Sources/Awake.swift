import Foundation

/// Adrafinil's state from `adrafinil status --json`. Adrafinil keeps a Mac awake with the lid closed while an agent
/// turn works; Fleet's hooks (`hooks/adrafinil.sh`) acquire and release its holds. The Battery popover's Lid row and
/// the wake nudge read it. About 30 ms a read with its daemon up.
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
              let data = await Readers.run(cli, ["status", "--json"], timeout: 5) else { return nil }
        return parse(data, config: try? Data(contentsOf: config))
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
