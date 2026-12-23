import ApplicationServices
import AppKit
import Carbon
import Foundation
import OSLog
import DictationKit

public struct PasteboardSnapshot: Sendable {
    public struct Item: Sendable {
        public struct Entry: Sendable {
            public let type: NSPasteboard.PasteboardType
            public let data: Data
            public init(type: NSPasteboard.PasteboardType, data: Data) { self.type = type; self.data = data }
        }
        public let entries: [Entry]
        public init(entries: [Entry]) { self.entries = entries }
    }
    public let items: [Item]
    public let changeCount: Int
    public init(items: [Item], changeCount: Int) { self.items = items; self.changeCount = changeCount }
}

/// Sends one native Command-V to the captured foreground application.
/// Accessibility metadata is advisory: web editors and terminals need not expose
/// a writable AXValue, a subrole, or even a focused AX element to handle paste.
public final class AXDelivery: DeliveryPort, Sendable {
    public static let maximumSnapshotItems = 8
    public static let maximumSnapshotTypes = 32
    public static let maximumSnapshotBytes = 8 * 1_024 * 1_024
    public static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let log = Logger(subsystem: AdapterLog.subsystem, category: "delivery")

    @MainActor public let pasteboard: NSPasteboard
    @MainActor public private(set) var lastTranscript: Transcript?
    @MainActor public private(set) var lastFailure: String?
    private let restoreDelay: Duration
    @MainActor private var isDelivering = false
    @MainActor private let restoration = RestorationState()
    private let isAccessibilityTrusted: @MainActor @Sendable () -> Bool
    private let canPostEvents: @MainActor @Sendable () -> Bool
    private let targetValidator: @MainActor @Sendable (Any) -> Bool
    private let pastePoster: @MainActor @Sendable () -> Bool
    private let waitUntilKeyboardReady: @MainActor @Sendable () async -> Bool

    @MainActor
    private final class RestorationState {
        var task: Task<Void, Never>?
        var snapshot: PasteboardSnapshot?
        var stagedChangeCount: Int?
        var token = UUID()
    }

    @MainActor
    public init(
        pasteboard: NSPasteboard = .general,
        restoreDelay: Duration = .milliseconds(500),
        isAccessibilityTrusted: @escaping @MainActor @Sendable () -> Bool = { AXIsProcessTrusted() },
        canPostEvents: @escaping @MainActor @Sendable () -> Bool = { CGPreflightPostEventAccess() },
        targetValidator: (@MainActor @Sendable (Any) -> Bool)? = nil,
        pastePoster: (@MainActor @Sendable () -> Bool)? = nil,
        waitUntilKeyboardReady: (@MainActor @Sendable () async -> Bool)? = nil
    ) {
        self.pasteboard = pasteboard
        self.restoreDelay = restoreDelay
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.canPostEvents = canPostEvents
        self.targetValidator = targetValidator ?? Self.isCurrentApplication
        self.pastePoster = pastePoster ?? Self.postPaste
        self.waitUntilKeyboardReady = waitUntilKeyboardReady ?? Self.waitForModifierRelease
    }

    @MainActor
    public static func captureCurrentFocusedTarget() -> InsertionTarget? {
        // NSWorkspace works even when an Electron app has no AX tree, and while
        // the user is granting Accessibility. Recheck authorization at delivery.
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return InsertionTarget(payload: { @MainActor in app })
    }

