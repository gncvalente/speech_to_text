import AppKit
import Foundation
import Synchronization
import Testing

@testable import DictationAdapters
import DictationKit
@testable import SpeechToText

@Suite("Delivery", .serialized)
@MainActor
struct DeliveryTests {

    @Test("Repeatable stop-to-delivery benchmark",
          .enabled(if: ProcessInfo.processInfo.environment["RUN_DELIVERY_BENCHMARKS"] == "1"))
    func stopToDeliveryBenchmark() async throws {
        var samples: [UInt64] = []
        for _ in 0..<100 {
            let coordinator = DictationCoordinator(
                store: FakeStore(), audioCapture: FakeAudioCapture(), transcription: FakeTranscription(),
                secrets: FakeSecrets(initialKey: "benchmark"), delivery: FakeDelivery(), clock: FakeClock()
            )
            try await coordinator.toggle()
            let start = DispatchTime.now().uptimeNanoseconds
            try await coordinator.toggle()
            samples.append(DispatchTime.now().uptimeNanoseconds - start)
        }
        samples.sort()
        print("DELIVERY_BENCHMARK samples=100 stop_to_delivery_p50_ns=\(samples[50]) stop_to_delivery_p95_ns=\(samples[95])")
        #expect(samples.count == 100)
    }

    // MARK: - Unit Tests: PasteboardDelivery

    @Test("PasteboardDelivery places verbatim transcript onto pasteboard and returns .copied")
    @MainActor
    func pasteboardDeliveryWritesVerbatim() async {
        let pasteboard = NSPasteboard.withUniqueName()
        let delivery = PasteboardDelivery(pasteboard: pasteboard)
        let sampleText = "Ecco un testo italiano di prova con accenti: perché, caffè, è bellissimo!"
        let transcript = Transcript(id: DictationID(), text: sampleText)

        let outcome = await delivery.deliver(transcript)

        #expect(outcome == .copied)
        let clipboardContent = pasteboard.string(forType: .string)
        #expect(clipboardContent == sampleText)
    }

    @Test("PasteboardDelivery clears previous clipboard contents before setting transcript")
    @MainActor
    func pasteboardDeliveryClearsPreviousContents() async {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.setString("Vecchio contenuto da sovrascrivere", forType: .string)

        let delivery = PasteboardDelivery(pasteboard: pasteboard)
        let transcript = Transcript(id: DictationID(), text: "Nuovo testo trascritto")

        let outcome = await delivery.deliver(transcript)

        #expect(outcome == .copied)
        #expect(pasteboard.string(forType: .string) == "Nuovo testo trascritto")
    }

    @Test("PasteboardDelivery never trims, prefixes, or modifies whitespace and emojis")
    @MainActor
    func pasteboardDeliveryPreservesExactFormatting() async {
        let pasteboard = NSPasteboard.withUniqueName()
        let delivery = PasteboardDelivery(pasteboard: pasteboard)
        let complexText = "   Line 1 with spaces   \n\nLine 2 with emojis: 🎙️✨🚀\n\tTabbed line 3\n"
        let transcript = Transcript(id: DictationID(), text: complexText)

        let outcome = await delivery.deliver(transcript)

        #expect(outcome == .copied)
        #expect(pasteboard.string(forType: .string) == complexText)
    }

    // MARK: - Native paste policy and clipboard transaction

    private func makeDelivery(
        _ pasteboard: NSPasteboard,
        restoreDelay: Duration = .milliseconds(10),
        trusted: Bool = true,
        canPost: Bool = true,
        validator: @escaping @MainActor @Sendable (Any) -> Bool = { _ in true },
        poster: @escaping @MainActor @Sendable () -> Bool = { true },
        keyboardReady: @escaping @MainActor @Sendable () async -> Bool = { true }
    ) -> AXDelivery {
        AXDelivery(
            pasteboard: pasteboard, restoreDelay: restoreDelay,
            isAccessibilityTrusted: { trusted },
            canPostEvents: { canPost }, targetValidator: validator,
            pastePoster: poster, waitUntilKeyboardReady: keyboardReady
        )
    }

