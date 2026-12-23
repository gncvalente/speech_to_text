/// Why a toggle shortcut could not be registered.
///
/// The core decides nothing about how this reads to a person: the shell turns
/// a case into a sentence. `code` is the raw status the underlying hotkey API
/// returned, carried for diagnosis only.
public enum HotkeyFailure: Error, Hashable, Sendable {

    /// A combination is already registered and was not released first.
    case alreadyRegistered

    /// The system refused the combination — most often because another
    /// application or the system itself has already claimed it.
    case registrationRefused(code: Int32)
}
