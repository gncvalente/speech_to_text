import AVFoundation
import ApplicationServices
import AppKit
import ServiceManagement
import SwiftUI

import DictationKit

/// The states macOS exposes for the main application's login item.
public enum LaunchAtLoginStatus: String, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case unavailable

    public var title: String {
        switch self {
        case .enabled: return "Enabled"
        case .requiresApproval: return "Approval required in System Settings"
        case .notRegistered: return "Disabled"
        case .unavailable: return "Unavailable"
        }
    }
}

/// The non-prompting microphone authorization states used by Settings.
public enum MicrophonePermissionStatus: String, Sendable {
    case authorized
    case denied
    case restricted
    case notDetermined

    public var title: String {
        switch self {
        case .authorized: return "Granted"
        case .denied: return "Not granted"
        case .restricted: return "Restricted"
        case .notDetermined: return "Not requested"
        }
    }
}

/// The non-prompting Accessibility authorization states used by Settings.
public enum AccessibilityPermissionStatus: String, Sendable {
    case authorized
    case notGranted
    case revokedByRebuild

    public var title: String {
        switch self {
        case .authorized: return "Granted"
        case .notGranted: return "Not granted"
        case .revokedByRebuild: return "Revoked by rebuild"
        }
    }
}

/// Native macOS operations kept behind closures in tests.
@MainActor
public enum SettingsPlatform {

    public static let microphoneSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
    public static let accessibilitySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    public static func launchAtLoginStatus() -> LaunchAtLoginStatus {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
    }

    @discardableResult
    public static func setLaunchAtLogin(_ enabled: Bool) throws -> LaunchAtLoginStatus {
        if enabled {
            try SMAppService.mainApp.register()
        } else if SMAppService.mainApp.status != .notRegistered {
            try SMAppService.mainApp.unregister()
        }
        return launchAtLoginStatus()
    }

    public static func microphonePermissionStatus() -> MicrophonePermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .restricted
        }
    }

    public static func openMicrophoneSettings() {
        NSWorkspace.shared.open(microphoneSettingsURL)
    }

    public static func accessibilityPermissionStatus(previouslyGranted: Bool = false) -> AccessibilityPermissionStatus {
        let isTrusted = AXIsProcessTrusted() && CGPreflightPostEventAccess()
        if isTrusted {
            return .authorized
        }
        if previouslyGranted {
            return .revokedByRebuild
        }
        return .notGranted
    }

    public static func openAccessibilitySettings() {
        NSWorkspace.shared.open(accessibilitySettingsURL)
    }
}

/// View model managing settings interaction and secret persistence.
@Observable
@MainActor
public final class SettingsViewModel {

    private let secrets: any SecretsPort
    private let defaults: UserDefaults
    private let onShortcutChange: @MainActor (KeyCombination) throws -> Void
    private let onContinuousShortcutChange: @MainActor (KeyCombination) throws -> Void
    private let onAssistedShortcutChange: @MainActor (KeyCombination) throws -> Void
    private let onShortcutRecordingStart: @MainActor () -> Void
    private let launchAtLoginStatusProvider: @MainActor () -> LaunchAtLoginStatus
    private let setLaunchAtLoginHandler: @MainActor (Bool) throws -> LaunchAtLoginStatus
    private let microphonePermissionStatusProvider: @MainActor () -> MicrophonePermissionStatus
    private let openMicrophoneSettingsHandler: @MainActor () -> Void
    private let accessibilityPermissionStatusProvider: @MainActor () -> AccessibilityPermissionStatus
    private let openAccessibilitySettingsHandler: @MainActor () -> Void
    private let onClearHistory: (@Sendable () async throws -> PurgeResult)?

    public static let shortcutKeyCodeDefaultsKey = "toggle_shortcut_key_code"
    public static let shortcutModifiersDefaultsKey = "toggle_shortcut_modifiers"
    public static let continuousShortcutKeyCodeDefaultsKey = "continuous_shortcut_key_code"
    public static let continuousShortcutModifiersDefaultsKey = "continuous_shortcut_modifiers"
    public static let assistedShortcutKeyCodeDefaultsKey = "assisted_shortcut_key_code"
    public static let assistedShortcutModifiersDefaultsKey = "assisted_shortcut_modifiers"
    public static let promptRulesDefaultsKey = "ai_prompt_rules"
    public static let accessibilityPreviouslyGrantedDefaultsKey = "accessibility_previously_granted"

