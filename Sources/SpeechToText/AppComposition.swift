import Foundation
import OSLog

import DictationAdapters
import DictationKit

/// Builds the object graph and connects the shortcut to the coordinator.
///
/// This is the only place where a core type, an adapter and the interface meet.
/// Keeping the wiring here is what lets the coordinator stay ignorant of Carbon
/// and the adapter stay ignorant of what a toggle means.
@MainActor
final class AppComposition {

    nonisolated private static let log = Logger(subsystem: AdapterLog.subsystem, category: "app")

    /// Persistent store for dictation records and clips.
    let store: any StorePort

    /// Audio capture adapter producing 16 kHz mono AAC clips.
    let audioCapture: any AudioCapturePort

    /// Secret store adapter for API credentials.
    let secrets: any SecretsPort

    /// Transcription service adapter.
    let transcription: any TranscriptionPort

    /// Groq text generation adapter used by assisted dictation.
    let textGeneration: any TextGenerationPort

    /// Delivery adapter placing transcripts onto the clipboard.
    let delivery: any DeliveryPort

    /// Owns the current dictation. Everything else holds a projection.
    let coordinator: DictationCoordinator

    /// What the menu bar renders.
    let status = DictationStatus()

    /// Controls the non-activating floating overlay panel.
    let overlay: OverlayController

    /// Controls presentation of the Settings window.
    private(set) lazy var settingsWindowController: SettingsWindowController = {
        SettingsWindowController(
            secrets: secrets,
            initialShortcut: activeShortcut,
            defaults: defaults,
            onShortcutChange: { [weak self] shortcut in
                try self?.replaceShortcut(shortcut)
            },
            onContinuousShortcutChange: { [weak self] shortcut in
                try self?.replaceContinuousShortcut(shortcut)
            },
            onAssistedShortcutChange: { [weak self] shortcut in
                try self?.replaceAssistedShortcut(shortcut)
            },
            onShortcutRecordingStart: { [weak self] in
                self?.suspendShortcut()
            },
            launchAtLoginStatus: launchAtLoginStatusProvider,
            setLaunchAtLogin: setLaunchAtLoginHandler,
            microphonePermissionStatus: microphonePermissionStatusProvider,
            openMicrophoneSettings: openMicrophoneSettingsHandler,
            accessibilityPermissionStatus: accessibilityPermissionStatusProvider,
            openAccessibilitySettings: openAccessibilitySettingsHandler,
            onClearHistory: { [weak self] in
                guard let self else { throw StoreFailure.cleanupFailed }
                return try await self.clearAllHistoryFromSettings()
            }
        )
    }()

    func clearAllHistoryFromSettings() async throws -> PurgeResult {
        guard status.state != .recording else {
            throw StoreFailure.cleanupFailed
        }
        let result = try await store.clearAllHistory()
        status.hasLastTranscript = false
        return result
    }

    private let hotkey: any HotkeyPort
    private let defaults: UserDefaults
    private let launchAtLoginStatusProvider: @MainActor () -> LaunchAtLoginStatus
    private let setLaunchAtLoginHandler: @MainActor (Bool) throws -> LaunchAtLoginStatus
    private let microphonePermissionStatusProvider: @MainActor () -> MicrophonePermissionStatus
    private let openMicrophoneSettingsHandler: @MainActor () -> Void
    private let accessibilityPermissionStatusProvider: @MainActor () -> AccessibilityPermissionStatus
    private let openAccessibilitySettingsHandler: @MainActor () -> Void
    private var activeShortcut: KeyCombination
    private var activeContinuousShortcut: KeyCombination
    private var activeAssistedShortcut: KeyCombination
    private var isShortcutRegistered = false
    private var isContinuousShortcutRegistered = false
    private var isAssistedShortcutRegistered = false
    private var stateObserver: Task<Void, Never>?
    private var sweepTask: Task<Void, Never>?
    private var hasStarted = false