    @MainActor
    private static func isCurrentApplication(_ raw: Any) -> Bool {
        guard let app = raw as? NSRunningApplication, !app.isTerminated,
              NSWorkspace.shared.frontmostApplication == app,
              !IsSecureEventInputEnabled() else { return false }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)
        var elementRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &elementRef) == .success,
              let elementRef, CFGetTypeID(elementRef) == AXUIElementGetTypeID() else {
            return true // Missing AX metadata does not mean native paste is unsupported.
        }
        let element = elementRef as! AXUIElement
        var subrole: CFTypeRef?
        var enabled: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        _ = AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabled)
        return allowsPaste(subrole: subrole as? String, enabled: enabled as? Bool)
    }

    // Intentionally no role allowlist, AXValue settable requirement, or comparison
    // with a stale element captured before a web editor rebuilt its AX tree.
    static func allowsPaste(subrole: String?, enabled: Bool?) -> Bool {
        subrole != kAXSecureTextFieldSubrole && enabled != false
    }

    @MainActor
    private static func waitForModifierRelease() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        // Session flags include our synthetic Command-V; wait only for physical keys.
        while !CGEventSource.flagsState(.hidSystemState).intersection(modifiers).isEmpty {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return false }
        }
        return !Task.isCancelled
    }

    @MainActor
    public static func captureSnapshot(from pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        let changeCount = pasteboard.changeCount
        let source = pasteboard.pasteboardItems ?? []
        guard source.count <= maximumSnapshotItems else { return nil }
        var typeCount = 0
        var byteCount = 0
        var items: [PasteboardSnapshot.Item] = []
        for sourceItem in source {
            var entries: [PasteboardSnapshot.Item.Entry] = []
            for type in sourceItem.types {
                typeCount += 1
                guard typeCount <= maximumSnapshotTypes, let data = sourceItem.data(forType: type) else { return nil }
                byteCount += data.count
                guard byteCount <= maximumSnapshotBytes else { return nil }
                entries.append(.init(type: type, data: data))
            }
            items.append(.init(entries: entries))
        }
        guard pasteboard.changeCount == changeCount else { return nil }
        return PasteboardSnapshot(items: items, changeCount: changeCount)
    }

    @MainActor
    public static func restore(snapshot: PasteboardSnapshot, to pasteboard: NSPasteboard) {
        let items = snapshot.items.compactMap { item -> NSPasteboardItem? in
            guard !item.entries.isEmpty else { return nil }
            let restored = NSPasteboardItem()
            for entry in item.entries { restored.setData(entry.data, forType: entry.type) }
            return restored
        }
        pasteboard.clearContents()
        if !items.isEmpty { _ = pasteboard.writeObjects(items) }
    }

    @MainActor
    private func snapshotForDelivery() -> PasteboardSnapshot? {
        restoration.task?.cancel()
        restoration.task = nil
        defer {
            restoration.snapshot = nil
            restoration.stagedChangeCount = nil
        }
        if let snapshot = restoration.snapshot,
           restoration.stagedChangeCount == pasteboard.changeCount {
            return PasteboardSnapshot(items: snapshot.items, changeCount: pasteboard.changeCount)
        }
        return Self.captureSnapshot(from: pasteboard)
    }

    @MainActor
    private func scheduleRestoration(_ snapshot: PasteboardSnapshot, stagedChangeCount: Int) {
        restoration.task?.cancel()
        let token = UUID()
        restoration.token = token
        restoration.snapshot = snapshot
        restoration.stagedChangeCount = stagedChangeCount
        restoration.task = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: restoreDelay) } catch { return }
            guard restoration.token == token,
                  restoration.stagedChangeCount == stagedChangeCount,
                  pasteboard.changeCount == stagedChangeCount else {
                return
            }
            Self.restore(snapshot: snapshot, to: pasteboard)
            restoration.snapshot = nil
            restoration.stagedChangeCount = nil
            restoration.task = nil
        }
    }

    /// Explicit recovery is available even when automatic paste could not start.
    @MainActor
    @discardableResult
    public func copyLastTranscript() -> Bool {
        guard let lastTranscript else { return false }
        let item = NSPasteboardItem()
        guard item.setString(lastTranscript.text, forType: .string) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    /// Pastes the last transcript at the currently focused insertion point
    /// while preserving the clipboard contents.
    @MainActor
    public func pasteLastTranscript(target: InsertionTarget? = nil) async -> DeliveryOutcome {
        guard let lastTranscript else { return .notPasted }
        return await deliver(lastTranscript, target: target ?? Self.captureCurrentFocusedTarget())
    }

    @MainActor
    private func failed(_ reason: String, transcript: Transcript) -> DeliveryOutcome {
        lastFailure = reason
        Self.log.notice("dictation=\(transcript.id.stringValue, privacy: .public) paste-not-sent reason=\(reason, privacy: .public)")
        AdapterMetrics.fallback(id: transcript.id)
        return .notPasted
    }

    @discardableResult
    public func deliver(_ transcript: Transcript, target: InsertionTarget? = nil) async -> DeliveryOutcome {
        await deliverOnMainActor(transcript, target: target)
    }

    @MainActor
    private func deliverOnMainActor(_ transcript: Transcript, target: InsertionTarget?) async -> DeliveryOutcome {
        lastTranscript = transcript
        lastFailure = nil
        defer { AdapterMetrics.mark(.delivery, id: transcript.id) }
        guard !isDelivering else { return failed("delivery-busy", transcript: transcript) }
        isDelivering = true
        defer { isDelivering = false }
        // Keep consecutive native pastes from replacing the clipboard while
        // the previous recipient is still reading it.
        if let pendingRestoration = restoration.task {
            await pendingRestoration.value
        }
        guard !Task.isCancelled else { return failed("cancelled", transcript: transcript) }
        guard isAccessibilityTrusted() else { return failed("accessibility-denied", transcript: transcript) }
        guard canPostEvents() else { return failed("event-posting-denied", transcript: transcript) }
        guard let raw = target?.payload?() else { return failed("no-target-application", transcript: transcript) }
        guard targetValidator(raw) else { return failed("target-changed-or-protected", transcript: transcript) }
        guard await waitUntilKeyboardReady(), !Task.isCancelled else {
            return failed("keyboard-busy-or-cancelled", transcript: transcript)
        }
        // A user may switch applications or revoke permission while releasing the shortcut.
        guard isAccessibilityTrusted(), canPostEvents(), targetValidator(raw) else {
            return failed("target-or-permission-changed", transcript: transcript)
        }
        guard let snapshot = snapshotForDelivery() else {
            return failed("clipboard-cannot-be-preserved", transcript: transcript)
        }
        let item = NSPasteboardItem()
        guard item.setString(transcript.text, forType: .string) else {
            return failed("clipboard-encoding-failed", transcript: transcript)
        }
        guard pasteboard.changeCount == snapshot.changeCount else {
            return failed("clipboard-changed", transcript: transcript)
        }
        pasteboard.clearContents()
        let clearedChangeCount = pasteboard.changeCount
        guard pasteboard.writeObjects([item]) else {
            if pasteboard.changeCount == clearedChangeCount { Self.restore(snapshot: snapshot, to: pasteboard) }
            return failed("clipboard-write-failed", transcript: transcript)
        }
        let stagedChangeCount = pasteboard.changeCount
        guard !Task.isCancelled, targetValidator(raw), pastePoster() else {
            if pasteboard.changeCount == stagedChangeCount { Self.restore(snapshot: snapshot, to: pasteboard) }
            return failed("paste-not-posted", transcript: transcript)
        }
        // ponytail: timed restore has no paste acknowledgment; increase the delay
        // if a target reads the clipboard slower than the current safety margin.
        scheduleRestoration(snapshot, stagedChangeCount: stagedChangeCount)
        Self.log.info("dictation=\(transcript.id.stringValue, privacy: .public) paste-requested clipboard=temporary")
        return .pasteRequested
    }

    @MainActor
    private static func postPaste() -> Bool {
        guard CGPreflightPostEventAccess(),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return false }
        down.flags = .maskCommand
        up.flags = [] // Do not leave synthetic Command latched in the session state.
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }
}