    /// Whether an audio and history purge operation is currently executing.
    public var isClearingHistory: Bool = false

    /// User feedback message when history purge succeeds.
    public var clearHistorySuccessMessage: String?

    /// User feedback message when history purge fails.
    public var clearHistoryErrorMessage: String?

    /// Whether the confirmation dialog for purging history is presented.
    public var showClearHistoryConfirmation: Bool = false

    /// Whether an API key is stored in the Keychain.
    public var isKeyConfigured: Bool = false

    /// User input for entering or replacing the API key.
    public var inputKey: String = ""

    /// User-facing error message if an operation fails.
    public var errorMessage: String?

    /// Whether a save operation is currently in flight.
    public var isSaving: Bool = false

    /// Whether the initial presence check is in flight.
    public var isLoading: Bool = false

    /// The shortcut currently active in the application.
    public private(set) var shortcut: KeyCombination
    public private(set) var continuousShortcut: KeyCombination
    public private(set) var assistedShortcut: KeyCombination

    /// Whether the shortcut recorder is waiting for the next key combination.
    public var isRecordingShortcut = false
    public var isRecordingContinuousShortcut = false
    public var isRecordingAssistedShortcut = false

    public var promptRules: [PromptRule] {
        didSet { Self.persistPromptRules(promptRules, to: defaults) }
    }
    public var selectedPromptRuleID: UUID?
    public private(set) var rulesResetMessage: String?

    /// User-facing shortcut registration or validation error.
    public var shortcutErrorMessage: String?

    /// Current native login-item status.
    public private(set) var launchAtLoginStatus: LaunchAtLoginStatus

    /// Current microphone authorization, read without prompting.
    public private(set) var microphonePermissionStatus: MicrophonePermissionStatus

    /// Current Accessibility authorization, read without prompting.
    public private(set) var accessibilityPermissionStatus: AccessibilityPermissionStatus

    public init(
        secrets: any SecretsPort,
        initialShortcut: KeyCombination? = nil,
        defaults: UserDefaults = .standard,
        onShortcutChange: @escaping @MainActor (KeyCombination) throws -> Void = { _ in },
        onContinuousShortcutChange: @escaping @MainActor (KeyCombination) throws -> Void = { _ in },
        onAssistedShortcutChange: @escaping @MainActor (KeyCombination) throws -> Void = { _ in },
        onShortcutRecordingStart: @escaping @MainActor () -> Void = {},
        launchAtLoginStatus: @escaping @MainActor () -> LaunchAtLoginStatus = { SettingsPlatform.launchAtLoginStatus() },
        setLaunchAtLogin: @escaping @MainActor (Bool) throws -> LaunchAtLoginStatus = { value in
            try SettingsPlatform.setLaunchAtLogin(value)
        },
        microphonePermissionStatus: @escaping @MainActor () -> MicrophonePermissionStatus = {
            SettingsPlatform.microphonePermissionStatus()
        },
        openMicrophoneSettings: @escaping @MainActor () -> Void = {
            SettingsPlatform.openMicrophoneSettings()
        },
        accessibilityPermissionStatus: (@MainActor () -> AccessibilityPermissionStatus)? = nil,
        openAccessibilitySettings: @escaping @MainActor () -> Void = {
            SettingsPlatform.openAccessibilitySettings()
        },
        onClearHistory: (@Sendable () async throws -> PurgeResult)? = nil
    ) {
        self.secrets = secrets
        self.defaults = defaults
        self.shortcut = initialShortcut ?? Self.loadShortcut(from: defaults)
        self.continuousShortcut = Self.loadContinuousShortcut(from: defaults)
        self.assistedShortcut = Self.loadAssistedShortcut(from: defaults)
        let savedRulesWereInvalid = defaults.data(forKey: Self.promptRulesDefaultsKey).map {
            (try? JSONDecoder().decode([PromptRule].self, from: $0)) == nil
        } ?? false
        let loadedRules = Self.loadPromptRules(from: defaults)
        self.promptRules = loadedRules
        self.selectedPromptRuleID = loadedRules.first?.id
        self.rulesResetMessage = savedRulesWereInvalid
            ? "Rules were reset because saved settings were invalid"
            : nil
        self.onShortcutChange = onShortcutChange
        self.onContinuousShortcutChange = onContinuousShortcutChange
        self.onAssistedShortcutChange = onAssistedShortcutChange
        self.onShortcutRecordingStart = onShortcutRecordingStart
        self.launchAtLoginStatusProvider = launchAtLoginStatus
        self.setLaunchAtLoginHandler = setLaunchAtLogin
        self.launchAtLoginStatus = launchAtLoginStatus()
        self.microphonePermissionStatusProvider = microphonePermissionStatus
        self.openMicrophoneSettingsHandler = openMicrophoneSettings
        self.microphonePermissionStatus = microphonePermissionStatus()

        let resolvedAccessibilityProvider = accessibilityPermissionStatus ?? {
            SettingsPlatform.accessibilityPermissionStatus(
                previouslyGranted: defaults.bool(forKey: Self.accessibilityPreviouslyGrantedDefaultsKey)
            )
        }
        self.accessibilityPermissionStatusProvider = resolvedAccessibilityProvider
        self.openAccessibilitySettingsHandler = openAccessibilitySettings
        let initialAccessibility = resolvedAccessibilityProvider()
        self.accessibilityPermissionStatus = initialAccessibility
        if initialAccessibility == .authorized {
            defaults.set(true, forKey: Self.accessibilityPreviouslyGrantedDefaultsKey)
        }
        self.onClearHistory = onClearHistory
    }

