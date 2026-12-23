/// The modifier keys held down as part of a key combination.
///
/// Deliberately platform-neutral: this is a set of names, not a set of bit
/// flags belonging to any framework. Translating it into the representation a
/// particular hotkey API expects is the adapter's job.
public struct ModifierKeys: OptionSet, Hashable, Sendable {

    /// The raw bits of this set. Meaningful only within this type.
    public let rawValue: UInt8

    /// Creates a set from its raw bits.
    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// The Command key.
    public static let command = ModifierKeys(rawValue: 1 << 0)

    /// The Option (Alt) key.
    public static let option = ModifierKeys(rawValue: 1 << 1)

    /// The Shift key.
    public static let shift = ModifierKeys(rawValue: 1 << 2)

    /// The Control key.
    public static let control = ModifierKeys(rawValue: 1 << 3)
}
