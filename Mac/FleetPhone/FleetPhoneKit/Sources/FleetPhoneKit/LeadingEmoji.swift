extension String {
    public var leadingEmoji: Character? {
        guard let first, let scalar = first.unicodeScalars.first else { return nil }
        let chosen = first.unicodeScalars.first { $0 == "\u{FE0E}" || $0 == "\u{FE0F}" }
        return scalar.properties.isEmoji && chosen.map({ $0 == "\u{FE0F}" }) ?? scalar.properties.isEmojiPresentation ? first : nil
    }
}