    /// Creates the graph. The shortcut is not registered until ``start()``.
    init(
        store: (any StorePort)? = nil,
        audioCapture: (any AudioCapturePort)? = nil,
        transcription: (any TranscriptionPort)? = nil,
        textGeneration: (any TextGenerationPort)? = nil,
        secrets: (any SecretsPort)? = nil,
        delivery: (any DeliveryPort)? = nil,
        hotkey: any HotkeyPort = CarbonHotkey(),
        overlay: OverlayController? = nil,
        clock: any ClockPort = SystemClock(),
        defaults: UserDefaults = .standard,
        launchAtLoginStatus: @escaping @MainActor () -> LaunchAtLoginStatus = {
            SettingsPlatform.launchAtLoginStatus()
        },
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
        targetProvider: (@MainActor @Sendable () -> InsertionTarget?)? = nil
    ) {
        let resolvedStore: any StorePort
        if let store {
            resolvedStore = store
        } else {
            do {
                resolvedStore = try GRDBStore()
            } catch {
                Self.log.error("Failed to initialize GRDBStore: \(String(describing: error), privacy: .public)")
                // A failed persistent database must never silently become a volatile history.
                resolvedStore = UnusableStore()
            }
        }
        let resolvedAudioCapture: any AudioCapturePort = audioCapture ?? AVAudioCapture()
        let resolvedTranscription: any TranscriptionPort = transcription ?? GroqTranscription()
        let resolvedTextGeneration: any TextGenerationPort = textGeneration ?? GroqTextGeneration()
        let resolvedSecrets: any SecretsPort = secrets ?? KeychainSecrets()
        let resolvedDelivery: any DeliveryPort = delivery ?? AXDelivery()
        let resolvedTargetProvider = targetProvider ?? {
            AXDelivery.captureCurrentFocusedTarget()
        }

        self.store = resolvedStore
        self.audioCapture = resolvedAudioCapture
        self.transcription = resolvedTranscription
        self.textGeneration = resolvedTextGeneration
        self.secrets = resolvedSecrets
        self.delivery = resolvedDelivery
        self.coordinator = DictationCoordinator(
            store: resolvedStore,
            audioCapture: resolvedAudioCapture,
            transcription: resolvedTranscription,
            textGeneration: resolvedTextGeneration,
            secrets: resolvedSecrets,
            delivery: resolvedDelivery,
            clock: clock,
            targetProvider: resolvedTargetProvider,
            onStop: { AdapterMetrics.mark(.stop, id: $0) },
            onError: { AdapterMetrics.error(id: $0) }
        )
        self.hotkey = hotkey
        self.defaults = defaults
        self.launchAtLoginStatusProvider = launchAtLoginStatus
        self.setLaunchAtLoginHandler = setLaunchAtLogin
        self.microphonePermissionStatusProvider = microphonePermissionStatus
        self.openMicrophoneSettingsHandler = openMicrophoneSettings
        let resolvedAccessibilityProvider = accessibilityPermissionStatus ?? {
            SettingsPlatform.accessibilityPermissionStatus(
                previouslyGranted: defaults.bool(forKey: SettingsViewModel.accessibilityPreviouslyGrantedDefaultsKey)
            )
        }
        self.accessibilityPermissionStatusProvider = resolvedAccessibilityProvider
        self.openAccessibilitySettingsHandler = openAccessibilitySettings
        self.activeShortcut = SettingsViewModel.loadShortcut(from: defaults)
        self.activeContinuousShortcut = SettingsViewModel.loadContinuousShortcut(from: defaults)
        self.activeAssistedShortcut = SettingsViewModel.loadAssistedShortcut(from: defaults)
        self.overlay = overlay ?? OverlayController()
    }

