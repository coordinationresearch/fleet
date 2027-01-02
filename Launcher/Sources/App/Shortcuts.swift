import Carbon.HIToolbox

/// The shortcuts that open the launcher, all in one place.
enum Shortcuts {
    typealias Shortcut = (name: String, key: Int, modifiers: Int)

    static let opening: [Shortcut] = {
        // Three keys, and free in macOS and Rectangle. macOS has Cmd+Option+D and Cmd+Option+Space for the Dock and Finder.
        return [("Ctrl+Option+N", kVK_ANSI_N, controlKey | optionKey)]
    }()

    /// For a check, and always in an ad hoc build.
    static let test: Shortcut = ("Ctrl+Option+Cmd+F19", kVK_F19, cmdKey | controlKey | optionKey)
}
