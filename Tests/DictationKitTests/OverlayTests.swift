import AppKit
import Foundation
import Testing

import DictationAdapters
import DictationKit
@testable import SpeechToText

@Suite("Overlay")
struct OverlayTests {

    @Test("OverlayState classification properties adhere to auto-dismissal rules")
    func overlayStateClassifications() {
        let idle = OverlayState.idle
        #expect(idle.isIdle)
        #expect(!idle.isRecording)
        #expect(!idle.isTranscribing)
        #expect(!idle.isSuccess)
        #expect(!idle.isError)
        #expect(!idle.autoDismisses)

        let recording = OverlayState.recording(startedAt: Date(), durationLimit: 120)
        #expect(!recording.isIdle)
        #expect(recording.isRecording)
        #expect(!recording.isTranscribing)
        #expect(!recording.isSuccess)
        #expect(!recording.isError)
        #expect(!recording.autoDismisses)

        let continuous = OverlayState.continuousRecording(startedAt: Date())
        #expect(continuous.isRecording)
        #expect(!continuous.autoDismisses)

        let startedAt = Date()
        let pausing = OverlayState.continuousPausing(startedAt: startedAt, pauseStartedAt: startedAt)
        #expect(pausing.isRecording)
        #expect(!pausing.autoDismisses)
        #expect(OverlayView.formattedPause(since: startedAt, now: startedAt.addingTimeInterval(0.8)) == "0.8 / 1.5 s")

        let transcribing = OverlayState.transcribing
        #expect(!transcribing.isIdle)
        #expect(!transcribing.isRecording)
        #expect(transcribing.isTranscribing)
        #expect(!transcribing.isCopied)
        #expect(!transcribing.isSuccess)
        #expect(!transcribing.isError)
        #expect(!transcribing.autoDismisses)

        // Story 1.9: the automatic-stop indication, distinct from every
        // user-initiated-stop indication.
        let timeLimitReached = OverlayState.timeLimitReached
        #expect(timeLimitReached.isTimeLimitReached)
        #expect(!timeLimitReached.autoDismisses)

        let copied = OverlayState.copied
        #expect(!copied.isIdle)
        #expect(!copied.isRecording)
        #expect(!copied.isTranscribing)
        #expect(copied.isCopied)
        #expect(!copied.isSuccess)
        #expect(!copied.isError)
        #expect(copied.autoDismisses)
        #expect(copied.autoDismissDuration == 2.0)

        let success = OverlayState.success("Transcribed")
        #expect(!success.isIdle)
        #expect(!success.isRecording)
        #expect(!success.isTranscribing)
        #expect(!success.isCopied)
        #expect(success.isSuccess)
        #expect(!success.isError)
        #expect(success.autoDismisses)
        #expect(success.autoDismissDuration == 2.0)

        let error = OverlayState.error("Microphone permission denied")
        #expect(!error.isIdle)
        #expect(!error.isRecording)
        #expect(!error.isTranscribing)
        #expect(!error.isSuccess)
        #expect(error.isError)
        #expect(!error.autoDismisses)
    }

    @Test("Timed overlays show two minutes for F9 and five minutes for F11")
    func timedOverlayDurations() {
        let start = Date(timeIntervalSince1970: 0)
        #expect(OverlayView.formattedRemaining(startedAt: start, now: start, durationLimit: 120) == "2:00")
        #expect(OverlayView.formattedRemaining(startedAt: start, now: start, durationLimit: 300) == "5:00")
    }

