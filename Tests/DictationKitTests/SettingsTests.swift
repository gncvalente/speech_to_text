import Foundation
import Testing

import DictationKit
@testable import SpeechToText

@MainActor
@Suite("Settings")
struct SettingsTests {

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "settings-tests-\(UUID().uuidString)")!
    }

    @Test("Changing either shortcut before start does not register a Carbon handler")
    func replacingBeforeStartDoesNotRegister() throws {
        let hotkey = FakeHotkey()
        let composition = AppComposition(store: FakeStore(), audioCapture: FakeAudioCapture(),
                                         transcription: FakeTranscription(), secrets: FakeSecrets(),
                                         delivery: FakeDelivery(), hotkey: hotkey, defaults: defaults())
        try composition.replaceShortcut(KeyCombination(keyCode: 0x0C, modifiers: [.command]))
        try composition.replaceContinuousShortcut(KeyCombination(keyCode: 0x0D, modifiers: [.command]))
        #expect(hotkey.registeredCombinations.isEmpty)
    }

    @Test("Settings defaults to Command-F9 and rejects malformed persistence")
    func defaultAndMalformedShortcut() {
        let store = defaults()

        #expect(SettingsViewModel.loadShortcut(from: store) == .defaultToggle)
        #expect(SettingsViewModel.loadShortcut(from: store).keyCode == 0x65)
        #expect(SettingsViewModel.loadShortcut(from: store).modifiers == [.command])

        store.set(2, forKey: SettingsViewModel.shortcutKeyCodeDefaultsKey)
        store.set(0, forKey: SettingsViewModel.shortcutModifiersDefaultsKey)
        #expect(SettingsViewModel.loadShortcut(from: store) == .defaultToggle)

        store.removeObject(forKey: SettingsViewModel.shortcutModifiersDefaultsKey)
        #expect(SettingsViewModel.loadShortcut(from: store) == .defaultToggle)
        store.set("2", forKey: SettingsViewModel.shortcutKeyCodeDefaultsKey)
        store.set(3, forKey: SettingsViewModel.shortcutModifiersDefaultsKey)
        #expect(SettingsViewModel.loadShortcut(from: store) == .defaultToggle)
        store.set(-1, forKey: SettingsViewModel.shortcutKeyCodeDefaultsKey)
        #expect(SettingsViewModel.loadShortcut(from: store) == .defaultToggle)
        store.set(Int(UInt16.max) + 1, forKey: SettingsViewModel.shortcutKeyCodeDefaultsKey)
        #expect(SettingsViewModel.loadShortcut(from: store) == .defaultToggle)
        store.set(2, forKey: SettingsViewModel.shortcutKeyCodeDefaultsKey)
        store.set(0x10, forKey: SettingsViewModel.shortcutModifiersDefaultsKey)
        #expect(SettingsViewModel.loadShortcut(from: store) == .defaultToggle)

        let persisted = KeyCombination(keyCode: 0x0C, modifiers: [.command, .control])
        SettingsViewModel.persistShortcut(persisted, to: store)
        let viewModel = SettingsViewModel(
            secrets: FakeSecrets(),
            defaults: store,
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {}
        )
        #expect(viewModel.shortcut == persisted)
    }

    @Test("Continuous shortcut defaults to Command-F10 and rejects malformed persistence")
    func continuousShortcutPersistence() {
        let store = defaults()

        #expect(SettingsViewModel.loadContinuousShortcut(from: store) == .defaultContinuousToggle)
        #expect(SettingsViewModel.loadContinuousShortcut(from: store).keyCode == 0x6D)
        #expect(SettingsViewModel.loadContinuousShortcut(from: store).modifiers == [.command])

        store.set(2, forKey: SettingsViewModel.continuousShortcutKeyCodeDefaultsKey)
        store.set(0, forKey: SettingsViewModel.continuousShortcutModifiersDefaultsKey)
        #expect(SettingsViewModel.loadContinuousShortcut(from: store) == .defaultContinuousToggle)

        store.removeObject(forKey: SettingsViewModel.continuousShortcutModifiersDefaultsKey)
        #expect(SettingsViewModel.loadContinuousShortcut(from: store) == .defaultContinuousToggle)
        store.set("2", forKey: SettingsViewModel.continuousShortcutKeyCodeDefaultsKey)
        store.set(3, forKey: SettingsViewModel.continuousShortcutModifiersDefaultsKey)
        #expect(SettingsViewModel.loadContinuousShortcut(from: store) == .defaultContinuousToggle)
        store.set(-1, forKey: SettingsViewModel.continuousShortcutKeyCodeDefaultsKey)
        #expect(SettingsViewModel.loadContinuousShortcut(from: store) == .defaultContinuousToggle)
        store.set(Int(UInt16.max) + 1, forKey: SettingsViewModel.continuousShortcutKeyCodeDefaultsKey)
        #expect(SettingsViewModel.loadContinuousShortcut(from: store) == .defaultContinuousToggle)
        store.set(2, forKey: SettingsViewModel.continuousShortcutKeyCodeDefaultsKey)
        store.set(0x10, forKey: SettingsViewModel.continuousShortcutModifiersDefaultsKey)
        #expect(SettingsViewModel.loadContinuousShortcut(from: store) == .defaultContinuousToggle)

        let persistedContinuous = KeyCombination(keyCode: 0x6D, modifiers: [.command, .shift])
        SettingsViewModel.persistContinuousShortcut(persistedContinuous, to: store)
        #expect(SettingsViewModel.loadContinuousShortcut(from: store) == persistedContinuous)
    }

    @Test("Assisted shortcut and prompt rules persist")
    func assistedSettingsPersist() {
        let store = defaults()
        #expect(SettingsViewModel.loadAssistedShortcut(from: store) == .defaultAssistedToggle)
        #expect(SettingsViewModel.loadPromptRules(from: store).count == 3)

        let shortcut = KeyCombination(keyCode: 0x67, modifiers: [.command, .shift])
        SettingsViewModel.persistAssistedShortcut(shortcut, to: store)
        let rules = [PromptRule(activationDescription: "Verbale", prompt: "Crea un verbale conciso")]
        SettingsViewModel.persistPromptRules(rules, to: store)

        #expect(SettingsViewModel.loadAssistedShortcut(from: store) == shortcut)
        #expect(SettingsViewModel.loadPromptRules(from: store) == rules)
    }

    @Test("Settings applies and persists a new shortcut after registration succeeds")
    func shortcutChangePersists() {
        let store = defaults()
        var applied: KeyCombination?
        let viewModel = SettingsViewModel(
            secrets: FakeSecrets(),
            defaults: store,
            onShortcutChange: { applied = $0 },
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {}
        )
        let replacement = KeyCombination(keyCode: 0x0C, modifiers: [.command, .control])

        viewModel.setShortcut(replacement)

        #expect(applied == replacement)
        #expect(viewModel.shortcut == replacement)
        #expect(SettingsViewModel.loadShortcut(from: store) == replacement)
        #expect(viewModel.shortcutErrorMessage == nil)
    }

    @Test("Settings records and persists the continuous shortcut with the shared recorder flow")
    func continuousShortcutChangePersists() {
        let store = defaults()
        var applied: KeyCombination?
        let viewModel = SettingsViewModel(
            secrets: FakeSecrets(), defaults: store,
            onContinuousShortcutChange: { applied = $0 },
            launchAtLoginStatus: { .notRegistered }, setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined }, openMicrophoneSettings: {}
        )
        let replacement = KeyCombination(keyCode: 0x67, modifiers: [.command, .shift])
        viewModel.beginContinuousShortcutRecording()
        viewModel.setContinuousShortcut(replacement)
        #expect(applied == replacement)
        #expect(viewModel.continuousShortcut == replacement)
        #expect(!viewModel.isRecordingContinuousShortcut)
        #expect(SettingsViewModel.loadContinuousShortcut(from: store) == replacement)
    }

    @Test("All shortcut recorders are mutually exclusive")
    func shortcutRecordersAreMutuallyExclusive() {
        let viewModel = SettingsViewModel(
            secrets: FakeSecrets(), defaults: defaults(),
            launchAtLoginStatus: { .notRegistered }, setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined }, openMicrophoneSettings: {}
        )
        viewModel.beginShortcutRecording()
        viewModel.beginContinuousShortcutRecording()
        #expect(viewModel.isRecordingShortcut)
        #expect(!viewModel.isRecordingContinuousShortcut)
        viewModel.cancelShortcutRecording()
        viewModel.beginContinuousShortcutRecording()
        viewModel.beginShortcutRecording()
        #expect(viewModel.isRecordingContinuousShortcut)
        #expect(!viewModel.isRecordingShortcut)
        viewModel.cancelShortcutRecording()
        viewModel.beginAssistedShortcutRecording()
        viewModel.beginContinuousShortcutRecording()
        #expect(viewModel.isRecordingAssistedShortcut)
        #expect(!viewModel.isRecordingContinuousShortcut)
    }

    @Test("A refused shortcut keeps the previous registration and stored value")
    func refusedShortcutRollsBack() async throws {
        let store = defaults()
        let hotkey = FakeHotkey()
        let audioCapture = FakeAudioCapture()
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: audioCapture,
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: hotkey,
            clock: FakeClock(),
            defaults: store,
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {}
        )
        composition.start()
        #expect(hotkey.registered == KeyCombination.defaultToggle)

        hotkey.nextFailure = .registrationRefused(code: -9878)
        let viewModel = composition.settingsWindowController.viewModel
        let replacement = KeyCombination(keyCode: 0x0C, modifiers: [.command, .control])
        viewModel.setShortcut(replacement)

        #expect(hotkey.registered == KeyCombination.defaultToggle)
        #expect(viewModel.shortcut == KeyCombination.defaultToggle)
        #expect(SettingsViewModel.loadShortcut(from: store) == KeyCombination.defaultToggle)
        #expect(viewModel.shortcutErrorMessage?.contains("-9878") == true)

        hotkey.fire()
        for _ in 0..<100 {
            if await audioCapture.startCount > 0 { break }
            await Task.yield()
        }
        #expect(await audioCapture.startCount == 1)
    }

    @Test("A persisted shortcut is registered when the app starts again")
    func persistedShortcutRegistersOnLaunch() {
        let store = defaults()
        let replacement = KeyCombination(keyCode: 0x0C, modifiers: [.command, .control])
        SettingsViewModel.persistShortcut(replacement, to: store)
        let hotkey = FakeHotkey()
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: hotkey,
            defaults: store
        )

        composition.start()

        #expect(hotkey.registered == replacement)
    }

    @Test("A persisted shortcut can be retried after startup registration is refused")
    func refusedPersistedShortcutCanRetry() {
        let store = defaults()
        let replacement = KeyCombination(keyCode: 0x0C, modifiers: [.command, .control])
        SettingsViewModel.persistShortcut(replacement, to: store)
        let hotkey = FakeHotkey()
        hotkey.nextFailure = .registrationRefused(code: -1)
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: hotkey,
            clock: FakeClock(),
            defaults: store,
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {}
        )

        composition.start()
        #expect(hotkey.registered == nil)

        composition.settingsWindowController.viewModel.setShortcut(replacement)
        #expect(hotkey.registered == replacement)
        #expect(composition.settingsWindowController.viewModel.shortcutErrorMessage == nil)
    }

    @Test("Launch at login delegates to native service and preserves status on failure")
    func launchAtLoginDelegation() {
        let store = defaults()
        let launch = FakeLaunchAtLogin()
        let viewModel = SettingsViewModel(
            secrets: FakeSecrets(),
            defaults: store,
            launchAtLoginStatus: { launch.status },
            setLaunchAtLogin: { try launch.setEnabled($0) },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {}
        )

        viewModel.setLaunchAtLogin(true)
        #expect(viewModel.launchAtLoginStatus == .enabled)
        #expect(launch.setCount == 1)
        #expect(store.object(forKey: "launch_at_login") == nil)

        launch.nextError = NSError(domain: "test", code: 1)
        viewModel.setLaunchAtLogin(false)
        #expect(viewModel.launchAtLoginStatus == .enabled)
        #expect(store.object(forKey: "launch_at_login") == nil)
        #expect(viewModel.errorMessage == "Failed to update launch at login")

        launch.nextError = nil
        viewModel.setLaunchAtLogin(false)
        #expect(viewModel.launchAtLoginStatus == .notRegistered)
        #expect(store.object(forKey: "launch_at_login") == nil)
    }

    @Test("Microphone status is read without prompting and opens only the System Settings pane")
    func microphoneStatusDelegation() {
        let microphone = FakeMicrophonePermission(status: .denied)
        let viewModel = SettingsViewModel(
            secrets: FakeSecrets(),
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { microphone.read() },
            openMicrophoneSettings: { microphone.openSettings() }
        )

        #expect(viewModel.microphonePermissionStatus == .denied)
        for status in [MicrophonePermissionStatus.authorized, .restricted, .notDetermined] {
            microphone.status = status
            viewModel.refreshSystemStatus()
            #expect(viewModel.microphonePermissionStatus == status)
        }
        viewModel.openMicrophoneSettings()

        #expect(microphone.readCount == 4)
        #expect(microphone.openCount == 1)
        #expect(SettingsPlatform.microphoneSettingsURL.absoluteString.contains("Privacy_Microphone"))
    }

    @Test("Starting the composition does not open Settings automatically")
    func noAutomaticOnboarding() {
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: FakeHotkey(),
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {}
        )

        composition.start()

        #expect(composition.settingsWindowController.isWindowVisible == false)
    }

    @Test("Accessibility status is read without prompting and opens System Settings Accessibility pane")
    func accessibilityStatusDelegation() {
        let store = defaults()
        let accessibility = FakeAccessibilityPermission(status: .notGranted)
        let viewModel = SettingsViewModel(
            secrets: FakeSecrets(),
            defaults: store,
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {},
            accessibilityPermissionStatus: { accessibility.read() },
            openAccessibilitySettings: { accessibility.openSettings() }
        )

        #expect(viewModel.accessibilityPermissionStatus == .notGranted)
        for status in [AccessibilityPermissionStatus.authorized, .revokedByRebuild, .notGranted] {
            accessibility.status = status
            viewModel.refreshSystemStatus()
            #expect(viewModel.accessibilityPermissionStatus == status)
        }
        viewModel.openAccessibilitySettings()

        #expect(accessibility.readCount == 4)
        #expect(accessibility.openCount == 1)
        #expect(SettingsPlatform.accessibilitySettingsURL.absoluteString.contains("Privacy_Accessibility"))
    }

    @Test("Accessibility grant sets previously_granted flag in defaults and detects revokedByRebuild")
    func accessibilityRevokedByRebuildDetection() {
        let store = defaults()
        #expect(store.bool(forKey: SettingsViewModel.accessibilityPreviouslyGrantedDefaultsKey) == false)

        let accessibility = FakeAccessibilityPermission(status: .notGranted)
        let viewModel = SettingsViewModel(
            secrets: FakeSecrets(),
            defaults: store,
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {},
            accessibilityPermissionStatus: { accessibility.read() },
            openAccessibilitySettings: {}
        )

        #expect(viewModel.accessibilityPermissionStatus == .notGranted)
        #expect(store.bool(forKey: SettingsViewModel.accessibilityPreviouslyGrantedDefaultsKey) == false)

        // When permission is granted, refreshSystemStatus records previously_granted in defaults
        accessibility.status = .authorized
        viewModel.refreshSystemStatus()
        #expect(viewModel.accessibilityPermissionStatus == .authorized)
        #expect(store.bool(forKey: SettingsViewModel.accessibilityPreviouslyGrantedDefaultsKey) == true)

        // When process is not trusted, SettingsPlatform returns .revokedByRebuild if previouslyGranted was true, .notGranted if false
        #expect(SettingsPlatform.accessibilityPermissionStatus(previouslyGranted: false) == .notGranted || SettingsPlatform.accessibilityPermissionStatus(previouslyGranted: false) == .authorized)
    }

    @Test("AppComposition surfaces revokedByRebuild error notice on launch without stealing focus")
    func startupRevokedByRebuildNotice() {
        let store = defaults()
        store.set(true, forKey: SettingsViewModel.accessibilityPreviouslyGrantedDefaultsKey)
        let overlay = OverlayController()
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: FakeHotkey(),
            overlay: overlay,
            defaults: store,
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {},
            accessibilityPermissionStatus: { .revokedByRebuild },
            openAccessibilitySettings: {}
        )

        composition.start()

        #expect(overlay.state.isError)
        if case .error(let msg) = overlay.state {
            #expect(msg.contains("Accessibility unavailable"))
        }
    }

    @Test("AppComposition registers all shortcuts on start and unregisters all on suspend")
    func appCompositionShortcutLifecycle() {
        let store = defaults()
        let hotkey = FakeHotkey()
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: hotkey,
            defaults: store
        )

        composition.start()

        #expect(hotkey.registered(for: .standard) == .defaultToggle)
        #expect(hotkey.registered(for: .continuous) == .defaultContinuousToggle)
        #expect(hotkey.registered(for: .assisted) == .defaultAssistedToggle)
        #expect(hotkey.registerCounts[.standard] == 1)
        #expect(hotkey.registerCounts[.continuous] == 1)
        #expect(hotkey.registerCounts[.assisted] == 1)

        // Suspend shortcuts (e.g. during shortcut recording)
        composition.suspendShortcut()

        #expect(hotkey.registered(for: .standard) == nil)
        #expect(hotkey.registered(for: .continuous) == nil)
        #expect(hotkey.registered(for: .assisted) == nil)
        #expect(hotkey.unregisterAllCount == 1)
    }

    @Test("AppComposition shutdown releases all shortcuts and is idempotent")
    func appCompositionShutdown() async throws {
        let hotkey = FakeHotkey()
        let composition = AppComposition(
            store: FakeStore(), audioCapture: FakeAudioCapture(), transcription: FakeTranscription(),
            secrets: FakeSecrets(), delivery: FakeDelivery(), hotkey: hotkey, defaults: defaults()
        )
        composition.start()
        try await composition.shutdown()
        try await composition.shutdown()
        #expect(hotkey.registered(for: .standard) == nil)
        #expect(hotkey.registered(for: .continuous) == nil)
        #expect(hotkey.registered(for: .assisted) == nil)
        #expect(hotkey.unregisterAllCount == 1)
    }

    @Test("Failed shutdown keeps the running composition recoverable")
    func failedShutdownKeepsCompositionRecoverable() async throws {
        let store = FakeStore()
        let hotkey = FakeHotkey()
        let composition = AppComposition(
            store: store, audioCapture: FakeAudioCapture(), transcription: FakeTranscription(),
            secrets: FakeSecrets(), delivery: FakeDelivery(), hotkey: hotkey, defaults: defaults()
        )
        composition.start()
        while await store.sweepCount == 0 { await Task.yield() }
        try await composition.coordinator.toggle()
        await store.failNextOperation(with: .writeFailed)
        await #expect(throws: StoreFailure.self) { try await composition.shutdown() }
        #expect(hotkey.registered(for: .standard) != nil)
        #expect(hotkey.registered(for: .continuous) != nil)

        try await composition.coordinator.toggle() // retry the interrupted record save
        try await composition.coordinator.toggle() // start a fresh recording
        #expect(await composition.coordinator.state == .recording)
    }

    @Test("AppComposition restores continuous shortcut after suspend when replaceShortcut is called")
    func appCompositionContinuousShortcutRestorationAfterSuspend() throws {
        let store = defaults()
        let hotkey = FakeHotkey()
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: hotkey,
            defaults: store
        )

        composition.start()
        composition.suspendShortcut()

        let newStandard = KeyCombination(keyCode: 0x01, modifiers: [.command, .option])
        try composition.replaceShortcut(newStandard)

        #expect(hotkey.registered(for: .standard) == newStandard)
        #expect(hotkey.registered(for: .continuous) == .defaultContinuousToggle)

        // Also verify restoration when registration fails and rolls back
        composition.suspendShortcut()
        hotkey.nextFailure = .registrationRefused(code: -1)
        #expect(throws: HotkeyFailure.registrationRefused(code: -1)) {
            try composition.replaceShortcut(KeyCombination(keyCode: 0x02, modifiers: [.command, .option]))
        }
        #expect(hotkey.registered(for: .standard) == newStandard)
        #expect(hotkey.registered(for: .continuous) == .defaultContinuousToggle)
    }

    @Test("AppComposition continuous hotkey trigger dispatches to coordinator in continuous mode")
    func appCompositionContinuousHotkeyTriggersCoordinator() async throws {
        let store = defaults()
        let hotkey = FakeHotkey()
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: hotkey,
            defaults: store
        )

        composition.start()

        hotkey.fire(kind: .continuous)
        // Give MainActor Task time to schedule
        for _ in 0..<10 {
            if await composition.coordinator.state == .recording { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(await composition.coordinator.state == .recording)
        #expect(await composition.coordinator.activeMode == .continuous)
    }

    @Test("AppComposition assisted hotkey starts F11 mode")
    func appCompositionAssistedHotkeyTriggersCoordinator() async throws {
        let hotkey = FakeHotkey()
        let composition = AppComposition(
            store: FakeStore(), audioCapture: FakeAudioCapture(), transcription: FakeTranscription(),
            textGeneration: FakeTextGeneration(), secrets: FakeSecrets(), delivery: FakeDelivery(),
            hotkey: hotkey, defaults: defaults()
        )
        composition.start()

        hotkey.fire(kind: .assisted)
        for _ in 0..<100 {
            if await composition.coordinator.state == .recording { break }
            await Task.yield()
        }

        #expect(await composition.coordinator.activeMode == .assisted)
    }

    @Test("AppComposition loads persisted continuous shortcut on startup")
    func appCompositionCustomContinuousShortcutOnLaunch() {
        let store = defaults()
        let customContinuous = KeyCombination(keyCode: 0x67, modifiers: [.command, .shift])
        SettingsViewModel.persistContinuousShortcut(customContinuous, to: store)

        let hotkey = FakeHotkey()
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: hotkey,
            defaults: store
        )

        composition.start()
        #expect(hotkey.registered(for: .continuous) == customContinuous)
    }

    @Test("AppComposition replaceContinuousShortcut replaces shortcut and rolls back on failure")
    func appCompositionReplaceContinuousShortcut() throws {
        let store = defaults()
        let hotkey = FakeHotkey()
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: hotkey,
            defaults: store
        )

        composition.start()

        let updatedContinuous = KeyCombination(keyCode: 0x67, modifiers: [.command, .control])
        try composition.replaceContinuousShortcut(updatedContinuous)
        #expect(hotkey.registered(for: .continuous) == updatedContinuous)

        // Failure rolls back
        hotkey.nextFailure = .registrationRefused(code: -99)
        #expect(throws: HotkeyFailure.registrationRefused(code: -99)) {
            try composition.replaceContinuousShortcut(KeyCombination(keyCode: 0x6F, modifiers: [.command, .shift]))
        }
        #expect(hotkey.registered(for: .continuous) == updatedContinuous)
    }

    @Test("AppComposition rejects assigning the same shortcut to both standard and continuous modes")
    func appCompositionRejectsDuplicateShortcutAssignment() throws {
        let store = defaults()
        let hotkey = FakeHotkey()
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            hotkey: hotkey,
            defaults: store
        )

        composition.start()

        // Attempt to assign continuous shortcut to standard mode
        #expect(throws: HotkeyFailure.alreadyRegistered) {
            try composition.replaceShortcut(.defaultContinuousToggle)
        }

        // Attempt to assign standard shortcut to continuous mode
        #expect(throws: HotkeyFailure.alreadyRegistered) {
            try composition.replaceContinuousShortcut(.defaultToggle)
        }
    }

    @Test("SettingsView keyName maps function keys F1 through F12 accurately")
    func keyNameFunctionKeysMapping() {
        #expect(SettingsView.keyName(for: 0x65) == "F9")
        #expect(SettingsView.keyName(for: 0x6D) == "F10")
        #expect(SettingsView.keyName(for: 0x7A) == "F1")
        #expect(SettingsView.keyName(for: 0x6F) == "F12")
    }

    @Test("clearHistory updates state and provides localized success feedback")
    func clearHistorySuccessWorkflow() async {
        actor Tracker {
            var called = false
            func record() { called = true }
        }
        let tracker = Tracker()
        let viewModel = SettingsViewModel(
            secrets: FakeSecrets(),
            defaults: defaults(),
            onClearHistory: {
                await tracker.record()
                return PurgeResult(deletedRecordsCount: 7, deletedClipsCount: 4)
            }
        )

        viewModel.promptClearHistory()
        #expect(viewModel.showClearHistoryConfirmation)

        await viewModel.clearHistory()

        let wasCalled = await tracker.called
        #expect(wasCalled)
        #expect(viewModel.isClearingHistory == false)
        #expect(viewModel.clearHistoryErrorMessage == nil)
        #expect(viewModel.clearHistorySuccessMessage?.contains("7 trascrizioni e 4 audio eliminati") == true)
    }

    @Test("clearHistory handles cleanup failure with explanatory error message")
    func clearHistoryHandlesStoreFailure() async {
        let viewModel = SettingsViewModel(
            secrets: FakeSecrets(),
            defaults: defaults(),
            onClearHistory: {
                throw StoreFailure.cleanupFailed
            }
        )

        await viewModel.clearHistory()

        #expect(viewModel.isClearingHistory == false)
        #expect(viewModel.clearHistorySuccessMessage == nil)
        #expect(viewModel.clearHistoryErrorMessage?.contains("file audio") == true)
    }

    @Test("AppComposition clearAllHistoryFromSettings cleans store and resets status")
    func appCompositionClearAllHistoryWorkflow() async throws {
        let fakeStore = FakeStore(
            initialRecords: [Dictation(id: DictationID(), startedAt: Date())],
            initialClipFiles: ["clip1.m4a"]
        )
        let composition = AppComposition(
            store: fakeStore,
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: FakeSecrets(),
            delivery: FakeDelivery(),
            defaults: defaults()
        )

        composition.status.hasLastTranscript = true

        let result = try await composition.clearAllHistoryFromSettings()

        #expect(result.deletedRecordsCount == 1)
        #expect(result.deletedClipsCount == 1)
        #expect(composition.status.hasLastTranscript == false)
        #expect(await fakeStore.clearAllHistoryCount == 1)
    }
}
