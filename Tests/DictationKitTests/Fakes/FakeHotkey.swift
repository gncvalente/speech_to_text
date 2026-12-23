import DictationKit

/// A toggle shortcut that never touches the system.
///
/// Presses are delivered by calling ``fire()`` rather than by a person typing,
/// which is what lets the whole shortcut path be exercised in a test run that
/// is offline, unpermitted and silent.
@MainActor
final class FakeHotkey: HotkeyPort {

    /// The combinations currently registered per kind.
    public private(set) var registeredCombinations: [HotkeyKind: KeyCombination] = [:]

    /// The combination currently registered for standard toggle, if any (backwards compatibility).
    public var registered: KeyCombination? {
        registeredCombinations[.standard]
    }

    /// Returns the registered combination for a specific kind.
    public func registered(for kind: HotkeyKind) -> KeyCombination? {
        registeredCombinations[kind]
    }

    /// How many registrations have succeeded per kind.
    public private(set) var registerCounts: [HotkeyKind: Int] = [:]

    /// How many standard registrations have succeeded.
    public var registerCount: Int {
        registerCounts[.standard, default: 0]
    }

    /// How many times shortcuts have been released per kind.
    public private(set) var unregisterCounts: [HotkeyKind: Int] = [:]

    /// How many times standard shortcut has been released.
    public var unregisterCount: Int {
        unregisterCounts[.standard, default: 0]
    }

    /// How many times all shortcuts have been released.
    public private(set) var unregisterAllCount = 0

    /// Set to make the next registration fail, the way the system would when
    /// another application has already claimed the combination.
    var nextFailure: HotkeyFailure?

    private var onToggle: [HotkeyKind: @Sendable () -> Void] = [:]

    func register(
        _ combination: KeyCombination,
        kind: HotkeyKind = .standard,
        onToggle: @escaping @Sendable () -> Void
    ) throws(HotkeyFailure) {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }
        guard registeredCombinations[kind] == nil else { throw .alreadyRegistered }

        registeredCombinations[kind] = combination
        registerCounts[kind, default: 0] += 1
        self.onToggle[kind] = onToggle
    }

    func unregister(kind: HotkeyKind = .standard) {
        registeredCombinations.removeValue(forKey: kind)
        onToggle.removeValue(forKey: kind)
        unregisterCounts[kind, default: 0] += 1
    }

    func unregisterAll() {
        for kind in registeredCombinations.keys {
            unregisterCounts[kind, default: 0] += 1
        }
        registeredCombinations.removeAll()
        onToggle.removeAll()
        unregisterAllCount += 1
    }

    /// Delivers one press of the registered combination for `kind`.
    func fire(kind: HotkeyKind = .standard) {
        onToggle[kind]?()
    }
}