    @Test("OverlayPanel enforces focus inviolability and window configuration (AR-13, AD-10)")
    @MainActor
    func overlayPanelConfiguration() {
        let panel = OverlayPanel()

        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.level == .floating)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.collectionBehavior.contains(.ignoresCycle))
        #expect(panel.canBecomeKey == false)
        #expect(panel.canBecomeMain == false)
        #expect(panel.isOpaque == false)
        #expect(panel.backgroundColor == .clear)
    }

    @Test("OverlayController auto-dismisses success states after duration")
    @MainActor
    func overlayControllerAutoDismissesSuccess() async throws {
        let controller = OverlayController()
        controller.autoDismissDuration = 0.05

        controller.update(state: .success("Copied"))
        #expect(controller.state == .success("Copied"))

        try await waitUntil(timeout: 1.0) {
            controller.state == .idle
        }
        #expect(controller.state == .idle)
    }

    @Test("OverlayController retains error states indefinitely past auto-dismiss duration")
    @MainActor
    func overlayControllerRetainsErrorState() async throws {
        let controller = OverlayController()
        controller.autoDismissDuration = 0.05

        controller.update(state: .error("Permission Denied"))
        #expect(controller.state == .error("Permission Denied"))

        try await Task.sleep(nanoseconds: 100_000_000) // 100ms
        #expect(controller.state == .error("Permission Denied"))

        controller.dismiss()
        #expect(controller.state == .idle)
    }

    @Test("New dictation clears existing error overlay state")
    @MainActor
    func newDictationClearsErrorState() {
        let controller = OverlayController()
        controller.update(state: .error("Previous error"))
        #expect(controller.state == .error("Previous error"))

        let startedAt = Date()
        controller.update(state: .recording(startedAt: startedAt, durationLimit: 120))
        #expect(controller.state == .recording(startedAt: startedAt, durationLimit: 120))
    }

    @Test("AppComposition wires coordinator transitions and errors to overlay")
    @MainActor
    func appCompositionWiresOverlayTransitions() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture()
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: "test-api-key")
        let hotkey = FakeHotkey()
        let overlay = OverlayController()

        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            delivery: FakeDelivery(),
            hotkey: hotkey,
            overlay: overlay
        )
        composition.start()

        // 1. Trigger hotkey -> Recording starts -> Overlay displays recording
        hotkey.fire()
        try await waitUntil {
            await composition.coordinator.state == .recording && overlay.state.isRecording
        }

        #expect(await composition.coordinator.state == .recording)
        #expect(overlay.state.isRecording)

        // 2. Trigger hotkey again -> Stops -> Transcribes -> Delivers -> Overlay displays .copied
        hotkey.fire()
        try await waitUntil {
            await composition.coordinator.state == .idle && overlay.state == .copied
        }

        #expect(await composition.coordinator.state == .idle)
        #expect(overlay.state == .copied)

        // 3. Deny microphone permission -> Trigger hotkey -> Overlay displays error
        await audioCapture.setPermissionGranted(false)
        hotkey.fire()
        try await waitUntil {
            overlay.state == .error("Microphone permission not granted")
        }

        #expect(await composition.coordinator.state == .idle)
        #expect(overlay.state == .error("Microphone permission not granted"))

        // 4. Grant permission and press again -> Overlay switches from error to recording
        await audioCapture.setPermissionGranted(true)
        hotkey.fire()
        try await waitUntil {
            await composition.coordinator.state == .recording && overlay.state.isRecording
        }

        #expect(await composition.coordinator.state == .recording)
        #expect(overlay.state.isRecording)
    }

    @Test("Continuous shortcut shows an untimed overlay and never requests the 120-second clock")
    @MainActor
    func continuousShortcutDoesNotUseDurationTimer() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture()
        let secrets = FakeSecrets(initialKey: "test-api-key")
        let clock = FakeClock()
        let hotkey = FakeHotkey()
        let overlay = OverlayController()
        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            secrets: secrets,
            hotkey: hotkey,
            overlay: overlay,
            clock: clock
        )
        composition.start()

        hotkey.fire(kind: .continuous)
        try await waitUntil {
            guard await composition.coordinator.state == .recording else { return false }
            if case .continuousRecording = overlay.state { return true }
            return false
        }

        #expect(overlay.state.isRecording)
        #expect(await clock.requestedDurations.isEmpty)
        await clock.fireAll()
        #expect(await composition.coordinator.state == .recording)
    }

    @Test("Continuous overlay shows silence countdown, transcription, and insertion")
    @MainActor
    func continuousOverlayShowsCycle() async throws {
        let audioCapture = FakeAudioCapture()
        let transcription = FakeTranscription()
        let hotkey = FakeHotkey()
        let overlay = OverlayController()
        let delivery = FakeDelivery(simulatedOutcome: .pasteRequested)
        let composition = AppComposition(
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: FakeSecrets(initialKey: "test-api-key"),
            delivery: delivery,
            hotkey: hotkey,
            overlay: overlay
        )
        composition.start()
        hotkey.fire(kind: .continuous)
        try await waitUntil {
            if case .continuousRecording = overlay.state { return true }
            return false
        }

        await audioCapture.simulatePower(level: -30, timestamp: 0)
        try await waitUntil {
            if case .continuousSpeaking = overlay.state { return true }
            return false
        }
        await audioCapture.simulatePower(level: -30, timestamp: 2)
        await audioCapture.simulatePower(level: -58, timestamp: 2)
        try await waitUntil {
            if case .continuousPausing = overlay.state { return true }
            return false
        }

        await audioCapture.simulatePower(level: -58, timestamp: 3.5)
        try await waitUntil {
            if case .continuousInserted = overlay.state { return true }
            return false
        }

        await audioCapture.simulatePower(level: -30, timestamp: 4)
        try await waitUntil {
            if case .continuousSpeaking = overlay.state { return true }
            return false
        }
        try await composition.shutdown()
    }

    @Test("AppComposition shows error pointing to Settings when API key is missing")
    @MainActor
    func appCompositionMissingApiKeyShowsSettingsError() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture()
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: nil)
        let hotkey = FakeHotkey()
        let overlay = OverlayController()

        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            hotkey: hotkey,
            overlay: overlay
        )
        composition.start()

        // Start recording
        hotkey.fire()
        try await waitUntil {
            await composition.coordinator.state == .recording && overlay.state.isRecording
        }

        // Stop recording -> triggers missing API key error
        hotkey.fire()
        try await waitUntil {
            overlay.state == .error("Please configure API key in Settings")
        }

        #expect(overlay.state == .error("Please configure API key in Settings"))
        #expect(await transcription.transcribeCount == 0)
    }

    @Test("AppComposition shows error overlay on generic toggle failure")
    @MainActor
    func appCompositionGenericToggleFailure() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture()
        let hotkey = FakeHotkey()
        let overlay = OverlayController()

        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            hotkey: hotkey,
            overlay: overlay
        )
        composition.start()

        // Configure audio capture to fail on start with a non-permission error
        await audioCapture.setNextStartFailure(.captureFailed)
        hotkey.fire()

        try await waitUntil {
            overlay.state == .error("Dictation toggle failed")
        }

        #expect(overlay.state == .error("Dictation toggle failed"))
    }

    @Test("AppComposition shows error overlay when shortcut registration fails")
    @MainActor
    func appCompositionShortcutRegistrationFailure() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture()
        let hotkey = FakeHotkey()
        hotkey.nextFailure = .registrationRefused(code: -9878)
        let overlay = OverlayController()

        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            hotkey: hotkey,
            overlay: overlay
        )
        composition.start()

        #expect(overlay.state == .error("Toggle shortcut unavailable"))
    }

    @Test("OverlayController positionPanel computes valid centered coordinates")
    @MainActor
    func overlayControllerPositionPanel() {
        let controller = OverlayController()
        controller.update(state: .recording(startedAt: Date(), durationLimit: 120))
        controller.positionPanel()

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let screenFrame = screen.visibleFrame
            let panelOrigin = controller.panel.frame.origin
            let panelSize = controller.panel.frame.size

            let expectedX = screenFrame.midX - (panelSize.width / 2)
            let expectedY = screenFrame.maxY - panelSize.height - 24

            #expect(abs(panelOrigin.x - expectedX) < 1.0)
            #expect(abs(panelOrigin.y - expectedY) < 1.0)
        }
    }

    private func waitUntil(timeout: TimeInterval = 1.0, condition: @MainActor () async -> Bool) async throws {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000) // 10ms
        }
        #expect(await condition(), "Condition not met within timeout")
    }

    @Test("Info.plist specifies LSUIElement as true (YES)")
    func infoPlistSpecifiesLSUIElement() throws {
        let infoPlistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/DictationKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Project root
            .appendingPathComponent("Resources/Info.plist")

        let data = try Data(contentsOf: infoPlistURL)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        #expect(plist?["LSUIElement"] as? Bool == true)
    }

    // MARK: - Story 1.9: OverlayView.formattedRemaining

    @Test("OverlayView.formattedRemaining renders a clamped m:ss countdown from startedAt plus the 120s cap")
    func formattedRemainingCountsDownAndClampsAtZero() {
        let startedAt = Date(timeIntervalSince1970: 1_000_000)

        #expect(OverlayView.formattedRemaining(startedAt: startedAt, now: startedAt) == "2:00")
        #expect(OverlayView.formattedRemaining(startedAt: startedAt, now: startedAt.addingTimeInterval(-10)) == "2:00")
        #expect(OverlayView.formattedRemaining(startedAt: startedAt, now: startedAt.addingTimeInterval(119)) == "0:01")
        #expect(OverlayView.formattedRemaining(startedAt: startedAt, now: startedAt.addingTimeInterval(120)) == "0:00")
        #expect(OverlayView.formattedRemaining(startedAt: startedAt, now: startedAt.addingTimeInterval(130)) == "0:00")
    }
}