    /// Reads a persisted shortcut, falling back safely when storage is absent or malformed.
    public static func loadShortcut(from defaults: UserDefaults) -> KeyCombination {
        guard
            let keyCode = defaults.object(forKey: shortcutKeyCodeDefaultsKey) as? Int,
            let rawModifiers = defaults.object(forKey: shortcutModifiersDefaultsKey) as? Int,
            (0...Int(UInt16.max)).contains(keyCode),
            (0...0x0F).contains(rawModifiers),
            rawModifiers != 0
        else {
            return .defaultToggle
        }
        return KeyCombination(keyCode: UInt16(keyCode), modifiers: ModifierKeys(rawValue: UInt8(rawModifiers)))
    }

    /// Stores only the non-secret shortcut components in UserDefaults.
    public static func persistShortcut(_ shortcut: KeyCombination, to defaults: UserDefaults) {
        defaults.set(Int(shortcut.keyCode), forKey: shortcutKeyCodeDefaultsKey)
        defaults.set(Int(shortcut.modifiers.rawValue), forKey: shortcutModifiersDefaultsKey)
    }

    /// Reads a persisted continuous shortcut, falling back safely when storage is absent or malformed.
    public static func loadContinuousShortcut(from defaults: UserDefaults) -> KeyCombination {
        guard
            let keyCode = defaults.object(forKey: continuousShortcutKeyCodeDefaultsKey) as? Int,
            let rawModifiers = defaults.object(forKey: continuousShortcutModifiersDefaultsKey) as? Int,
            (0...Int(UInt16.max)).contains(keyCode),
            (0...0x0F).contains(rawModifiers),
            rawModifiers != 0
        else {
            return .defaultContinuousToggle
        }
        return KeyCombination(keyCode: UInt16(keyCode), modifiers: ModifierKeys(rawValue: UInt8(rawModifiers)))
    }

    /// Stores only the non-secret continuous shortcut components in UserDefaults.
    public static func persistContinuousShortcut(_ shortcut: KeyCombination, to defaults: UserDefaults) {
        defaults.set(Int(shortcut.keyCode), forKey: continuousShortcutKeyCodeDefaultsKey)
        defaults.set(Int(shortcut.modifiers.rawValue), forKey: continuousShortcutModifiersDefaultsKey)
    }

    public static func loadAssistedShortcut(from defaults: UserDefaults) -> KeyCombination {
        loadShortcut(
            from: defaults,
            keyCodeKey: assistedShortcutKeyCodeDefaultsKey,
            modifiersKey: assistedShortcutModifiersDefaultsKey,
            fallback: .defaultAssistedToggle
        )
    }

    public static func persistAssistedShortcut(_ shortcut: KeyCombination, to defaults: UserDefaults) {
        persistShortcut(
            shortcut,
            to: defaults,
            keyCodeKey: assistedShortcutKeyCodeDefaultsKey,
            modifiersKey: assistedShortcutModifiersDefaultsKey
        )
    }

