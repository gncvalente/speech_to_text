import Carbon.HIToolbox
import DictationKit
import OSLog

/// Registers the toggle shortcut with the Carbon Event Manager.
///
/// `RegisterEventHotKey` asks the system to report one exact key combination.
/// It is not an event monitor and not an event tap: it observes nothing else
/// the user types, and it therefore needs no Accessibility permission. That is
/// the whole reason it is used here — it keeps the dictation loop working on a
/// machine where this app has been granted nothing at all.
///
/// Main-actor isolated because both registration and delivery require the main
/// run loop.
@MainActor
public final class CarbonHotkey: HotkeyPort {

    private static let log = Logger(subsystem: AdapterLog.subsystem, category: "hotkey")

    /// Four-character code `STTD`, identifying this application's hotkeys.
    nonisolated static let signature: OSType = 0x5354_5444

    private var hotkeys: [HotkeyKind: EventHotKeyRef] = [:]
    private var handler: EventHandlerRef?
    private var handlerContext: UnsafeMutableRawPointer?
    var onToggle: [HotkeyKind: (@Sendable () -> Void)] = [:]

    /// Creates an adapter that has registered nothing yet.
    public init() {}

    public func register(
        _ combination: KeyCombination,
        kind: HotkeyKind = .standard,
        onToggle: @escaping @Sendable () -> Void
    ) throws(HotkeyFailure) {
        guard hotkeys[kind] == nil else { throw .alreadyRegistered }

        try installHandlerIfNeeded()

        var registered: EventHotKeyRef?
        let identifier = EventHotKeyID(signature: Self.signature, id: kind.identifier)
        let status = RegisterEventHotKey(
            UInt32(combination.keyCode),
            combination.modifiers.carbonFlags,
            identifier,
            GetEventDispatcherTarget(),
            0,
            &registered
        )

        guard status == noErr, let registered else {
            Self.log.error("\(String(describing: kind), privacy: .public) shortcut refused by the system, status \(status, privacy: .public)")
            if hotkeys.isEmpty { removeHandlerIfPossible() }
            throw .registrationRefused(code: status)
        }

        hotkeys[kind] = registered
        self.onToggle[kind] = onToggle
        Self.log.info("\(String(describing: kind), privacy: .public) shortcut registered")
    }

    public func unregister(kind: HotkeyKind = .standard) {
        let wasRegistered = hotkeys[kind] != nil
        if let ref = hotkeys.removeValue(forKey: kind) {
            UnregisterEventHotKey(ref)
        }
        onToggle.removeValue(forKey: kind)

        if hotkeys.isEmpty { removeHandlerIfPossible() }

        if wasRegistered {
            Self.log.info("\(String(describing: kind), privacy: .public) shortcut released")
        }
    }

    public func unregister() {
        unregister(kind: .standard)
    }

    public func unregisterAll() {
        let wasRegistered = !hotkeys.isEmpty || handler != nil
        for (_, ref) in hotkeys {
            UnregisterEventHotKey(ref)
        }
        hotkeys.removeAll()
        onToggle.removeAll()

        removeHandlerIfPossible()

        if wasRegistered {
            Self.log.info("All shortcuts released")
        }
    }

    /// Installs the single event handler this adapter needs, once.
    ///
    /// Only `kEventHotKeyPressed` is requested. Asking for the released event
    /// as well would deliver two callbacks per press, which reads downstream as
    /// a start immediately followed by a stop.
    private func installHandlerIfNeeded() throws(HotkeyFailure) {
        guard handler == nil else { return }

        var specification = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        var installed: EventHandlerRef?
        let context = Unmanaged.passRetained(self).toOpaque()
        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            carbonHotkeyHandler,
            1,
            &specification,
            context,
            &installed
        )

        guard status == noErr, let installed else {
            Unmanaged<CarbonHotkey>.fromOpaque(context).release()
            Self.log.error("Hotkey event handler refused, status \(status, privacy: .public)")
            throw .registrationRefused(code: status)
        }

        handler = installed
        handlerContext = context
    }

    private func releaseHandlerContext() {
        guard let handlerContext else { return }
        self.handlerContext = nil
        Unmanaged<CarbonHotkey>.fromOpaque(handlerContext).release()
    }

    private func removeHandlerIfPossible() {
        guard let handler else { return }
        let status = RemoveEventHandler(handler)
        guard status == noErr else {
            Self.log.error("Hotkey event handler removal failed, status \(status, privacy: .public)")
            return
        }
        self.handler = nil
        releaseHandlerContext()
    }

    /// Called from the Carbon dispatcher on every press of the registered key.
    ///
    /// Deliberately trivial: the shortcut has a 300 ms budget from key press to
    /// a dictation being under way, and every millisecond spent here is taken
    /// out of it.
    func handleHotkeyPressed(id: UInt32) -> OSStatus {
        guard let kind = HotkeyKind(identifier: id), let closure = onToggle[kind] else {
            return OSStatus(eventNotHandledErr)
        }
        Self.log.debug("\(String(describing: kind), privacy: .public) shortcut pressed")
        closure()
        return noErr
    }
}

private extension HotkeyKind {
    var identifier: UInt32 {
        switch self {
        case .standard: return 1
        case .continuous: return 2
        case .assisted: return 3
        }
    }

    init?(identifier: UInt32) {
        switch identifier {
        case 1: self = .standard
        case 2: self = .continuous
        case 3: self = .assisted
        default: return nil
        }
    }
}

/// The C callback Carbon invokes. It cannot capture context, so the adapter
/// travels through `userData` as a retained pointer released when the final
/// Carbon handler is removed.
///
/// The Carbon event dispatcher runs on the main thread, which is what makes
/// `assumeIsolated` correct here rather than a promise the code cannot keep.
///
/// The pointer crosses into the isolated body as its numeric address: a raw
/// pointer is not `Sendable`, and carrying the address rather than silencing
/// the compiler keeps the crossing visible.
private let carbonHotkeyHandler: EventHandlerUPP = { _, event, userData in
    guard let userData else { return OSStatus(eventNotHandledErr) }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == CarbonHotkey.signature else {
        return OSStatus(eventNotHandledErr)
    }

    let hotkeyIDValue = hotKeyID.id
    let address = UInt(bitPattern: userData)
    return MainActor.assumeIsolated {
        guard let adapter = UnsafeMutableRawPointer(bitPattern: address) else {
            return OSStatus(eventNotHandledErr)
        }
        return Unmanaged<CarbonHotkey>.fromOpaque(adapter)
            .takeUnretainedValue()
            .handleHotkeyPressed(id: hotkeyIDValue)
    }
}

extension ModifierKeys {

    /// This set expressed as the bit flags the Carbon Event Manager expects.
    ///
    /// The translation lives here, in the adapter, so the core never has to
    /// know that a Carbon constant exists. Internal rather than private: it
    /// is pure, side-effect-free logic with no dependency on the live Carbon
    /// runtime, so `DictationKitTests` reaches it through `@testable import
    /// DictationAdapters` instead of exercising real hotkey registration.
    var carbonFlags: UInt32 {
        var flags: UInt32 = 0
        if contains(.command) { flags |= UInt32(cmdKey) }
        if contains(.option) { flags |= UInt32(optionKey) }
        if contains(.shift) { flags |= UInt32(shiftKey) }
        if contains(.control) { flags |= UInt32(controlKey) }
        return flags
    }
}
