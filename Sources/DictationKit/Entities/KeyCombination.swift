/// A key plus the modifiers held with it — the shape of the toggle shortcut.
///
/// `keyCode` is a hardware virtual key code: the number the keyboard reports
/// for a physical key, independent of the current layout. It is a plain
/// integer here, and the adapter is what gives it meaning to a hotkey API.
public struct KeyCombination: Hashable, Sendable {

    /// The virtual key code of the non-modifier key.
    public let keyCode: UInt16

    /// The modifiers that must be held with it.
    public let modifiers: ModifierKeys

    /// Creates a combination.
    public init(keyCode: UInt16, modifiers: ModifierKeys) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// `⌘F9` — the toggle shortcut registered when nothing has been configured.
    ///
    /// `0x65` is the virtual key code of the `F9` key.
    public static let defaultToggle = KeyCombination(keyCode: 0x65, modifiers: [.command])

    /// `⌘F10` — the continuous long dictation toggle shortcut registered when nothing has been configured.
    ///
    /// `0x6D` is the virtual key code of the `F10` key.
    public static let defaultContinuousToggle = KeyCombination(keyCode: 0x6D, modifiers: [.command])

    /// `⌘F11` — the assisted dictation toggle shortcut.
    ///
    /// `0x67` is the virtual key code of the `F11` key.
    public static let defaultAssistedToggle = KeyCombination(keyCode: 0x67, modifiers: [.command])
}
