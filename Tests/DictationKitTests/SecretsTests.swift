import AppKit
import Foundation
import Testing

import DictationAdapters
import DictationKit
@testable import SpeechToText

@Suite("Secrets")
struct SecretsTests {

    @MainActor
    private func settingsViewModel(for secrets: FakeSecrets) -> SettingsViewModel {
        SettingsViewModel(
            secrets: secrets,
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {}
        )
    }

    // MARK: - FakeSecrets & SecretsPort Protocol Tests

    @Test("FakeSecrets manages API key lifecycle in memory")
    func fakeSecretsLifecycle() async throws {
        let fake = FakeSecrets()

        // 1. Initial state: absent
        #expect(try await fake.hasAPIKey() == false)
        #expect(try await fake.fetchAPIKey() == nil)
        #expect(await fake.hasCount == 1)
        #expect(await fake.fetchCount == 1)

        // 2. Save key
        try await fake.saveAPIKey("gsk_test123456789")
        #expect(try await fake.hasAPIKey() == true)
        #expect(try await fake.fetchAPIKey() == "gsk_test123456789")
        #expect(await fake.saveCount == 1)

        // 3. Delete key
        try await fake.deleteAPIKey()
        #expect(try await fake.hasAPIKey() == false)
        #expect(try await fake.fetchAPIKey() == nil)
        #expect(await fake.deleteCount == 1)
    }

    @Test("FakeSecrets throws injected failures")
    func fakeSecretsInjectedFailures() async {
        let fake = FakeSecrets()

        // Save failure
        await fake.setNextFailure(.saveFailed)
        await #expect(throws: SecretsFailure.saveFailed) {
            try await fake.saveAPIKey("gsk_fail")
        }