    public static func loadPromptRules(from defaults: UserDefaults) -> [PromptRule] {
        guard let data = defaults.data(forKey: promptRulesDefaultsKey) else {
            persistPromptRules(PromptRule.defaults, to: defaults)
            return PromptRule.defaults
        }
        guard let decoded = try? JSONDecoder().decode([PromptRule].self, from: data) else {
            persistPromptRules(PromptRule.defaults, to: defaults)
            return PromptRule.defaults
        }
        var seen = Set<UUID>()
        var changed = false
        let normalized = decoded.map { rule in
            guard seen.insert(rule.id).inserted else {
                changed = true
                return PromptRule(activationDescription: rule.activationDescription, prompt: rule.prompt)
            }
            return rule
        }
        if changed { persistPromptRules(normalized, to: defaults) }
        return normalized
    }

    public static func persistPromptRules(_ rules: [PromptRule], to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: promptRulesDefaultsKey)
        }
    }

    private static func loadShortcut(
        from defaults: UserDefaults,
        keyCodeKey: String,
        modifiersKey: String,
        fallback: KeyCombination
    ) -> KeyCombination {
        guard let keyCode = defaults.object(forKey: keyCodeKey) as? Int,
              let rawModifiers = defaults.object(forKey: modifiersKey) as? Int,
              (0...Int(UInt16.max)).contains(keyCode),
              (1...0x0F).contains(rawModifiers) else { return fallback }
        return KeyCombination(keyCode: UInt16(keyCode), modifiers: ModifierKeys(rawValue: UInt8(rawModifiers)))
    }

    private static func persistShortcut(
        _ shortcut: KeyCombination,
        to defaults: UserDefaults,
        keyCodeKey: String,
        modifiersKey: String
    ) {
        defaults.set(Int(shortcut.keyCode), forKey: keyCodeKey)
        defaults.set(Int(shortcut.modifiers.rawValue), forKey: modifiersKey)
    }

    /// Applies a captured shortcut immediately, persisting it only after registration succeeds.
    public func setShortcut(_ shortcut: KeyCombination) {
        applyShortcut(shortcut, kind: .standard)
    }

    /// Releases the current global shortcut and waits for one captured key event.
    public func beginShortcutRecording() {
        beginShortcutRecording(kind: .standard)
    }

    public func beginContinuousShortcutRecording() {
        beginShortcutRecording(kind: .continuous)
    }

    public func setContinuousShortcut(_ shortcut: KeyCombination) {
        applyShortcut(shortcut, kind: .continuous)
    }

    public func beginAssistedShortcutRecording() {
        beginShortcutRecording(kind: .assisted)
    }

    public func setAssistedShortcut(_ shortcut: KeyCombination) {
        applyShortcut(shortcut, kind: .assisted)
    }

    /// Restores the active shortcut when the recorder closes without a capture.
    public func cancelShortcutRecording() {
        for kind in [HotkeyKind.standard, .continuous, .assisted] where isRecording(kind) {
            setRecording(false, kind: kind)
            try? callback(for: kind)(shortcut(for: kind))
        }
    }

    public func addPromptRule() {
        let rule = PromptRule(activationDescription: "Nuova azione", prompt: "")
        promptRules.append(rule)
        selectedPromptRuleID = rule.id
    }

    public func removeSelectedPromptRule() {
        guard let selectedPromptRuleID,
              let index = promptRules.firstIndex(where: { $0.id == selectedPromptRuleID }) else { return }
        promptRules.remove(at: index)
        self.selectedPromptRuleID = promptRules.indices.contains(index)
            ? promptRules[index].id
            : promptRules.last?.id
    }

    private var isAnyShortcutRecording: Bool {
        isRecordingShortcut || isRecordingContinuousShortcut || isRecordingAssistedShortcut
    }

    private func beginShortcutRecording(kind: HotkeyKind) {
        guard !isAnyShortcutRecording else { return }
        setRecording(true, kind: kind)
        onShortcutRecordingStart()
    }

    private func applyShortcut(_ candidate: KeyCombination, kind: HotkeyKind) {
        let previous = shortcut(for: kind)
        guard candidate.modifiers.rawValue != 0, candidate.modifiers.rawValue & 0xF0 == 0 else {
            shortcutErrorMessage = "Shortcut must include only supported modifier keys"
            try? callback(for: kind)(previous)
            setRecording(false, kind: kind)
            return
        }
        do {
            try callback(for: kind)(candidate)
            setShortcutValue(candidate, kind: kind)
            persistShortcut(candidate, kind: kind)
            shortcutErrorMessage = nil
        } catch let failure as HotkeyFailure {
            switch failure {
            case .alreadyRegistered: shortcutErrorMessage = "Shortcut is already registered"
            case .registrationRefused(let code): shortcutErrorMessage = "Shortcut refused by system (code \(code))"
            }
        } catch {
            shortcutErrorMessage = "Failed to register shortcut"
        }
        setRecording(false, kind: kind)
    }

    private func callback(for kind: HotkeyKind) -> @MainActor (KeyCombination) throws -> Void {
        switch kind {
        case .standard: onShortcutChange
        case .continuous: onContinuousShortcutChange
        case .assisted: onAssistedShortcutChange
        }
    }

    private func shortcut(for kind: HotkeyKind) -> KeyCombination {
        switch kind {
        case .standard: shortcut
        case .continuous: continuousShortcut
        case .assisted: assistedShortcut
        }
    }

    private func setShortcutValue(_ value: KeyCombination, kind: HotkeyKind) {
        switch kind {
        case .standard: shortcut = value
        case .continuous: continuousShortcut = value
        case .assisted: assistedShortcut = value
        }
    }

    private func persistShortcut(_ value: KeyCombination, kind: HotkeyKind) {
        switch kind {
        case .standard: Self.persistShortcut(value, to: defaults)
        case .continuous: Self.persistContinuousShortcut(value, to: defaults)
        case .assisted: Self.persistAssistedShortcut(value, to: defaults)
        }
    }

    private func isRecording(_ kind: HotkeyKind) -> Bool {
        switch kind {
        case .standard: isRecordingShortcut
        case .continuous: isRecordingContinuousShortcut
        case .assisted: isRecordingAssistedShortcut
        }
    }

    private func setRecording(_ value: Bool, kind: HotkeyKind) {
        switch kind {
        case .standard: isRecordingShortcut = value
        case .continuous: isRecordingContinuousShortcut = value
        case .assisted: isRecordingAssistedShortcut = value
        }
    }

    /// Refreshes native statuses without triggering any permission prompt.
    public func refreshSystemStatus() {
        launchAtLoginStatus = launchAtLoginStatusProvider()
        microphonePermissionStatus = microphonePermissionStatusProvider()
        let accessibilityStatus = accessibilityPermissionStatusProvider()
        accessibilityPermissionStatus = accessibilityStatus
        if accessibilityStatus == .authorized {
            defaults.set(true, forKey: Self.accessibilityPreviouslyGrantedDefaultsKey)
        }
    }

    /// Enables or disables launch at login and keeps the previous status on failure.
    public func setLaunchAtLogin(_ enabled: Bool) {
        let previous = launchAtLoginStatus
        do {
            launchAtLoginStatus = try setLaunchAtLoginHandler(enabled)
            errorMessage = nil
        } catch {
            launchAtLoginStatus = previous
            errorMessage = "Failed to update launch at login"
        }
    }

    /// Opens the microphone privacy pane without requesting access itself.
    public func openMicrophoneSettings() {
        openMicrophoneSettingsHandler()
    }

    /// Opens the Accessibility privacy pane without requesting access itself.
    public func openAccessibilitySettings() {
        openAccessibilitySettingsHandler()
    }

    /// Checks if a key is stored without loading the plaintext secret into memory.
    public func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            isKeyConfigured = try await secrets.hasAPIKey()
            errorMessage = nil
        } catch {
            errorMessage = "Failed to verify API key status"
        }
    }

    /// Persists the entered key to the Keychain and clears the input field.
    public func saveKey() async {
        guard !isSaving else { return }
        let trimmed = inputKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isSaving = true
        defer { isSaving = false }

        do {
            try await secrets.saveAPIKey(trimmed)
            inputKey = ""
            isKeyConfigured = true
            errorMessage = nil
        } catch {
            errorMessage = "Failed to save API key to Keychain"
        }
    }

    /// Unlinks the API key from the Keychain.
    public func removeKey() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }

        do {
            try await secrets.deleteAPIKey()
            isKeyConfigured = false
            errorMessage = nil
        } catch {
            errorMessage = "Failed to remove API key from Keychain"
        }
    }

    /// Prepares for user confirmation before clearing transcription history and audio files.
    public func promptClearHistory() {
        clearHistorySuccessMessage = nil
        clearHistoryErrorMessage = nil
        showClearHistoryConfirmation = true
    }

    /// Synchronously purges all recorded audio clips and SQLite transcription records.
    public func clearHistory() async {
        guard !isClearingHistory else { return }
        guard let onClearHistory else {
            clearHistoryErrorMessage = "Servizio di archiviazione non disponibile"
            return
        }

        isClearingHistory = true
        clearHistorySuccessMessage = nil
        clearHistoryErrorMessage = nil
        defer { isClearingHistory = false }

        do {
            let result = try await onClearHistory()
            clearHistorySuccessMessage = "Cronologia ripulita con successo: \(result.deletedRecordsCount) trascrizioni e \(result.deletedClipsCount) audio eliminati."
        } catch let failure as StoreFailure {
            switch failure {
            case .cleanupFailed:
                clearHistoryErrorMessage = "Impossibile rimuovere alcuni file audio: verificare che non siano in uso da un'altra applicazione."
            case .writeFailed:
                clearHistoryErrorMessage = "Impossibile cancellare i record dal database: archivio occupato o non accessibile."
            case .sweepFailed:
                clearHistoryErrorMessage = "Impossibile accedere alla cartella dei file audio."
            default:
                clearHistoryErrorMessage = "Errore durante la pulizia della cronologia."
            }
        } catch {
            clearHistoryErrorMessage = "Errore durante la pulizia: \(error.localizedDescription)"
        }
    }
}

