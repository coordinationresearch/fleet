public enum InboxPick: Hashable, Sendable {
    case list(ListSort)

    public static let lists = ListSort.allCases.map(Self.list)


    public var label: String {
        switch self {
        case .list(let sort): sort.label
        }
    }

    public var symbol: String {
        switch self {
        case .list(.cleanProjects): "folder"
        case .list(.all): "square.stack.3d.up"
        case .list(.cleanList): "list.bullet"
        }
    }
}