        // Read failure on fetch
        await fake.setNextFailure(.readFailed)
        await #expect(throws: SecretsFailure.readFailed) {
            _ = try await fake.fetchAPIKey()
        }

        // Read failure on presence check
        await fake.setNextFailure(.readFailed)
        await #expect(throws: SecretsFailure.readFailed) {
            _ = try await fake.hasAPIKey()
        }

        // Delete failure
        await fake.setNextFailure(.deleteFailed)
        await #expect(throws: SecretsFailure.deleteFailed) {
            try await fake.deleteAPIKey()
        }
    }

    // MARK: - KeychainSecrets Error Classification & Properties

    @Test("KeychainSecrets default configuration matches design notes")
    func keychainSecretsDefaultConfiguration() {
        let secrets = KeychainSecrets()
        #expect(secrets.service == "app_speech_to_text.groq")
        #expect(secrets.account == "groq-api-key")
    }

    @Test("KeychainSecrets classifies OSStatus errors accurately")
    func keychainSecretsClassification() {
        #expect(KeychainSecrets.classify(status: errSecSuccess, operation: .save) == nil)
        #expect(KeychainSecrets.classify(status: errSecSuccess, operation: .read) == nil)
        #expect(KeychainSecrets.classify(status: errSecSuccess, operation: .delete) == nil)

        #expect(KeychainSecrets.classify(status: errSecItemNotFound, operation: .read) == nil)
        #expect(KeychainSecrets.classify(status: errSecItemNotFound, operation: .delete) == nil)

        #expect(KeychainSecrets.classify(status: errSecAuthFailed, operation: .save) == .saveFailed)
        #expect(KeychainSecrets.classify(status: errSecAuthFailed, operation: .read) == .readFailed)
        #expect(KeychainSecrets.classify(status: errSecAuthFailed, operation: .delete) == .deleteFailed)

        #expect(KeychainSecrets.classify(status: errSecParam, operation: .save) == .saveFailed)
    }

    // MARK: - Privacy & Redaction Invariants (AR-12)

    @Test("Key-holding types redact plaintext values from descriptions and string conversions (AR-12)")
    func keyHoldingTypesRedactSecrets() {
        let plaintext = "gsk_super_secret_value_12345"
        let secretKey = SecretKey(plaintext)

        let desc = String(describing: secretKey)
        let debugDesc = String(reflecting: secretKey)

        #expect(!desc.contains(plaintext))
        #expect(!debugDesc.contains(plaintext))
        #expect(desc == "<redacted>")
        #expect(debugDesc == "<redacted>")

        let fake = FakeSecrets(initialKey: plaintext)
        let fakeDesc = String(describing: fake)
        let fakeDebugDesc = String(reflecting: fake)

        #expect(!fakeDesc.contains(plaintext))
        #expect(!fakeDebugDesc.contains(plaintext))

        let keychain = KeychainSecrets()
        let keychainDesc = String(describing: keychain)
        let keychainDebugDesc = String(reflecting: keychain)

        #expect(!keychainDesc.contains(plaintext))
        #expect(!keychainDebugDesc.contains(plaintext))
    }

    // MARK: - SettingsViewModel & User Interface State

    @Test("SettingsViewModel loads key presence without storing plaintext key")
    @MainActor
    func settingsViewModelPresenceCheck() async {
        let fake = FakeSecrets(initialKey: "gsk_existing")
        let viewModel = settingsViewModel(for: fake)

        await viewModel.load()

        #expect(viewModel.isKeyConfigured == true)
        #expect(viewModel.inputKey.isEmpty)
        #expect(viewModel.errorMessage == nil)
        #expect(await fake.hasCount == 1)
        #expect(await fake.fetchCount == 0) // Plaintext key is NOT fetched
    }

    @Test("SettingsViewModel saves trimmed key and clears input field")
    @MainActor
    func settingsViewModelSaveKey() async {
        let fake = FakeSecrets()
        let viewModel = settingsViewModel(for: fake)

        viewModel.inputKey = "  gsk_new_secret_key_abc  \n"
        await viewModel.saveKey()

        #expect(viewModel.isKeyConfigured == true)
        #expect(viewModel.inputKey == "")
        #expect(viewModel.errorMessage == nil)
        #expect(await fake.getStoredKey() == "gsk_new_secret_key_abc")
    }

    @Test("SettingsViewModel ignores empty input on save")
    @MainActor
    func settingsViewModelIgnoresEmptyInput() async {
        let fake = FakeSecrets()
        let viewModel = settingsViewModel(for: fake)

        viewModel.inputKey = "   "
        await viewModel.saveKey()

        #expect(viewModel.isKeyConfigured == false)
        #expect(await fake.saveCount == 0)
    }

    @Test("SettingsViewModel removes key on request")
    @MainActor
    func settingsViewModelRemoveKey() async {
        let fake = FakeSecrets(initialKey: "gsk_to_remove")
        let viewModel = settingsViewModel(for: fake)
        viewModel.isKeyConfigured = true

        await viewModel.removeKey()

        #expect(viewModel.isKeyConfigured == false)
        #expect(viewModel.errorMessage == nil)
        #expect(await fake.getStoredKey() == nil)
    }

    @Test("SettingsViewModel handles save and remove failures gracefully")
    @MainActor
    func settingsViewModelHandlesErrors() async {
        let fake = FakeSecrets()
        let viewModel = settingsViewModel(for: fake)

        // Save failure
        await fake.setNextFailure(.saveFailed)
        viewModel.inputKey = "gsk_fail_key"
        await viewModel.saveKey()

        #expect(viewModel.isKeyConfigured == false)
        #expect(viewModel.errorMessage == "Failed to save API key to Keychain")

        // Remove failure
        await fake.setNextFailure(.deleteFailed)
        await viewModel.removeKey()

        #expect(viewModel.errorMessage == "Failed to remove API key from Keychain")

        // Load failure
        await fake.setNextFailure(.readFailed)
        await viewModel.load()

        #expect(viewModel.errorMessage == "Failed to verify API key status")
    }

    // MARK: - SettingsWindowController Window Characteristics (AR-13)

    @Test("SettingsWindowController presents standard NSWindow that can become key (AR-13)")
    @MainActor
    func settingsWindowControllerPresentsKeyWindow() {
        let fake = FakeSecrets()
        let controller = SettingsWindowController(
            secrets: fake,
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {}
        )

        #expect(controller.isWindowVisible == false)

        controller.showSettings()

        #expect(controller.isWindowVisible == true)
        guard let window = controller.settingsWindow else {
            Issue.record("Expected settingsWindow to be non-nil")
            return
        }

        #expect(window.title == "Settings")
        #expect(window.styleMask.contains(.titled))
        #expect(window.styleMask.contains(.closable))
        #expect(window.canBecomeKey == true)
        #expect(window.canBecomeMain == true)
        #expect(!(window is NSPanel)) // Must be standard NSWindow, not NSPanel

        // Calling showSettings again reuses the existing window
        controller.showSettings()
        #expect(controller.settingsWindow === window)

        controller.closeSettings()
    }

    // MARK: - AppComposition Integration

    @Test("AppComposition wires SecretsPort and opens Settings window")
    @MainActor
    func appCompositionWiresSecretsAndSettings() {
        let fakeSecrets = FakeSecrets()
        let composition = AppComposition(
            store: FakeStore(),
            audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(),
            secrets: fakeSecrets,
            delivery: FakeDelivery(),
            hotkey: FakeHotkey(),
            launchAtLoginStatus: { .notRegistered },
            setLaunchAtLogin: { _ in .notRegistered },
            microphonePermissionStatus: { .notDetermined },
            openMicrophoneSettings: {}
        )

        #expect(composition.secrets is FakeSecrets)
        #expect(composition.settingsWindowController.isWindowVisible == false)

        composition.openSettings()
        #expect(composition.settingsWindowController.isWindowVisible == true)

        composition.settingsWindowController.closeSettings()
    }
}
