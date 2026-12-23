/// The semantic purpose of a global hotkey.
public enum HotkeyKind: CaseIterable, Hashable, Sendable {

    /// Single-shot standard dictation toggle.
    case standard

    /// Continuous dictation toggle.
    case continuous

    /// AI-assisted single dictation toggle.
    case assisted
}

/// A system-wide shortcut that reports when it is pressed.
///
/// The port is main-actor isolated on purpose. Registering a global shortcut
/// and receiving its events both require the main run loop, so main-actor
/// isolation states the real contract instead of promising a thread safety the
/// implementation cannot offer.
///
/// `onToggle` is called once per press. It is deliberately a plain closure
/// rather than a reference to the coordinator: the port must not know what
/// consumes the event.
@MainActor
public protocol HotkeyPort {

    /// Starts listening for `combination` for the given `kind`, calling `onToggle` on every press.
    ///
    /// - Throws: `HotkeyFailure` when the combination cannot be registered.
    ///   A refusal leaves any previously registered combination untouched.
    func register(
        _ combination: KeyCombination,
        kind: HotkeyKind,
        onToggle: @escaping @Sendable () -> Void
    ) throws(HotkeyFailure)

    /// Stops listening for the specified `kind`. Safe to call when nothing is registered.
    func unregister(kind: HotkeyKind)

    /// Stops listening for all registered hotkeys. Safe to call when nothing is registered.
    func unregisterAll()
}

extension HotkeyPort {

    /// Starts listening for `combination`, defaulting to the `.standard` kind.
    public func register(
        _ combination: KeyCombination,
        kind: HotkeyKind = .standard,
        onToggle: @escaping @Sendable () -> Void
    ) throws(HotkeyFailure) {
        try register(combination, kind: kind, onToggle: onToggle)
    }

    /// Stops listening for the specified `kind`, defaulting to `.standard`.
    public func unregister(kind: HotkeyKind = .standard) {
        unregister(kind: kind)
    }

    /// Stops listening for `.standard` hotkey.
    public func unregister() {
        unregister(kind: .standard)
    }
}