    private var target: InsertionTarget { InsertionTarget(payload: { "application" }) }
    private var transcript: Transcript { Transcript(id: DictationID(), text: "perché, caffè ☕\n") }

    @Test("Missing AX subrole and writable AXValue do not gate native paste")
    func incompleteAccessibilityMetadataAllowsPaste() {
        #expect(AXDelivery.allowsPaste(subrole: nil, enabled: nil))
        #expect(AXDelivery.allowsPaste(subrole: "AXUnknown", enabled: true))
        #expect(!AXDelivery.allowsPaste(subrole: "AXSecureTextField", enabled: true))
        #expect(!AXDelivery.allowsPaste(subrole: nil, enabled: false))
    }

    @Test("Successful request restores the previous clipboard after paste")
    func successfulPasteRestoresPreviousClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let text = transcript
        let calls = Mutex(0)
        let delivery = makeDelivery(board, poster: {
            #expect(board.string(forType: .string) == text.text)
            calls.withLock { $0 += 1 }
            return true
        })
        #expect(await delivery.deliver(text, target: target) == .pasteRequested)
        #expect(board.string(forType: .string) == text.text)
        try await Task.sleep(for: .milliseconds(50))
        #expect(board.string(forType: .string) == "old")
        #expect(calls.withLock { $0 } == 1)
        #expect(board.pasteboardItems?.first?.types.contains(AXDelivery.transientType) == false)
        #expect(delivery.lastFailure == nil)
    }

    @Test("Revoked Accessibility or event posting access preserves old clipboard",
          arguments: [(false, true), (true, false)])
    func permissionsPreserveClipboard(permissions: (Bool, Bool)) async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let count = board.changeCount
        let delivery = makeDelivery(board, trusted: permissions.0, canPost: permissions.1, poster: {
            Issue.record("No event should be sent without permission")
            return true
        })
        #expect(await delivery.deliver(transcript, target: target) == .notPasted)
        #expect(board.changeCount == count)
        #expect(board.string(forType: .string) == "old")
        #expect(delivery.lastFailure == (permissions.0 ? "event-posting-denied" : "accessibility-denied"))
        #expect(delivery.copyLastTranscript())
        #expect(board.string(forType: .string) == transcript.text)
    }

    @Test("Missing target preserves clipboard without choosing an unrelated app")
    func absentTarget() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let delivery = makeDelivery(board)
        #expect(await delivery.deliver(transcript, target: nil) == .notPasted)
        #expect(await delivery.deliver(transcript, target: InsertionTarget(payload: { nil })) == .notPasted)
        #expect(board.string(forType: .string) == "old")
    }

    @Test("A changed application or protected field prevents paste")
    func rejectedTarget() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let delivery = makeDelivery(board, validator: { _ in false }, poster: {
            Issue.record("Rejected target must never receive a paste")
            return true
        })
        #expect(await delivery.deliver(transcript, target: target) == .notPasted)
        #expect(board.string(forType: .string) == "old")
    }

    @Test("Failed event construction rolls back every clipboard item and type")
    func failureRestoresRichClipboard() async {
        let board = NSPasteboard.withUniqueName()
        let first = NSPasteboardItem()
        first.setString("first", forType: .string)
        first.setData(Data([1, 2, 3]), forType: .rtf)
        first.setData(Data(), forType: AXDelivery.transientType)
        let second = NSPasteboardItem()
        second.setString("second", forType: .string)
        board.writeObjects([first, second])
        let delivery = makeDelivery(board, poster: { false })
        #expect(await delivery.deliver(transcript, target: target) == .notPasted)
        let items = board.pasteboardItems ?? []
        #expect(items.count == 2)
        #expect(items.first?.string(forType: .string) == "first")
        #expect(items.first?.data(forType: .rtf) == Data([1, 2, 3]))
        #expect(items.first?.types.contains(AXDelivery.transientType) == true)
        #expect(items.last?.string(forType: .string) == "second")
    }

    @Test("An initially empty clipboard is restored to empty on failure")
    func failureRestoresEmptyClipboard() async {
        let board = NSPasteboard.withUniqueName()
        let delivery = makeDelivery(board, poster: { false })
        #expect(await delivery.deliver(transcript, target: target) == .notPasted)
        #expect(board.pasteboardItems?.isEmpty != false)
    }

    @Test("Failed paste does not overwrite a newer clipboard owner")
    func preserveConcurrentCopy() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let delivery = makeDelivery(board, poster: {
            board.clearContents()
            board.setString("new user copy", forType: .string)
            return false
        })
        #expect(await delivery.deliver(transcript, target: target) == .notPasted)
        #expect(board.string(forType: .string) == "new user copy")
    }

    @Test("Target changing after staging rolls back without sending events")
    func targetRevalidatedAfterStaging() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let validations = Mutex(0)
        let delivery = makeDelivery(board, validator: { _ in
            validations.withLock { $0 += 1; return $0 < 3 }
        }, poster: {
            Issue.record("No paste after target changes")
            return true
        })
        #expect(await delivery.deliver(transcript, target: target) == .notPasted)
        #expect(validations.withLock { $0 } == 3)
        #expect(board.string(forType: .string) == "old")
    }

    @Test("Keyboard wait precedes clipboard staging")
    func waitForShortcutRelease() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let delivery = makeDelivery(board, keyboardReady: {
            #expect(board.string(forType: .string) == "old")
            return false
        })
        #expect(await delivery.deliver(transcript, target: target) == .notPasted)
        #expect(board.string(forType: .string) == "old")
    }

    @Test("Clipboard copied while releasing shortcut becomes rollback baseline")
    func snapshotAfterKeyboardWait() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let delivery = makeDelivery(board, poster: { false }, keyboardReady: {
            board.clearContents()
            board.setString("during wait", forType: .string)
            return true
        })
        #expect(await delivery.deliver(transcript, target: target) == .notPasted)
        #expect(board.string(forType: .string) == "during wait")
    }

    @Test("Cancellation before delivery leaves clipboard untouched")
    func cancellationPreservesClipboard() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let delivery = makeDelivery(board, poster: {
            Issue.record("Cancelled work must not paste")
            return true
        })
        let text = transcript
        let destination = target
        let task = Task { @MainActor in await delivery.deliver(text, target: destination) }
        task.cancel()
        #expect(await task.value == .notPasted)
        #expect(board.string(forType: .string) == "old")
    }

    @Test("Successive pastes restore the original clipboard")
    func successivePastes() async throws {
        let board = NSPasteboard.withUniqueName()
        let delivery = makeDelivery(board)
        #expect(await delivery.deliver(Transcript(id: DictationID(), text: "first"), target: target) == .pasteRequested)
        #expect(await delivery.deliver(Transcript(id: DictationID(), text: "second"), target: target) == .pasteRequested)
        try await Task.sleep(for: .milliseconds(50))
        #expect(board.pasteboardItems?.isEmpty != false)
        board.clearContents()
        board.setString("user copy", forType: .string)
        #expect(delivery.copyLastTranscript())
        #expect(board.string(forType: .string) == "second")
    }

    @Test("Successive pastes wait for the previous clipboard transaction")
    func successivePastesWaitForClipboardRestoration() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let waitCalls = Mutex(0)
        let delivery = AXDelivery(
            pasteboard: board,
            restoreDelay: .milliseconds(100),
            isAccessibilityTrusted: { true },
            canPostEvents: { true },
            targetValidator: { _ in true },
            pastePoster: { true },
            waitUntilKeyboardReady: {
                let call = waitCalls.withLock { value in
                    value += 1
                    return value
                }
                if call == 2 { #expect(board.string(forType: .string) == "old") }
                return true
            }
        )

        #expect(await delivery.deliver(Transcript(id: DictationID(), text: "first"), target: target) == .pasteRequested)
        #expect(await delivery.deliver(Transcript(id: DictationID(), text: "second"), target: target) == .pasteRequested)
    }

    @Test("A subsequent failed paste restores the original clipboard")
    func successThenFailure() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let calls = Mutex(0)
        let delivery = makeDelivery(board, poster: { calls.withLock { $0 += 1; return $0 == 1 } })
        #expect(await delivery.deliver(Transcript(id: DictationID(), text: "first"), target: target) == .pasteRequested)
        #expect(await delivery.deliver(Transcript(id: DictationID(), text: "second"), target: target) == .notPasted)
        #expect(board.string(forType: .string) == "old")
        #expect(delivery.copyLastTranscript())
        #expect(board.string(forType: .string) == "second")
    }

    @Test("Snapshot budget overflow preserves the original large clipboard")
    func snapshotBudgets() async {
        let board = NSPasteboard.withUniqueName()
        let large = NSPasteboardItem()
        large.setData(Data(repeating: 1, count: AXDelivery.maximumSnapshotBytes + 1), forType: .init("public.data"))
        board.writeObjects([large])
        let count = board.changeCount
        let delivery = makeDelivery(board)
        #expect(await delivery.deliver(transcript, target: target) == .notPasted)
        #expect(delivery.lastFailure == "clipboard-cannot-be-preserved")
        #expect(board.changeCount == count)
        let manyTypes = NSPasteboardItem()
        for index in 0...AXDelivery.maximumSnapshotTypes {
            manyTypes.setData(Data([1]), forType: .init("test.type.\(index)"))
        }
        board.clearContents()
        board.writeObjects([manyTypes])
        #expect(AXDelivery.captureSnapshot(from: board) == nil)
    }

    @Test("Paste Last Transcript is unavailable before first delivery")
    func noTranscriptYet() {
        #expect(!makeDelivery(NSPasteboard.withUniqueName()).copyLastTranscript())
    }

    @Test("Paste Last Transcript inserts at the target and restores the clipboard")
    func pasteLastTranscriptRestoresClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let delivery = makeDelivery(board, poster: {
            #expect(board.string(forType: .string) == transcript.text)
            return true
        })

        #expect(await delivery.deliver(transcript, target: nil) == .notPasted)
        #expect(await delivery.pasteLastTranscript(target: target) == .pasteRequested)
        try await Task.sleep(for: .milliseconds(50))
        #expect(board.string(forType: .string) == "old")
    }

    @Test("Permission revoked while waiting for modifier release prevents staging")
    func permissionRevokedDuringWait() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let permission = Mutex(true)
        let delivery = AXDelivery(
            pasteboard: board, isAccessibilityTrusted: { true },
            canPostEvents: { permission.withLock { $0 } },
            targetValidator: { _ in true },
            pastePoster: { Issue.record("Revoked permission must not post"); return true },
            waitUntilKeyboardReady: { permission.withLock { $0 = false }; return true }
        )
        #expect(await delivery.deliver(transcript, target: target) == .notPasted)
        #expect(board.string(forType: .string) == "old")
    }

    @Test("A concurrent delivery cannot stage over a request waiting for keyboard release")
    func concurrentDelivery() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let gate = TranscriptionGate()
        let calls = Mutex(0)
        let delivery = makeDelivery(board, poster: { calls.withLock { $0 += 1 }; return true }, keyboardReady: {
            await gate.arriveAndWait()
            return true
        })
        let destination = target
        let first = Task { await delivery.deliver(Transcript(id: DictationID(), text: "first"), target: destination) }
        await gate.waitForArrival()
        #expect(await delivery.deliver(Transcript(id: DictationID(), text: "second"), target: target) == .notPasted)
        #expect(board.string(forType: .string) == "old")
        await gate.release()
        #expect(await first.value == .pasteRequested)
        #expect(calls.withLock { $0 } == 1)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(board.string(forType: .string) == "old")
        #expect(delivery.copyLastTranscript())
        #expect(board.string(forType: .string) == "second")
    }

    @Test("Cancellation during keyboard wait prevents staging and posting")
    func cancelledDuringWait() async {
        let board = NSPasteboard.withUniqueName()
        board.setString("old", forType: .string)
        let gate = TranscriptionGate()
        let delivery = makeDelivery(board, poster: {
            Issue.record("Cancelled delivery must not post")
            return true
        }, keyboardReady: { await gate.arriveAndWait(); return true })
        let destination = target
        let text = transcript
        let task = Task { await delivery.deliver(text, target: destination) }
        await gate.waitForArrival()
        task.cancel()
        await gate.release()
        #expect(await task.value == .notPasted)
        #expect(board.string(forType: .string) == "old")
    }

    // MARK: - Unit Tests: FakeDelivery

    @Test("FakeDelivery captures delivered transcripts and returns configured outcome")
    func fakeDeliveryCapturesTranscripts() async {
        let fakeDelivery = FakeDelivery(simulatedOutcome: .copied)
        let id1 = DictationID()
        let id2 = DictationID()
        let t1 = Transcript(id: id1, text: "Primo transcript")
        let t2 = Transcript(id: id2, text: "Secondo transcript")

        let out1 = await fakeDelivery.deliver(t1)
        #expect(out1 == .copied)
        #expect(await fakeDelivery.deliveryCount == 1)
        #expect(await fakeDelivery.lastDeliveredTranscript?.text == "Primo transcript")

        await fakeDelivery.setSimulatedOutcome(.pasteRequested)
        let out2 = await fakeDelivery.deliver(t2)
        #expect(out2 == .pasteRequested)
        #expect(await fakeDelivery.deliveryCount == 2)
        #expect(await fakeDelivery.lastDeliveredTranscript?.text == "Secondo transcript")
        #expect(await fakeDelivery.deliveredTranscripts.map(\.text) == ["Primo transcript", "Secondo transcript"])
    }

    // MARK: - Unit Tests: Coordinator Delivery Orchestration

    @Test("Coordinator delivers transcript on successful transcription and updates store")
    func coordinatorDeliversTranscriptOnSuccess() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture()
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: "gsk_valid_key")
        let delivery = FakeDelivery()

        let coordinator = DictationCoordinator(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            delivery: delivery,
            clock: FakeClock()
        )

        // Start recording
        try await coordinator.toggle()
        let id = await coordinator.current!.id
        await store.addClipFile("\(id.stringValue).m4a")

        let expectedTranscript = Transcript(id: id, text: "Trascrizione completata con successo.")
        await transcription.setNextTranscript(expectedTranscript)

        // Stop recording -> triggers transcription and delivery
        try await coordinator.toggle()

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await coordinator.lastDeliveryOutcome == .copied)

        // Delivered to port
        #expect(await delivery.deliveryCount == 1)
        #expect(await delivery.lastDeliveredTranscript?.id == id)
        #expect(await delivery.lastDeliveredTranscript?.text == "Trascrizione completata con successo.")

        // Persisted in store
        let saved = try await store.fetch(id: id)
        #expect(saved != nil)
        #expect(saved?.transcript == "Trascrizione completata con successo.")
        #expect(saved?.failureReason == nil)

        // Audio clip file unlinked in store on success (AR-10, AD-7, FR-14)
        #expect(await !store.existingClipFiles().contains("\(id.stringValue).m4a"))
    }

    // MARK: - End-to-End Loop Test (Offline, Unpermitted, Silent)

    @Test("End-to-end full loop: toggle start -> record -> toggle stop -> transcribe -> deliver to clipboard -> overlay copied -> auto-dismiss")
    @MainActor
    func fullEndToEndDictationDeliveryLoop() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(simulatedDuration: 2.5)
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: "gsk_test_e2e_key")
        let delivery = FakeDelivery()
        let hotkey = FakeHotkey()
        let overlay = OverlayController()
        overlay.autoDismissDuration = 0.4 // Allow assertions to run before auto-dismissal

        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            delivery: delivery,
            hotkey: hotkey,
            overlay: overlay
        )
        composition.start()

        // Step 1: User toggles shortcut to start dictation
        hotkey.fire()
        try await waitUntil {
            await composition.coordinator.state == .recording && overlay.state.isRecording
        }

        #expect(await composition.coordinator.state == .recording)
        #expect(overlay.state.isRecording)
        let dictationID = await composition.coordinator.current!.id
        await store.addClipFile("\(dictationID.stringValue).m4a")

        let expectedText = "La trascrizione arriva direttamente negli appunti di sistema."
        await transcription.setNextTranscript(Transcript(id: dictationID, text: expectedText))

        // Step 2: User toggles shortcut again to stop dictation
        hotkey.fire()

        // Wait for delivery and overlay .copied state
        try await waitUntil {
            overlay.state == .copied
        }

        #expect(overlay.state == .copied)
        #expect(await composition.coordinator.state == .idle)
        #expect(await delivery.deliveryCount == 1)
        #expect(await delivery.lastDeliveredTranscript?.text == expectedText)

        // Verify DB contains transcript and clip is unlinked
        let saved = try await store.fetch(id: dictationID)
        #expect(saved?.transcript == expectedText)
        #expect(await !store.existingClipFiles().contains("\(dictationID.stringValue).m4a"))

        // Step 3: Overlay auto-dismisses after duration to .idle
        try await waitUntil(timeout: 1.0) {
            overlay.state == .idle
        }
        #expect(overlay.state == .idle)
    }

    @Test("End-to-end full loop: toggle start -> record -> toggle stop with target -> transcribe -> deliver to element -> overlay inserted -> auto-dismiss")
    @MainActor
    func fullEndToEndDictationInsertedLoop() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(simulatedDuration: 2.0)
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: "gsk_test_e2e_key")
        let delivery = FakeDelivery(simulatedOutcome: .pasteRequested)
        let hotkey = FakeHotkey()
        let overlay = OverlayController()
        overlay.autoDismissDuration = 0.4

        let mockTarget = InsertionTarget(id: UUID(), payload: { "active_field" })
        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            delivery: delivery,
            hotkey: hotkey,
            overlay: overlay,
            targetProvider: { mockTarget }
        )
        composition.start()

        // Step 1: User toggles shortcut to start dictation
        hotkey.fire()
        try await waitUntil {
            await composition.coordinator.state == .recording && overlay.state.isRecording
        }

        let dictationID = await composition.coordinator.current!.id
        await store.addClipFile("\(dictationID.stringValue).m4a")

        let expectedText = "Questo testo è inserito direttamente nel cursore dell'app attiva."
        await transcription.setNextTranscript(Transcript(id: dictationID, text: expectedText))

        // Step 2: User toggles shortcut again to stop dictation
        hotkey.fire()

        // Wait for delivery and overlay .pasteRequested state
        try await waitUntil {
            overlay.state == .pasteRequested
        }

        #expect(overlay.state == .pasteRequested)
        #expect(overlay.state.isPasteRequested == true)
        #expect(overlay.state.autoDismisses == true)
        #expect(await composition.coordinator.state == .idle)
        #expect(await composition.coordinator.lastDeliveryOutcome == .pasteRequested)
        #expect(await delivery.deliveryCount == 1)
        #expect(await delivery.lastDeliveredTranscript?.text == expectedText)
        #expect(await delivery.lastDeliveredTarget?.id == mockTarget.id)

        // Step 3: Overlay auto-dismisses after duration to .idle
        try await waitUntil(timeout: 1.0) {
            overlay.state == .idle
        }
        #expect(overlay.state == .idle)
    }

    @Test("Failed paste preserves clipboard, saves transcript, and offers manual recovery")
    @MainActor
    func fullEndToEndDictationFallbackLoop() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(simulatedDuration: 1.8)
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: "gsk_test_e2e_key")
        let isolatedPasteboard = NSPasteboard.withUniqueName()
        isolatedPasteboard.setString("previous copy", forType: .string)
        let axDelivery = AXDelivery(
            pasteboard: isolatedPasteboard,
            isAccessibilityTrusted: { true },
            canPostEvents: { true },
            targetValidator: { _ in true }, // Refuses attribute insertion
            pastePoster: { false }, // Simulates paste synthesis unavailable/refused
            waitUntilKeyboardReady: { true }
        )
        let hotkey = FakeHotkey()
        let overlay = OverlayController()
        overlay.autoDismissDuration = 0.4

        let mockTarget = InsertionTarget(id: UUID(), payload: { "refusing_input_element" })
        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            delivery: axDelivery,
            hotkey: hotkey,
            overlay: overlay,
            targetProvider: { mockTarget }
        )
        composition.start()

        // Start dictation
        hotkey.fire()
        try await waitUntil {
            await composition.coordinator.state == .recording && overlay.state.isRecording
        }

        let dictationID = await composition.coordinator.current!.id
        await store.addClipFile("\(dictationID.stringValue).m4a")

        let expectedText = "Testo di fallback che deve finire negli appunti e su database."
        await transcription.setNextTranscript(Transcript(id: dictationID, text: expectedText))

        // Stop dictation
        hotkey.fire()

        // Wait for delivery to complete and overlay .copied to show
        try await waitUntil {
            overlay.state == .error("Paste not sent; use Paste Last Transcript in the menu")
        }

        #expect(overlay.state == .error("Paste not sent; use Paste Last Transcript in the menu"))
        #expect(overlay.state.isPasteRequested == false)
        #expect(await composition.coordinator.state == .idle)
        #expect(await composition.coordinator.lastDeliveryOutcome == .notPasted)
        #expect(isolatedPasteboard.string(forType: .string) == "previous copy")
        #expect(composition.status.hasLastTranscript)
        #expect(axDelivery.copyLastTranscript())
        #expect(isolatedPasteboard.string(forType: .string) == expectedText)

        // Verify DB contains transcript and audio clip file is unlinked
        let saved = try await store.fetch(id: dictationID)
        #expect(saved != nil)
        #expect(saved?.transcript == expectedText)
        #expect(saved?.failureReason == nil)
        #expect(await !store.existingClipFiles().contains("\(dictationID.stringValue).m4a"))

        // An unsent paste remains visible until the next action.
        #expect(!overlay.state.autoDismisses)
    }

    @Test("Rapid toggle while overlay shows .copied immediately starts new recording")
    @MainActor
    func rapidToggleDismissesCopiedAndStartsRecording() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture()
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: "gsk_test_key")
        let delivery = FakeDelivery()
        let hotkey = FakeHotkey()
        let overlay = OverlayController()
        overlay.autoDismissDuration = 5.0 // Long dismiss duration

        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            delivery: delivery,
            hotkey: hotkey,
            overlay: overlay
        )
        composition.start()

        // First dictation
        hotkey.fire()
        try await waitUntil { await composition.coordinator.state == .recording }
        let id1 = await composition.coordinator.current!.id
        await store.addClipFile("\(id1.stringValue).m4a")
        await transcription.setNextTranscript(Transcript(id: id1, text: "Primo"))
        hotkey.fire()

        try await waitUntil { overlay.state == .copied }
        #expect(overlay.state == .copied)

        // Rapid shortcut toggle while .copied is visible
        hotkey.fire()
        try await waitUntil {
            await composition.coordinator.state == .recording && overlay.state.isRecording
        }

        #expect(await composition.coordinator.state == .recording)
        #expect(overlay.state.isRecording)
    }

    // MARK: - Story 1.9: Timer-driven automatic stop, end to end

    @Test("Timer-driven end-to-end: the duration timer firing shows .timeLimitReached, then resolves to .copied — never stuck")
    @MainActor
    func timerDrivenAutomaticStopResolvesToCopied() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(simulatedDuration: 2.5)
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: "gsk_test_timer_key")
        let delivery = FakeDelivery()
        let hotkey = FakeHotkey()
        let overlay = OverlayController()
        let clock = FakeClock()

        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            delivery: delivery,
            hotkey: hotkey,
            overlay: overlay,
            clock: clock
        )
        composition.start()

        hotkey.fire()
        try await waitUntil {
            await composition.coordinator.state == .recording && overlay.state.isRecording
        }

        let dictationID = await composition.coordinator.current!.id
        await store.addClipFile("\(dictationID.stringValue).m4a")
        let expectedText = "Trascrizione avvenuta dopo lo stop automatico."
        await transcription.setNextTranscript(Transcript(id: dictationID, text: expectedText))

        // Gate transcription so it stays in flight until the test has
        // verified the .timeLimitReached overlay state, exactly as a real
        // network round trip would leave it in flight for a while.
        let gate = TranscriptionGate()
        await transcription.setOnTranscribe { await gate.arriveAndWait() }

        try await waitUntil {
            await clock.requestedDurations.contains(DictationCoordinator.maxRecordingDuration)
        }
        await clock.fireAll()

        await gate.waitForArrival()
        try await waitUntil {
            overlay.state.isTimeLimitReached
        }
        #expect(overlay.state.isTimeLimitReached)
        #expect(await composition.coordinator.lastStopReason == .durationLimitReached)

        await gate.release()

        try await waitUntil {
            overlay.state == .copied
        }

        #expect(overlay.state == .copied)
        #expect(await composition.coordinator.state == .idle)
        #expect(await delivery.deliveryCount == 1)
        #expect(await delivery.lastDeliveredTranscript?.text == expectedText)
    }

    @Test("Timer-driven end-to-end: a transcription failure after the automatic stop resolves to .error — never stuck on .timeLimitReached")
    @MainActor
    func timerDrivenAutomaticStopResolvesToErrorOnTranscriptionFailure() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(simulatedDuration: 2.5)
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: "gsk_test_timer_key")
        let delivery = FakeDelivery()
        let hotkey = FakeHotkey()
        let overlay = OverlayController()
        let clock = FakeClock()

        let composition = AppComposition(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            delivery: delivery,
            hotkey: hotkey,
            overlay: overlay,
            clock: clock
        )
        composition.start()

        hotkey.fire()
        try await waitUntil {
            await composition.coordinator.state == .recording && overlay.state.isRecording
        }

        let dictationID = await composition.coordinator.current!.id
        await store.addClipFile("\(dictationID.stringValue).m4a")
        await transcription.setNextFailure(.network)

        let gate = TranscriptionGate()
        await transcription.setOnTranscribe { await gate.arriveAndWait() }

        try await waitUntil {
            await clock.requestedDurations.contains(DictationCoordinator.maxRecordingDuration)
        }
        await clock.fireAll()

        await gate.waitForArrival()
        try await waitUntil {
            overlay.state.isTimeLimitReached
        }
        #expect(overlay.state.isTimeLimitReached)

        await gate.release()

        try await waitUntil {
            overlay.state == .error("Network connection error")
        }

        #expect(overlay.state == .error("Network connection error"))
        #expect(await composition.coordinator.state == .idle)
        #expect(await composition.coordinator.lastStopReason == .durationLimitReached)
    }

    private func waitUntil(timeout: TimeInterval = 1.0, condition: @MainActor () async -> Bool) async throws {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000) // 10ms
        }
        #expect(await condition(), "Condition not met within timeout")
    }
}

/// A one-shot gate that pauses a fake adapter's async operation until the
/// test explicitly releases it, so an in-flight state (like `.timeLimitReached`
/// while transcription is still running) is observable deterministically
/// instead of racing a fast, synchronous fake to completion.
private actor TranscriptionGate {
    private var arrivedContinuation: CheckedContinuation<Void, Never>?
    private var hasArrived = false
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var isReleased = false

    /// Called from inside the gated operation: signals arrival, then
    /// suspends until `release()` is called.
    func arriveAndWait() async {
        hasArrived = true
        arrivedContinuation?.resume()
        arrivedContinuation = nil

        guard !isReleased else { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    /// Called from the test: suspends until `arriveAndWait()` has been entered.
    func waitForArrival() async {
        guard !hasArrived else { return }
        await withCheckedContinuation { arrivedContinuation = $0 }
    }

    /// Called from the test: releases a call currently suspended in `arriveAndWait()`.
    func release() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}
