import AppKit

/// Which command-key shortcuts still work while the jump palette has the keyboard.
///
/// The palette looks modal, but the menu bar is not: without this ⌘W would close the pane under
/// it and ⌘F would focus a field nobody can see. Everything with ⌘ is swallowed except what the
/// palette itself uses, what editing a line of text needs, and what belongs to the app or system.
enum JumpPaletteKeyEquivalents {
    enum Decision: Equatable {
        /// Not the palette's business: let AppKit and the menu bar carry on.
        case allow
        /// Eat the key so it reaches neither the menu bar nor the pane underneath.
        case swallow
    }

    /// `characters` is the event's `charactersIgnoringModifiers`.
    static func decision(characters: String?, modifiers: NSEvent.ModifierFlags) -> Decision {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        guard flags.contains(.command) else { return .allow }
        guard let key = characters?.lowercased(), key.unicodeScalars.count == 1 else { return .swallow }

        let others = flags.subtracting(.command)
        if others.isEmpty {
            let allowed = paletteKeys.union(applicationKeys).union(editingKeys).union(lineEditingKeys).union(digits)
            return allowed.contains(key) ? .allow : .swallow
        }
        // Redo, and selecting by line with ⇧⌘←/→: the same editing keys with Shift held.
        if others == .shift, key == "z" || lineEditingKeys.contains(key) { return .allow }
        return .swallow
    }

    /// ⌘K and ⌘P toggle the palette, which is how a person closes it from the keyboard.
    private static let paletteKeys: Set<String> = ["k", "p"]
    /// ⌘Q quit, ⌘H hide, ⌘M minimise, ⌘, settings, ⌘` next window.
    private static let applicationKeys: Set<String> = ["q", "h", "m", ",", "`"]
    /// Select all, copy, paste, cut, undo.
    private static let editingKeys: Set<String> = ["a", "c", "v", "x", "z"]
    /// ⌘← ⌘→ ⌘↑ ⌘↓ ⌘⌫ ⌘⌦ move or delete by line in a text field. None of them is a menu item.
    private static let lineEditingKeys: Set<String> = ["\u{F700}", "\u{F701}", "\u{F702}", "\u{F703}", "\u{7F}", "\u{F728}"]
    /// ⌘1 … ⌘9 pick the numbered row.
    private static let digits: Set<String> = Set((1...9).map(String.init))
}
