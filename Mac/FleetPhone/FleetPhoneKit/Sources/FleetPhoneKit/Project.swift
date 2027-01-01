import Foundation

public struct Project: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var detail: String?
    public var picture: String?
    public var sessions: Int?

    public init(id: String, name: String, detail: String? = nil, picture: String? = nil, sessions: Int? = nil) {
        self.id = id
        self.name = name
        self.detail = detail
        self.picture = picture
        self.sessions = sessions
    }

    private enum CodingKeys: String, CodingKey { case id, name, detail, picture, sessions }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        sessions = (try? c.decodeIfPresent(Int.self, forKey: .sessions)).flatMap { $0 }.flatMap { $0 > 0 ? $0 : nil }
    }

    public var label: String { detail.map { "\(name) · \($0)" } ?? name }
}

extension Project {
    public var initial: String {
        Self.initial(of: name) ?? "?"
    }

    public var tileLetters: String { initial + (detail.flatMap(Self.initial(of:)) ?? "") }

    private static func initial(of words: String) -> String? {
        (words.first { $0.isLetter || $0.isNumber } ?? words.first).map { String($0).uppercased() }
    }

    public static func tileIndex(_ name: String, count: Int) -> Int {
        guard count > 0 else { return 0 }
        var hash: UInt32 = 2_166_136_261
        for byte in name.lowercased().utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return Int(hash % UInt32(count))
    }
}