/// Settings SwiftUI view providing all Epic 1 configuration controls.
public struct SettingsView: View {

    @State public var viewModel: SettingsViewModel

    public init(secrets: any SecretsPort) {
        _viewModel = State(initialValue: SettingsViewModel(secrets: secrets))
    }

    public init(viewModel: SettingsViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    public var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 18) {
            // Shortcut section
            VStack(alignment: .leading, spacing: 8) {
                Text("Shortcuts")
                    .font(.headline)
                shortcutRow(
                    title: "Quick Dictation",
                    description: "Records once, up to 2 minutes",
                    shortcut: viewModel.shortcut,
                    isRecording: viewModel.isRecordingShortcut,
                    begin: viewModel.beginShortcutRecording,
                    capture: viewModel.setShortcut
                )
                shortcutRow(
                    title: "Continuous Dictation",
                    description: "Inserts automatically after each pause",
                    shortcut: viewModel.continuousShortcut,
                    isRecording: viewModel.isRecordingContinuousShortcut,
                    begin: viewModel.beginContinuousShortcutRecording,
                    capture: viewModel.setContinuousShortcut
                )
                shortcutRow(
                    title: "AI Assistant",
                    description: "Records up to 5 minutes and applies the best action",
                    shortcut: viewModel.assistedShortcut,
                    isRecording: viewModel.isRecordingAssistedShortcut,
                    begin: viewModel.beginAssistedShortcutRecording,
                    capture: viewModel.setAssistedShortcut
                )
                if let error = viewModel.shortcutErrorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("AI Actions")
                        .font(.headline)
                    Spacer()
                    Button(action: viewModel.addPromptRule) {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add AI action")
                    Button(action: viewModel.removeSelectedPromptRule) {
                        Image(systemName: "minus")
                    }
                    .disabled(viewModel.selectedPromptRuleID == nil)
                    .accessibilityLabel("Remove selected AI action")
                }

                HStack(alignment: .top, spacing: 12) {
                    List(selection: $viewModel.selectedPromptRuleID) {
                        ForEach(viewModel.promptRules) { rule in
                            Text(Self.ruleTitle(rule))
                                .tag(rule.id)
                        }
                    }
                    .frame(width: 180, height: 240)

                    if let selectedID = viewModel.selectedPromptRuleID,
                       let index = viewModel.promptRules.firstIndex(where: { $0.id == selectedID }) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Activation description")
                                .font(.subheadline.weight(.medium))
                            TextEditor(text: $viewModel.promptRules[index].activationDescription)
                                .font(.body)
                                .frame(minHeight: 70)
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                            Text("Prompt")
                                .font(.subheadline.weight(.medium))
                            TextEditor(text: $viewModel.promptRules[index].prompt)
                                .font(.body)
                                .frame(minHeight: 125)
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                        }
                    } else {
                        ContentUnavailableView(
                            "No AI Action Selected",
                            systemImage: "wand.and.stars",
                            description: Text("Add an action or use F11 with the fallback cleanup.")
                        )
                        .frame(maxWidth: .infinity, minHeight: 240)
                    }
                }