    /// Starts observing the coordinator, launches orphan sweep, checks permissions, and registers the toggle shortcut.
    ///
    /// Idempotent: registering twice would deliver two callbacks per press, and
    /// a dictation that starts and immediately stops looks exactly like a
    /// shortcut that does nothing.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        checkAccessibilityStartupStatus()
        sweepOrphanedClips()
        observeCoordinator()
        registerToggleShortcut(activeShortcut)
        registerContinuousToggleShortcut(activeContinuousShortcut)
        registerAssistedToggleShortcut(activeAssistedShortcut)
    }

    func shutdown() async throws {
        guard hasStarted else { return }
        try await coordinator.shutdown()
        hotkey.unregisterAll()
        isShortcutRegistered = false
        isContinuousShortcutRegistered = false
        isAssistedShortcutRegistered = false
        stateObserver?.cancel()
        sweepTask?.cancel()
        hasStarted = false
        _ = await stateObserver?.result
        _ = await sweepTask?.result
        stateObserver = nil
        sweepTask = nil
    }

    private func checkAccessibilityStartupStatus() {
        let currentStatus = accessibilityPermissionStatusProvider()
        if currentStatus == .authorized {
            defaults.set(true, forKey: SettingsViewModel.accessibilityPreviouslyGrantedDefaultsKey)
        } else if currentStatus == .revokedByRebuild {
            Self.log.notice("Accessibility permission was revoked by rebuild")
            overlay.update(state: .error("Accessibility unavailable; enable it in Settings to paste"))
        }
    }

    private func sweepOrphanedClips() {
        sweepTask = Task { [store] in
            do {
                let deleted = try await store.sweepOrphanedClips()
                if !deleted.isEmpty {
                    Self.log.info("Launch sweep removed \(deleted.count, privacy: .public) orphaned clip(s)")
                }
                let pruned = try await store.pruneStaleClips(olderThan: 86_400)
                if !pruned.isEmpty {
                    Self.log.info("Launch sweep pruned \(pruned.count, privacy: .public) stale clip(s)")
                }
            } catch {
                Self.log.error("Launch orphan sweep failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Drives every Overlay update, for both manually- and
    /// automatically-triggered transitions alike, since both always pass
    /// through this same atomic `coordinator.snapshotUpdates` stream regardless of
    /// what caused them.
    private func observeCoordinator() {
        stateObserver = Task { @MainActor [status, overlay, updates = coordinator.snapshotUpdates] in
            for await snapshot in updates {
                status.state = snapshot.state
                if snapshot.deliveryOutcome != nil { status.hasLastTranscript = true }
                switch snapshot.state {
                case .recording:
                    let startedAt = snapshot.startedAt ?? Date()
                    if snapshot.mode == .continuous {
                        if let phase = snapshot.continuousPhase {
                            switch phase {
                            case .listening:
                                overlay.update(state: .continuousRecording(startedAt: startedAt))
                            case .speaking:
                                overlay.update(state: .continuousSpeaking(startedAt: startedAt))
                            case .pausing(let since):
                                overlay.update(state: .continuousPausing(startedAt: startedAt, pauseStartedAt: since))
                            case .transcribing:
                                overlay.update(state: .continuousTranscribing(startedAt: startedAt))
                            case .inserted:
                                overlay.update(state: .continuousInserted(startedAt: startedAt))
                            }
                        } else {
                            overlay.update(state: .continuousRecording(startedAt: startedAt))
                        }
                    } else {
                        overlay.update(state: .recording(
                            startedAt: startedAt,
                            durationLimit: snapshot.mode?.recordingDurationLimit ?? DictationCoordinator.maxRecordingDuration
                        ))
                    }
                case .transcribing:
                    if snapshot.stopReason == .durationLimitReached {
                        overlay.update(state: .timeLimitReached)
                    } else {
                        overlay.update(state: .transcribing)
                    }
                case .idle:
                    if snapshot.storageFailed {
                        overlay.update(state: .error("Local storage failed; press shortcut to retry"))
                    } else if snapshot.secretsFailed {
                        overlay.update(state: .error("Cannot read API key from Keychain; unlock it and retry"))
                    } else if snapshot.wasCancelled {
                        overlay.update(state: .error("Transcription interrupted; audio retained"))
                    } else if let outcome = snapshot.deliveryOutcome {
                        switch outcome {
                        case .copied:
                            overlay.update(state: .copied)
                        case .pasteRequested:
                            overlay.update(state: .pasteRequested)
                        case .notPasted:
                            overlay.update(state: .error("Paste not sent; use Paste Last Transcript in the menu"))
                        }
                    } else if snapshot.textGenerationFailure != nil {
                        overlay.update(state: .error("AI processing failed; nothing pasted"))
                    } else if let failure = snapshot.transcriptionFailure {
                        Self.log.error("Transcription failed: \(String(describing: failure), privacy: .public)")
                        switch failure {
                        case .network:
                            overlay.update(state: .error("Network connection error"))
                        case .timeout:
                            overlay.update(state: .error("Transcription request timed out"))
                        case .rateLimited:
                            overlay.update(state: .error("Rate limit exceeded"))
                        case .account(let reason):
                            if reason.contains("Settings") || reason.contains("No API key") || reason.contains("not configured") {
                                overlay.update(state: .error("Please configure API key in Settings"))
                            } else {
                                overlay.update(state: .error("Account error: \(reason)"))
                            }
                        case .unprocessable(let reason):
                            overlay.update(state: .error("Audio unprocessable: \(reason)"))
                        case .provider:
                            overlay.update(state: .error("Transcription provider error"))
                        case .malformedResponse:
                            overlay.update(state: .error("Invalid response from provider"))
                        }
                    } else if let error = snapshot.captureFailure {
                        overlay.update(state: .error(error == .microphonePermissionDenied
                            ? "Microphone permission not granted" : "Audio capture failed"))
                    } else {
                        // A bare manual stop with no dictation to resolve
                        // (e.g. a slipped, sub-0.5s press).
                        overlay.update(state: .idle)
                    }
                }
                Self.log.debug("Dictation state \(snapshot.state.rawValue, privacy: .public)")
            }
        }
    }

    private func toggleCallback(for kind: HotkeyKind) -> @Sendable () -> Void {
        { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                do {
                    switch kind {
                    case .standard: try await self.coordinator.toggle()
                    case .continuous: try await self.coordinator.toggleContinuous()
                    case .assisted:
                        let rules = SettingsViewModel.loadPromptRules(from: self.defaults).filter {
                            !$0.activationDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                            !$0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        }
                        try await self.coordinator.toggleAssisted(rules: rules)
                    }
                } catch let error as AudioCaptureFailure where error == .microphonePermissionDenied {
                    self.overlay.update(state: .error("Microphone permission not granted"))
                } catch is StoreFailure {
                    self.overlay.update(state: .error("Local storage failed; press shortcut to retry"))
                } catch is SecretsFailure {
                    // The state observer renders Keychain failures.
                } catch is CancellationError {
                    // The state observer renders interruption.
                } catch is TranscriptionFailure {
                    // The state observer renders provider failures.
                } catch is TextGenerationFailure {
                    // The state observer renders AI failures.
                } catch {
                    self.overlay.update(state: .error("Dictation toggle failed"))
                }
            }
        }
    }

    /// Registers the toggle shortcut.
    ///
    /// Only handles what has no corresponding state-stream transition to
    /// observe: an error thrown by `toggle()` before a `.recording`
    /// transition is ever reached (i.e. a `start()` failure never fires a
    /// stream event at all). Every other outcome — `.recording`,
    /// `.transcribing`/`.timeLimitReached`, and `.idle`'s eventual result —
    /// is already covered by `observeCoordinator()` for both the manual and
    /// the automatic (duration-timer) path, so it must not be duplicated
    /// here.
    private func registerToggleShortcut(_ combination: KeyCombination) {
        do {
            try hotkey.register(combination, kind: .standard, onToggle: toggleCallback(for: .standard))
            isShortcutRegistered = true
        } catch {
            isShortcutRegistered = false
            Self.log.error("Toggle shortcut unavailable: \(String(describing: error), privacy: .public)")
            overlay.update(state: .error("Toggle shortcut unavailable"))
        }
    }

    private func registerContinuousToggleShortcut(_ combination: KeyCombination) {
        registerShortcut(combination, kind: .continuous)
    }

    private func registerAssistedToggleShortcut(_ combination: KeyCombination) {
        registerShortcut(combination, kind: .assisted)
    }

    /// Temporarily releases all global shortcuts while the settings recorder has focus.
    func suspendShortcut() {
        guard isShortcutRegistered || isContinuousShortcutRegistered || isAssistedShortcutRegistered else { return }
        hotkey.unregisterAll()
        isShortcutRegistered = false
        isContinuousShortcutRegistered = false
        isAssistedShortcutRegistered = false
    }

    /// Replaces the active shortcut while keeping the previous one as a rollback.
    func replaceShortcut(_ combination: KeyCombination) throws {
        try replaceShortcut(combination, kind: .standard)
    }

    /// Replaces the active continuous shortcut while keeping the previous one as a rollback.
    func replaceContinuousShortcut(_ combination: KeyCombination) throws {
        try replaceShortcut(combination, kind: .continuous)
    }

    func replaceAssistedShortcut(_ combination: KeyCombination) throws {
        try replaceShortcut(combination, kind: .assisted)
    }

    private func registerShortcut(_ combination: KeyCombination, kind: HotkeyKind) {
        do {
            try hotkey.register(combination, kind: kind, onToggle: toggleCallback(for: kind))
            setRegistered(true, kind: kind)
        } catch {
            setRegistered(false, kind: kind)
            Self.log.error("\(String(describing: kind), privacy: .public) shortcut unavailable: \(String(describing: error), privacy: .public)")
            overlay.update(state: .error("Shortcut unavailable"))
        }
    }

    private func replaceShortcut(_ combination: KeyCombination, kind: HotkeyKind) throws {
        guard !HotkeyKind.allCases.contains(where: { $0 != kind && activeCombination(for: $0) == combination }) else {
            throw HotkeyFailure.alreadyRegistered
        }
        let previous = activeCombination(for: kind)
        guard combination != previous || !isRegistered(kind) else { return }
        guard hasStarted else {
            setActiveCombination(combination, kind: kind)
            return
        }
        defer { restoreSuspendedShortcuts() }
        hotkey.unregister(kind: kind)
        setRegistered(false, kind: kind)
        do {
            try hotkey.register(combination, kind: kind, onToggle: toggleCallback(for: kind))
            setActiveCombination(combination, kind: kind)
            setRegistered(true, kind: kind)
        } catch {
            do {
                try hotkey.register(previous, kind: kind, onToggle: toggleCallback(for: kind))
                setRegistered(true, kind: kind)
            } catch {
                setRegistered(false, kind: kind)
                Self.log.error("Failed to restore \(String(describing: kind), privacy: .public) shortcut")
                overlay.update(state: .error("Shortcut unavailable"))
            }
            throw error
        }
    }

    private func restoreSuspendedShortcuts() {
        for kind in HotkeyKind.allCases where !isRegistered(kind) {
            registerShortcut(activeCombination(for: kind), kind: kind)
        }
    }

    private func activeCombination(for kind: HotkeyKind) -> KeyCombination {
        switch kind {
        case .standard: activeShortcut
        case .continuous: activeContinuousShortcut
        case .assisted: activeAssistedShortcut
        }
    }

    private func setActiveCombination(_ combination: KeyCombination, kind: HotkeyKind) {
        switch kind {
        case .standard: activeShortcut = combination
        case .continuous: activeContinuousShortcut = combination
        case .assisted: activeAssistedShortcut = combination
        }
    }

    private func isRegistered(_ kind: HotkeyKind) -> Bool {
        switch kind {
        case .standard: isShortcutRegistered
        case .continuous: isContinuousShortcutRegistered
        case .assisted: isAssistedShortcutRegistered
        }
    }

    private func setRegistered(_ value: Bool, kind: HotkeyKind) {
        switch kind {
        case .standard: isShortcutRegistered = value
        case .continuous: isContinuousShortcutRegistered = value
        case .assisted: isAssistedShortcutRegistered = value
        }
    }

    /// Opens the Settings window and brings it forward to become key.
    func openSettings() {
        settingsWindowController.showSettings()
    }
}

private final class UnusableStore: StorePort, Sendable {
    func save(_ dictation: Dictation) async throws(StoreFailure) { throw .writeFailed }
    func fetch(id: DictationID) async throws(StoreFailure) -> Dictation? { throw .readFailed }
    func allIDs() async throws(StoreFailure) -> Set<DictationID> { throw .readFailed }
    func clipURL(for id: DictationID) -> URL { URL(fileURLWithPath: "/dev/null/\(id.stringValue).m4a") }
    func delete(id: DictationID) async throws(StoreFailure) { throw .writeFailed }
    func sweepOrphanedClips() async throws(StoreFailure) -> [String] { throw .sweepFailed }
    func clearAllHistory() async throws(StoreFailure) -> PurgeResult { throw .writeFailed }
    func pruneStaleClips(olderThan maxAge: TimeInterval) async throws(StoreFailure) -> [String] { throw .sweepFailed }
}
