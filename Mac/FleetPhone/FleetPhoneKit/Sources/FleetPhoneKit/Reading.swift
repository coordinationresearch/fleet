import Foundation

public enum Tone: Equatable, Sendable {
    case good, bad, neutral
}

enum Stamp {
    static func read<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Date? {
        if let s = try? c.decodeIfPresent(Double.self, forKey: key) {
            return abs(s) < 1e11 ? Date(timeIntervalSince1970: s) : nil
        }
        guard let text = try? c.decodeIfPresent(String.self, forKey: key) else { return nil }
        return parse(text)
    }

    static func parse(_ text: String) -> Date? {
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            let f = ISO8601DateFormatter()
            f.formatOptions = options
            if let d = f.date(from: text) { return d }
        }
        return nil
    }
}

extension Int {
    init(held x: Double) { self = x.isNaN ? 0 : Int(Swift.min(Swift.max(x, -1e15), 1e15)) }
}

struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}
