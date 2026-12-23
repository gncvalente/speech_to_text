import Testing

import DictationKit

/// The shortcut is wired to the coordinator exactly as the application wires
/// it, with the real adapter replaced by a fake. The real adapter is never
/// built here: instantiating it would register a system-wide shortcut and take
/// `⌘⌥D` away from whoever is running the tests.
@MainActor
@Suite("HotkeyPort")
struct HotkeyPortTests {

    /// Wires a fake shortcut to a coordinator the way `AppComposition` does.
    private func wired() throws -> (FakeHotkey, DictationCoordinator) {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture()
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: "gsk_test_api_key")
        let delivery = FakeDelivery()
        let coordinator = DictationCoordinator(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            delivery: delivery,
            clock: FakeClock()
        )
        let hotkey = FakeHotkey()
        try hotkey.register(.defaultToggle) { Task { try? await coordinator.toggle() } }
        return (hotkey, coordinator)
    }

    @Test("Registering records the combination the caller asked for")
    func registeringRecordsTheCombination() throws {
        let (hotkey, _) = try wired()
        #expect(hotkey.registered == .defaultToggle)
        #expect(hotkey.registerCount == 1)
    }

    @Test("Pressing the shortcut starts a dictation")
    func pressingTheShortcutStartsADictation() async throws {
        let (hotkey, coordinator) = try wired()
        var transitions = coordinator.stateUpdates.makeAsyncIterator()

        hotkey.fire()

        #expect(await transitions.next() == .recording)
    }

    @Test("Pressing the shortcut again stops the dictation and transcribes")
    func pressingTheShortcutAgainStopsTheDictation() async throws {
        let (hotkey, coordinator) = try wired()
        var transitions = coordinator.stateUpdates.makeAsyncIterator()

        hotkey.fire()
        #expect(await transitions.next() == .recording)

        hotkey.fire()
        #expect(await transitions.next() == .transcribing)
        #expect(await transitions.next() == .idle)
    }

    @Test("Registering twice is refused and leaves the first registration alone")
    func registeringTwiceIsRefused() throws {
        let (hotkey, _) = try wired()

        #expect(throws: HotkeyFailure.alreadyRegistered) {
            try hotkey.register(KeyCombination(keyCode: 0x0C, modifiers: [.control])) {}
        }
        #expect(hotkey.registered == .defaultToggle)
        #expect(hotkey.registerCount == 1)
    }

    @Test("A released shortcut delivers nothing and can be registered again")
    func releasedShortcutDeliversNothing() async throws {
        let (hotkey, coordinator) = try wired()

        hotkey.unregister()
        hotkey.fire()
        #expect(hotkey.unregisterCount == 1)
        #expect(await coordinator.state == .idle)

        try hotkey.register(.defaultToggle) { Task { try? await coordinator.toggle() } }
        #expect(hotkey.registerCount == 2)
    }

    @Test("A refusal from the system surfaces as a typed failure")
    func refusalSurfacesAsTypedFailure() {
        let hotkey = FakeHotkey()
        hotkey.nextFailure = .registrationRefused(code: -9878)

        #expect(throws: HotkeyFailure.registrationRefused(code: -9878)) {
            try hotkey.register(.defaultToggle) {}
        }
        #expect(hotkey.registered == nil)
    }

    @Test("Registering both standard and continuous shortcuts succeeds and records both")
    func dualRegistrationSucceeds() throws {
        let hotkey = FakeHotkey()
        let standardFired = TestCounter()
        let continuousFired = TestCounter()

        try hotkey.register(.defaultToggle, kind: .standard) { standardFired.count += 1 }
        try hotkey.register(.defaultContinuousToggle, kind: .continuous) { continuousFired.count += 1 }

        #expect(hotkey.registered(for: .standard) == .defaultToggle)
        #expect(hotkey.registered(for: .continuous) == .defaultContinuousToggle)
        #expect(hotkey.registerCount == 1)
        #expect(hotkey.registerCounts[.continuous] == 1)

        hotkey.fire(kind: .standard)
        #expect(standardFired.count == 1)
        #expect(continuousFired.count == 0)

        hotkey.fire(kind: .continuous)
        #expect(standardFired.count == 1)
        #expect(continuousFired.count == 1)
    }

    @Test("Unregistering one kind leaves the other kind intact and firing")
    func unregisterOneKindLeavesOtherIntact() throws {
        let hotkey = FakeHotkey()
        let standardFired = TestCounter()
        let continuousFired = TestCounter()

        try hotkey.register(.defaultToggle, kind: .standard) { standardFired.count += 1 }
        try hotkey.register(.defaultContinuousToggle, kind: .continuous) { continuousFired.count += 1 }

        hotkey.unregister(kind: .standard)
        #expect(hotkey.registered(for: .standard) == nil)
        #expect(hotkey.registered(for: .continuous) == .defaultContinuousToggle)

        hotkey.fire(kind: .standard)
        #expect(standardFired.count == 0)

        hotkey.fire(kind: .continuous)
        #expect(continuousFired.count == 1)

        // Can re-register standard without affecting continuous
        try hotkey.register(.defaultToggle, kind: .standard) { standardFired.count += 1 }
        #expect(hotkey.registered(for: .standard) == .defaultToggle)
        #expect(hotkey.registered(for: .continuous) == .defaultContinuousToggle)
    }

    @Test("unregisterAll removes both standard and continuous registrations")
    func unregisterAllRemovesBoth() throws {
        let hotkey = FakeHotkey()
        let standardFired = TestCounter()
        let continuousFired = TestCounter()

        try hotkey.register(.defaultToggle, kind: .standard) { standardFired.count += 1 }
        try hotkey.register(.defaultContinuousToggle, kind: .continuous) { continuousFired.count += 1 }

        hotkey.unregisterAll()
        #expect(hotkey.registered(for: .standard) == nil)
        #expect(hotkey.registered(for: .continuous) == nil)
        #expect(hotkey.unregisterAllCount == 1)

        hotkey.fire(kind: .standard)
        hotkey.fire(kind: .continuous)
        #expect(standardFired.count == 0)
        #expect(continuousFired.count == 0)
    }

    @Test("Registering duplicate kind throws alreadyRegistered for both standard and continuous")
    func duplicateKindThrowsAlreadyRegistered() throws {
        let hotkey = FakeHotkey()
        try hotkey.register(.defaultToggle, kind: .standard) {}
        try hotkey.register(.defaultContinuousToggle, kind: .continuous) {}

        #expect(throws: HotkeyFailure.alreadyRegistered) {
            try hotkey.register(KeyCombination(keyCode: 0x01, modifiers: [.command]), kind: .standard) {}
        }
        #expect(throws: HotkeyFailure.alreadyRegistered) {
            try hotkey.register(KeyCombination(keyCode: 0x02, modifiers: [.command]), kind: .continuous) {}
        }
    }
}

private final class TestCounter: @unchecked Sendable {
    var count = 0
}
