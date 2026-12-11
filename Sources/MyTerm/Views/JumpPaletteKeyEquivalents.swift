import AppKit
import MyTermCore

/// Which menu shortcuts still work while the jump palette has the keyboard.
///
/// The palette looks modal, but the menu bar is not: without this ⌘W would close the pane under
/// it, ⌃Tab would switch its tab and ⌘F would focus a field nobody can see. Every chord the app
/// reserves is swallowed, whatever its modifiers, except what the palette itself uses, what
/// editing a line of text needs, and what belongs to the app or system. Any other ⌘ chord is
/// swallowed too, and plain typing and unreserved Control keys such as ⌃A and ⌃E pass.
enum JumpPaletteKeyEquivalents {
    enum Decision: Equatable {
        /// Not the palette's business: let AppKit and the menu bar carry on.
        case allow
        /// Eat the key so it reaches neither the menu bar nor the pane underneath.
        case swallow
    }

    /// `characters` is the event's `charactersIgnoringModifiers`. `reserved` is every chord the
    /// app's menus bind, so a shortcut added later is covered without touching this file.
    static func decision(
        characters: String?,
        modifiers: NSEvent.ModifierFlags,
        reserved: [KeyChord] = MyTermCommandShortcuts.allReserved
    ) -> Decision {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let hasCommand = flags.contains(.command)
        guard let key = characters?.lowercased(), key.unicodeScalars.count == 1 else {
            return hasCommand ? .swallow : .allow
        }

        let others = flags.subtracting(.command)
        if hasCommand, isAllowedWithCommand(key: key, others: others) { return .allow }

        var chordModifiers: KeyChordModifiers = []
        if hasCommand { chordModifiers.insert(.command) }
        if flags.contains(.shift) { chordModifiers.insert(.shift) }
        if flags.contains(.option) { chordModifiers.insert(.option) }
        if flags.contains(.control) { chordModifiers.insert(.control) }
        let isReserved = reserved.contains {
            String($0.key).lowercased() == key && $0.modifiers == chordModifiers
        }
        return isReserved || hasCommand ? .swallow : .allow
    }

    private static func isAllowedWithCommand(key: String, others: NSEvent.ModifierFlags) -> Bool {
        if others.isEmpty {
            return paletteKeys.union(applicationKeys).union(editingKeys).union(lineEditingKeys).union(digits)
                .contains(key)
        }
        // Redo, and selecting by line with ⇧⌘←/→: the same editing keys with Shift held.
        return others == .shift && (key == "z" || lineEditingKeys.contains(key))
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
