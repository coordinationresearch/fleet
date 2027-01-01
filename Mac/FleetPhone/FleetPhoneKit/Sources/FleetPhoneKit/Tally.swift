import Foundation

public struct Tally: Equatable, Sendable {
    public var waiting: Int
    public var answered: Int
    public var held: Int

    public init(waiting: Int, answered: Int, held: Int) {
        self.waiting = waiting
        self.answered = answered
        self.held = held
    }

    public init(_ status: Status, now: Date? = nil, calendar: Calendar = .current) {
        let start = Tally.tonight(at: now ?? status.at ?? Date(), calendar: calendar)
        let tonight: [Entry] = status.log.filter { entry in
            guard (entry.kind ?? "question") == "question" else { return false }
            guard let at = entry.at else { return true }
            return at >= start
        }
        let heldHere: [Question] = status.waiting.filter { $0.outbox == "held" }
        let heldIds: [String?] = heldHere.map { Optional($0.id) }
        let heldLogged: [String?] = tonight.filter { $0.decision == "held" }.map { $0.id }
        let answeredLogged: [String?] = tonight.filter { $0.decision == "answered" }.map { $0.id }

        waiting = status.waiting.count - heldHere.count
        answered = Tally.distinct(answeredLogged)
        held = Tally.distinct(heldIds + heldLogged)
    }

    public var total: Int { waiting + answered + held }

    public var answeredShare: Double { total == 0 ? 0 : Double(answered) / Double(total) }

    public static func tonight(at date: Date, calendar: Calendar = .current) -> Date {
        let six = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: date) ?? date
        return six <= date ? six : calendar.date(byAdding: .day, value: -1, to: six) ?? six
    }

    private static func distinct(_ ids: [String?]) -> Int {
        Set(ids.compactMap { $0 }).count + ids.filter { $0 == nil }.count
    }
}