                if let message = viewModel.rulesResetMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text("F11 chooses the action whose description best matches the beginning of your dictation. Empty actions are ignored.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            // System integration section
            VStack(alignment: .leading, spacing: 10) {
                Text("System")
                    .font(.headline)
                Toggle(
                    "Launch at login",
                    isOn: Binding(
                        get: {
                            viewModel.launchAtLoginStatus == .enabled || viewModel.launchAtLoginStatus == .requiresApproval
                        },
                        set: { viewModel.setLaunchAtLogin($0) }
                    )
                )
                .disabled(viewModel.launchAtLoginStatus == .unavailable)
                Text(viewModel.launchAtLoginStatus.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Label("Microphone: \(viewModel.microphonePermissionStatus.title)", systemImage: "mic")
                    Spacer()
                    Button("Open Microphone Settings") {
                        viewModel.openMicrophoneSettings()
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label("Accessibility: \(viewModel.accessibilityPermissionStatus.title)", systemImage: "accessibility")
                        Spacer()
                        Button("Open Accessibility Settings") {
                            viewModel.openAccessibilitySettings()
                        }
                    }
                    if viewModel.accessibilityPermissionStatus != .authorized {
                        Text("Enable Accessibility to paste at the cursor. Without it, your clipboard is preserved; use Paste Last Transcript in the menu to paste the text later.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if viewModel.accessibilityPermissionStatus == .revokedByRebuild {
                        Text("Access previously worked but is now unavailable. A changed ad-hoc signature can cause this. Quit the app, remove and re-add this copy in Accessibility, then relaunch it. A stable signing identity preserves permissions across builds.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }

            Divider()

            // Groq API Key section (all unified together at the bottom)
            VStack(alignment: .leading, spacing: 10) {
                Text("Groq API Key")
                    .font(.headline)

                HStack(spacing: 8) {
                    if viewModel.isKeyConfigured {
                        Label("Key configured", systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.green)

                        Spacer()

                        Button(role: .destructive) {
                            Task {
                                await viewModel.removeKey()
                            }
                        } label: {
                            Text("Remove Key")
                        }
                    } else {
                        Label("No API key configured", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    }
                }

                SecureField("Paste Groq API Key (gsk_...)", text: $viewModel.inputKey)
                    .textFieldStyle(.roundedBorder)

                HStack {
                    if let errorMessage = viewModel.errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    Spacer()

                    Button {
                        Task {
                            await viewModel.saveKey()
                        }
                    } label: {
                        if viewModel.isSaving {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Save Key")
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(viewModel.inputKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || viewModel.isSaving)
                }

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("Audio is sent to Groq for transcription. AI Assistant transcripts are also sent to Groq for generation.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }

            Divider()

            // History & Data Privacy section
            VStack(alignment: .leading, spacing: 10) {
                Text("Dati e Privacy")
                    .font(.headline)

                Text("Tutti gli audio registrati e le relative trascrizioni sono salvati localmente su questo Mac. Puoi cancellare definitivamente tutti i dati memorizzati (audio e database SQLite) in qualsiasi momento.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    Button(role: .destructive) {
                        viewModel.promptClearHistory()
                    } label: {
                        if viewModel.isClearingHistory {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Ripulisci cronologia trascrizioni")
                        }
                    }
                    .disabled(viewModel.isClearingHistory)

                    Spacer()
                }

                if let successMessage = viewModel.clearHistorySuccessMessage {
                    Label(successMessage, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                if let errorMessage = viewModel.clearHistoryErrorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .padding(20)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 700, idealHeight: 780)
        .confirmationDialog(
            "Ripulire la cronologia delle trascrizioni?",
            isPresented: $viewModel.showClearHistoryConfirmation,
            titleVisibility: .visible
        ) {
            Button("Ripulisci cronologia trascrizioni", role: .destructive) {
                Task {
                    await viewModel.clearHistory()
                }
            }
            Button("Annulla", role: .cancel) {}
        } message: {
            Text("Verranno eliminati permanentemente tutti i file audio presenti nella cartella di archiviazione e tutte le trascrizioni memorizzate nel database SQLite. Questa operazione non può essere annullata.")
        }
        .task {
            await viewModel.load()
            viewModel.refreshSystemStatus()
        }
    }

    @ViewBuilder
    private func shortcutRow(
        title: String,
        description: String,
        shortcut: KeyCombination,
        isRecording: Bool,
        begin: @escaping () -> Void,
        capture: @escaping (KeyCombination) -> Void
    ) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium)
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(Self.shortcutLabel(shortcut))
                    .font(.system(.body, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                Button(isRecording ? "Press shortcut…" : "Change…", action: begin)
                    .disabled(viewModel.isRecordingShortcut || viewModel.isRecordingContinuousShortcut || viewModel.isRecordingAssistedShortcut)
                    .frame(width: 110)
            }
            if isRecording {
                ShortcutRecorderView(onCapture: capture)
                    .frame(height: 30)
            }
        }
        .padding(.vertical, 4)
    }

    private static func ruleTitle(_ rule: PromptRule) -> String {
        let firstLine = rule.activationDescription.split(whereSeparator: { $0.isNewline }).first
        let title = firstLine.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "Untitled action" : title
    }

    private static func shortcutLabel(_ shortcut: KeyCombination) -> String {
        var label = ""
        if shortcut.modifiers.contains(.command) { label += "⌘" }
        if shortcut.modifiers.contains(.option) { label += "⌥" }
        if shortcut.modifiers.contains(.control) { label += "⌃" }
        if shortcut.modifiers.contains(.shift) { label += "⇧" }
        label += keyName(for: shortcut.keyCode)
        return label
    }

    private static let keyNames: [UInt16: String] = [
        0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H", 0x05: "G",
        0x06: "Z", 0x07: "X", 0x08: "C", 0x09: "V", 0x0B: "B", 0x0C: "Q",
        0x0D: "W", 0x0E: "E", 0x0F: "R", 0x10: "Y", 0x11: "T", 0x12: "1",
        0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5", 0x18: "=",
        0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8", 0x1D: "0", 0x1F: "O",
        0x20: "U", 0x21: "[", 0x22: "I", 0x23: "P", 0x25: "L", 0x26: "J",
        0x28: "K", 0x2D: "N", 0x2E: "M",
        0x60: "F5", 0x61: "F6", 0x62: "F7", 0x63: "F3",
        0x64: "F8", 0x65: "F9", 0x67: "F11", 0x6D: "F10",
        0x6F: "F12", 0x76: "F4", 0x78: "F2", 0x7A: "F1"
    ]

    static func keyName(for keyCode: UInt16) -> String {
        keyNames[keyCode] ?? "Key " + String(keyCode)
    }
}

/// A tiny AppKit responder that captures exactly one key combination.
private struct ShortcutRecorderView: NSViewRepresentable {
    let onCapture: (KeyCombination) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = RecorderView()
        view.onCapture = onCapture
        view.setAccessibilityRole(.button)
        view.setAccessibilityLabel("Shortcut recorder")
        view.setAccessibilityHelp("Press a key with at least one modifier")
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let nsView = nsView as? RecorderView else { return }
        nsView.onCapture = onCapture
        DispatchQueue.main.async {
            nsView.window?.makeFirstResponder(nsView)
        }
    }

    private final class RecorderView: NSView {
        var onCapture: ((KeyCombination) -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        override func keyDown(with event: NSEvent) {
            var modifiers = ModifierKeys()
            if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
            if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
            if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
            if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
            onCapture?(KeyCombination(keyCode: event.keyCode, modifiers: modifiers))
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.controlBackgroundColor.setFill()
            dirtyRect.fill()
            let text = "Press a key with Command, Option, Shift, or Control"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            (text as NSString).draw(at: NSPoint(x: 8, y: 8), withAttributes: attributes)
        }
    }
}
