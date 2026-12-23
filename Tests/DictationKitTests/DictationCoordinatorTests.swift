import Foundation
import Synchronization
import Testing

import DictationKit

@Suite("DictationCoordinator")
struct DictationCoordinatorTests {

    /// Drains current values from the newest-only compatibility stream.
    private func collect(
        _ stream: AsyncStream<DictationState>,
        count: Int
    ) async -> [DictationState] {
        var collected: [DictationState] = []
        guard count > 0 else { return collected }
        for await state in stream {
            collected.append(state)
            if collected.count == count { break }
        }
        return collected
    }

    private func makeCoordinator(
        store: FakeStore = FakeStore(),
        audioCapture: FakeAudioCapture = FakeAudioCapture(),
        transcription: FakeTranscription = FakeTranscription(),
        secrets: FakeSecrets = FakeSecrets(initialKey: "gsk_test_key_123"),
        delivery: FakeDelivery = FakeDelivery(),
        clock: FakeClock = FakeClock(),
        textGeneration: FakeTextGeneration? = nil
    ) -> (FakeStore, FakeAudioCapture, FakeTranscription, FakeSecrets, FakeClock, DictationCoordinator) {
        let coordinator = DictationCoordinator(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            textGeneration: textGeneration,
            secrets: secrets,
            delivery: delivery,
            clock: clock
        )
        return (store, audioCapture, transcription, secrets, clock, coordinator)
    }

    @Test("Assisted dictation uses the five-minute limit and delivers generated text")
    func assistedDictationGeneratesAndDelivers() async throws {
        let generation = FakeTextGeneration()
        let delivery = FakeDelivery()
        let (_, _, _, _, clock, coordinator) = makeCoordinator(
            delivery: delivery,
            clock: FakeClock(),
            textGeneration: generation
        )
        let rules = [PromptRule(activationDescription: "Email", prompt: "Scrivi una email")]

        try await coordinator.toggleAssisted(rules: rules)
        for _ in 0..<100 where await clock.requestedDurations.isEmpty { await Task.yield() }
        #expect(await clock.requestedDurations == [300])

        try await coordinator.toggleAssisted(rules: rules)

        #expect(await generation.calls.count == 1)
        #expect(await generation.calls.first?.transcript == "Trascrizione di default")
        #expect(await generation.calls.first?.rules == rules)
        #expect(await delivery.lastDeliveredTranscript?.text == "Testo generato")
        #expect(await coordinator.state == .idle)
    }

    @Test("Assisted generation failure retains raw transcript and does not paste")
    func assistedGenerationFailureRetainsTranscript() async throws {
        let generation = FakeTextGeneration()
        await generation.setFailure(.timeout)
        let delivery = FakeDelivery()
        let (store, _, _, _, _, coordinator) = makeCoordinator(
            delivery: delivery,
            textGeneration: generation
        )

        try await coordinator.toggleAssisted(rules: PromptRule.defaults)
        let id = await coordinator.current!.id
        await #expect(throws: TextGenerationFailure.timeout) {
            try await coordinator.toggleAssisted(rules: PromptRule.defaults)
        }

        #expect(await delivery.deliveryCount == 0)
        #expect(try await store.fetch(id: id)?.transcript == "Trascrizione di default")
        #expect(try await store.fetch(id: id)?.failureReason?.contains("timed out") == true)
        #expect(await coordinator.lastTextGenerationFailure == .timeout)
    }

    @Test("A fresh coordinator is idle and owns no dictation")
    func freshCoordinatorIsIdle() async {
        let (_, _, _, _, _, coordinator) = makeCoordinator()
        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
    }

    @Test("One toggle starts recording")
    func oneToggleStartsRecording() async throws {
        let (_, _, _, _, _, coordinator) = makeCoordinator()

        try await coordinator.toggle()

        #expect(await coordinator.state == .recording)
        #expect(await coordinator.current?.state == .recording)
        #expect(await collect(coordinator.stateUpdates, count: 1) == [.recording])
    }

    @Test("A second toggle stops the dictation and returns to idle through transcribing")
    func secondToggleReturnsToIdle() async throws {
        let (_, _, _, _, _, coordinator) = makeCoordinator()

        try await coordinator.toggle()
        try await coordinator.toggle()

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await collect(coordinator.stateUpdates, count: 1) == [.idle])
    }

    /// Story 1.2 AC 6: two toggle messages delivered in rapid succession
    /// produce exactly one start and one stop.
    @Test("Two toggles delivered concurrently produce exactly one start and one stop")
    func concurrentTogglesProduceOneStartAndOneStop() async {
        let (_, _, _, _, _, coordinator) = makeCoordinator()

        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await coordinator.toggle() }
            group.addTask { try? await coordinator.toggle() }
        }

        #expect(await collect(coordinator.stateUpdates, count: 1) == [.idle])
        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
    }

    /// The other half of AC 6: no second dictation begins while one is running.
    @Test("A dictation already recording is never replaced by a new one")
    func recordingDictationIsNeverReplaced() async throws {
        let (_, audioCapture, _, _, _, coordinator) = makeCoordinator()

        try await coordinator.toggle()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { try? await coordinator.toggle() }
            }
        }

        #expect(await audioCapture.startCount == 1)
        #expect(await audioCapture.stopCount == 1)
        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
    }

    @Test("Toggle while state is .transcribing is safely ignored and does not trigger subsequent recording")
    func toggleWhileTranscribingIsIgnored() async throws {
        let (store, audioCapture, transcription, _, _, coordinator) = makeCoordinator()

        let (gateStream, gateContinuation) = AsyncStream<Void>.makeStream()
        var gateIterator = gateStream.makeAsyncIterator()

        await transcription.setOnTranscribe {
            // Coordinator is now inside transcription
            #expect(await coordinator.state == .transcribing)
            // Slipped toggle while transcribing: must be safely ignored
            try? await coordinator.toggle()
            #expect(await coordinator.state == .transcribing)
            gateContinuation.yield()
        }

        try await coordinator.toggle() // Start recording
        #expect(await coordinator.state == .recording)

        let stopTask = Task {
            try await coordinator.toggle() // Stop and transcribe
        }

        _ = await gateIterator.next()
        try await stopTask.value

        // After transcription finishes, coordinator must be idle and NOT have queued a new recording
        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await audioCapture.startCount == 1)
        #expect(await store.saveCount == 2) // 1 start + 1 complete
    }

    @Test("Each dictation is given a fresh identity generated in the core")
    func eachDictationGetsAFreshIdentity() async throws {
        let (_, _, _, _, _, coordinator) = makeCoordinator()

        try await coordinator.toggle()
        let first = await coordinator.current
        try await coordinator.toggle()
        try await coordinator.toggle()
        let second = await coordinator.current

        #expect(first != nil)
        #expect(second != nil)
        #expect(first?.id != second?.id)
    }

    @Test("A started dictation records when it started")
    func startedDictationRecordsItsStartInstant() async throws {
        let before = Date()
        let (_, _, _, _, _, coordinator) = makeCoordinator()

        try await coordinator.toggle()

        let startedAt = await coordinator.current?.startedAt
        #expect(startedAt != nil)
        #expect(startedAt! >= before)
        #expect(startedAt! <= Date())
    }

    @Test("Starting a dictation persists the record to the store before recording begins")
    func startPersistsDictationToStore() async throws {
        let (store, _, _, _, _, coordinator) = makeCoordinator()

        try await coordinator.toggle()

        let current = await coordinator.current
        #expect(current != nil)
        #expect(await store.saveCount == 1)

        let saved = await store.savedRecords()
        #expect(saved.count == 1)
        #expect(saved.first?.id == current?.id)
        #expect(saved.first?.state == .recording)
    }

    @Test("A storage failure during start prevents transitioning to recording")
    func storageFailureAbortsStart() async {
        let (store, audioCapture, _, _, _, coordinator) = makeCoordinator()
        await store.setNextFailure(.writeFailed)

        var iterator = coordinator.stateUpdates.makeAsyncIterator()

        await #expect(throws: StoreFailure.writeFailed) {
            try await coordinator.toggle()
        }

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await audioCapture.startCount == 0)
        #expect(await audioCapture.stopCount == 0)
        #expect(await audioCapture.isRecording == false)

        // Subsequent valid start emits .recording as its first event.
        try? await coordinator.toggle()
        #expect(await iterator.next() == .recording)
        #expect(await coordinator.state == .recording)
    }

    @Test("Both capture modes observe their committed owning row before creating audio", arguments: [false, true])
    func rowPrecedesCapture(continuous: Bool) async throws {
        let (store, audio, _, _, _, coordinator) = makeCoordinator()
        await audio.setOnStart { id in
            #expect(await store.saveCount == 1)
            #expect((try? await store.fetch(id: id)) != nil)
            await store.addClipFile("\(id.stringValue).m4a")
            #expect((try? await store.sweepOrphanedClips().isEmpty) == true)
        }
        if continuous { try await coordinator.toggleContinuous() }
        else { try await coordinator.toggle() }
        #expect(await audio.startCount == 1)
    }

    @Test("Storage retry preserves provider text and does not transcribe or deliver twice", arguments: [false, true])
    func failedFinalSaveRetainsText(continuous: Bool) async throws {
        let delivery = FakeDelivery()
        let (store, audio, provider, _, _, coordinator) = makeCoordinator(delivery: delivery)
        if continuous { try await coordinator.toggleContinuous() }
        else { try await coordinator.toggle() }
        let id = try #require(await coordinator.current?.id)
        await provider.setNextTranscript(Transcript(id: id, text: "Recovered text"))
        await store.setNextFailure(.writeFailed)
        await #expect(throws: StoreFailure.writeFailed) {
            if continuous { try await coordinator.toggleContinuous() }
            else { try await coordinator.toggle() }
        }
        #expect(await coordinator.current?.transcript == "Recovered text")
        #expect(await coordinator.current?.failureReason == nil)
        #expect(await coordinator.lastTranscriptionFailure == nil)
        #expect(await coordinator.lastStorageFailure == .writeFailed)
        try await coordinator.toggle()
        #expect(try await store.fetch(id: id)?.transcript == "Recovered text")
        #expect(await coordinator.current == nil)
        #expect(await coordinator.lastStorageFailure == nil)
        #expect(await provider.transcribeCount == 1)
        #expect(await audio.startCount == 1)
        #expect(await delivery.deliveredTranscripts.count == 1)
    }

    @Test("Failed short-clip deletion retains ownership and retries before another capture")
    func deletionFailureIsRecoverable() async throws {
        let (store, audio, _, _, _, coordinator) = makeCoordinator()
        try await coordinator.toggle()
        let id = try #require(await coordinator.current?.id)
        await audio.setSimulatedDuration(0.1)
        await store.setNextFailure(.cleanupFailed)
        await #expect(throws: StoreFailure.cleanupFailed) { try await coordinator.toggle() }
        #expect(await coordinator.current?.id == id)
        try await coordinator.toggle()
        #expect(try await store.fetch(id: id) == nil)
        #expect(await audio.startCount == 1)
    }

    @Test("Keychain errors remain local and keep retry audio", arguments: [false, true])
    func keychainFailureIsNotMissingKey(continuous: Bool) async throws {
        let (store, _, provider, secrets, _, coordinator) = makeCoordinator()
        if continuous { try await coordinator.toggleContinuous() }
        else { try await coordinator.toggle() }
        let id = try #require(await coordinator.current?.id)
        await secrets.setNextFailure(.readFailed)
        await #expect(throws: SecretsFailure.readFailed) {
            if continuous { try await coordinator.toggleContinuous() }
            else { try await coordinator.toggle() }
        }
        #expect(await coordinator.lastSecretsFailure == .readFailed)
        #expect(await coordinator.lastTranscriptionFailure == nil)
        #expect(await provider.transcribeCount == 0)
        let saved = try await store.fetch(id: id)
        #expect(saved?.failureReason == "Cannot read API key from Keychain")
        #expect(saved?.retryable == true)
    }

    @Test("Cancellation is persisted as interruption, never provider failure", arguments: [false, true])
    func cancellationIsNotProviderFailure(continuous: Bool) async throws {
        let (store, _, provider, _, _, coordinator) = makeCoordinator()
        if continuous { try await coordinator.toggleContinuous() }
        else { try await coordinator.toggle() }
        let id = try #require(await coordinator.current?.id)
        await provider.setSimulateCancellation(true)
        await #expect(throws: CancellationError.self) {
            if continuous { try await coordinator.toggleContinuous() }
            else { try await coordinator.toggle() }
        }
        #expect(await coordinator.lastTranscriptionFailure == nil)
        #expect(await coordinator.wasCancelled)
        #expect(try await store.fetch(id: id)?.failureReason == "Transcription interrupted")
    }

    @Test("Caller cancellation reaches the running provider task")
    func callerCancellationPropagates() async throws {
        let (_, _, provider, _, _, coordinator) = makeCoordinator()
        let gate = StopGate()
        await provider.setOnTranscribe { await gate.arriveAndWait() }
        try await coordinator.toggle()
        let task = Task { try await coordinator.toggle() }
        await gate.waitForArrival()
        task.cancel()
        await gate.release()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await coordinator.wasCancelled)
    }

    @Test("Terminal capture errors finalize automatically without another shortcut", arguments: [false, true])
    func terminalCaptureFailureStopsSession(continuous: Bool) async throws {
        let (store, audio, provider, _, _, coordinator) = makeCoordinator()
        var updates = coordinator.stateUpdates.makeAsyncIterator()
        if continuous { try await coordinator.toggleContinuous() }
        else { try await coordinator.toggle() }
        let id = try #require(await coordinator.current?.id)
        #expect(await updates.next() == .recording)
        await audio.simulateTerminalFailure()
        #expect(await updates.next() == .idle)
        #expect(await coordinator.lastError == .captureFailed)
        #expect(await coordinator.lastStopReason == .captureFailure)
        #expect(await provider.transcribeCount == 0)
        #expect(try await store.fetch(id: id) == nil)
    }

    @Test("Slow continuous processing does not stop an active continuous session")
    func continuousBacklogDoesNotStopCapture() async throws {
        let (store, audio, provider, _, _, coordinator) = makeCoordinator()
        let gate = StopGate()
        await provider.setOnTranscribe { await gate.arriveAndWait() }
        var updates = coordinator.stateUpdates.makeAsyncIterator()
        try await coordinator.toggleContinuous()
        let id = try #require(await coordinator.current?.id)
        #expect(await updates.next() == .recording)
        await store.addClipFile("\(id.stringValue)_chunk_0.m4a")
        await audio.simulateChunk()
        await gate.waitForArrival()
        for _ in 0...DictationCoordinator.maximumPendingChunks { await audio.simulateChunk() }
        #expect(await coordinator.pendingContinuousChunks > DictationCoordinator.maximumPendingChunks)
        #expect(await coordinator.recordedChunks.count <= DictationCoordinator.maximumPendingChunks)
        #expect(await audio.isRecording == true)
        await gate.release()
        try await coordinator.toggleContinuous()
        #expect(await updates.next() == .idle)
        let saved = try await store.fetch(id: id)
        #expect(saved?.failureReason == nil)
        #expect(saved?.transcript != nil)
        #expect(await provider.transcribeCount >= DictationCoordinator.maximumPendingChunks + 2)
    }

    @Test("Continuous dictation refreshes the target and delivers every chunk")
    func continuousDeliversEveryChunkToCurrentTarget() async throws {
        let audio = FakeAudioCapture()
        let delivery = FakeDelivery(simulatedOutcome: .pasteRequested)
        let targets = (0..<3).map { index in
            InsertionTarget(id: UUID(), payload: { "target-\(index)" })
        }
        let targetIndex = Mutex(0)
        let coordinator = DictationCoordinator(
            store: FakeStore(),
            audioCapture: audio,
            transcription: FakeTranscription(),
            secrets: FakeSecrets(initialKey: "key"),
            delivery: delivery,
            clock: FakeClock(),
            targetProvider: {
                let index = targetIndex.withLock { value in
                    defer { value += 1 }
                    return min(value, targets.count - 1)
                }
                return targets[index]
            }
        )

        try await coordinator.toggleContinuous()
        await audio.setSimulatedTrailingDuration(0.1)
        for _ in targets { await audio.simulateChunk() }
        try await coordinator.toggleContinuous()

        #expect(await delivery.deliveredTranscripts.count == targets.count)
        #expect(await delivery.deliveredTargets.map { $0?.id } == targets.map(\.id))
    }

    @Test("Terminal continuous capture failure retains completed text and its audio")
    func terminalFailureRetainsCompletedChunks() async throws {
        let (store, audio, provider, _, _, coordinator) = makeCoordinator()
        let gate = StopGate()
        await provider.setOnTranscribe { await gate.arriveAndWait() }
        var updates = coordinator.stateUpdates.makeAsyncIterator()
        try await coordinator.toggleContinuous()
        let id = try #require(await coordinator.current?.id)
        #expect(await updates.next() == .recording)
        await store.addClipFile("\(id.stringValue)_chunk_0.m4a")
        await audio.simulateChunk()
        await gate.waitForArrival()
        await audio.simulateTerminalFailure()
        #expect(await updates.next() == .transcribing)
        await gate.release()
        #expect(await updates.next() == .idle)
        let saved = try await store.fetch(id: id)
        #expect(saved?.transcript != nil)
        #expect(saved?.failureReason == "Audio capture failed")
        #expect(await store.existingClipFiles().contains("\(id.stringValue)_chunk_0.m4a"))
        #expect(await coordinator.lastTranscriptionFailure == nil)
    }

    @Test("Cancelling continuous stop cancels its single worker and leaves queued audio for recovery")
    func continuousCancellationReachesWorker() async throws {
        let (store, audio, provider, _, _, coordinator) = makeCoordinator()
        let gate = StopGate()
        await provider.setOnTranscribe { await gate.arriveAndWait() }
        var updates = coordinator.stateUpdates.makeAsyncIterator()
        try await coordinator.toggleContinuous()
        let id = try #require(await coordinator.current?.id)
        #expect(await updates.next() == .recording)
        await audio.simulateChunk()
        await gate.waitForArrival()
        await audio.simulateChunk()
        let stop = Task { try await coordinator.toggleContinuous() }
        #expect(await updates.next() == .transcribing)
        stop.cancel()
        await gate.release()
        await #expect(throws: CancellationError.self) { try await stop.value }
        #expect(await coordinator.wasCancelled)
        #expect(await provider.transcribeCount == 1)
        #expect(await coordinator.pendingContinuousChunks == 0)
        #expect(try await store.fetch(id: id)?.failureReason == "Transcription interrupted")
    }

    @Test("Successful transcription updates store with transcript and deletes audio clip")
    func successfulTranscriptionLifecycle() async throws {
        let (store, _, transcription, _, _, coordinator) = makeCoordinator()

        try await coordinator.toggle()
        let currentID = await coordinator.current!.id

        // Store simulates existing audio clip
        await store.addClipFile("\(currentID.stringValue).m4a")
        #expect(await store.existingClipFiles().contains("\(currentID.stringValue).m4a"))

        await transcription.setNextTranscript(Transcript(id: currentID, text: "Trascrizione avvenuta con successo."))

        try await coordinator.toggle()

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)

        let saved = try await store.fetch(id: currentID)
        #expect(saved != nil)
        #expect(saved?.transcript == "Trascrizione avvenuta con successo.")
        #expect(saved?.failureReason == nil)
        #expect(saved?.retryable == true)

        // Audio clip file must be removed on success (AR-10, AD-7, FR-14)
        #expect(await !store.existingClipFiles().contains("\(currentID.stringValue).m4a"))
    }

    @Test("Missing API key aborts before transcription and retains audio clip")
    func missingApiKeyRetainsAudio() async throws {
        let (store, _, transcription, secrets, _, coordinator) = makeCoordinator()
        await secrets.setAPIKey(nil)

        try await coordinator.toggle()
        let currentID = await coordinator.current!.id
        await store.addClipFile("\(currentID.stringValue).m4a")

        do {
            try await coordinator.toggle()
            Issue.record("Expected TranscriptionFailure.account")
        } catch let failure as TranscriptionFailure {
            if case .account(let reason) = failure {
                #expect(reason.contains("Settings") || reason.contains("API key"))
            } else {
                Issue.record("Expected .account, got \(failure)")
            }
        }

        #expect(await transcription.transcribeCount == 0) // No network request issued (FR-5)
        #expect(await coordinator.state == .idle)

        let saved = try await store.fetch(id: currentID)
        #expect(saved != nil)
        #expect(saved?.transcript == nil)
        #expect(saved?.failureReason == "No API key configured in Settings")
        #expect(saved?.retryable == true) // Missing key is retryable

        // Audio clip file is preserved on failure (AD-8, FR-14)
        #expect(await store.existingClipFiles().contains("\(currentID.stringValue).m4a"))
    }

    @Test("Unprocessable transcription failure writes retryable = false and retains audio clip")
    func unprocessableFailureRetainsAudioNonRetryable() async throws {
        let (store, _, transcription, _, _, coordinator) = makeCoordinator()

        try await coordinator.toggle()
        let currentID = await coordinator.current!.id
        await store.addClipFile("\(currentID.stringValue).m4a")

        await transcription.setNextFailure(.unprocessable(reason: "Corrupted audio container"))

        do {
            try await coordinator.toggle()
            Issue.record("Expected unprocessable failure")
        } catch let failure as TranscriptionFailure {
            if case .unprocessable(let reason) = failure {
                #expect(reason.contains("Corrupted"))
            } else {
                Issue.record("Expected .unprocessable, got \(failure)")
            }
        }

        #expect(await coordinator.state == .idle)

        let saved = try await store.fetch(id: currentID)
        #expect(saved != nil)
        #expect(saved?.transcript == nil)
        #expect(saved?.failureReason == "Audio unprocessable: Corrupted audio container")
        #expect(saved?.retryable == false) // Only unprocessable is retryable = false (AD-8)

        // Audio clip file is preserved
        #expect(await store.existingClipFiles().contains("\(currentID.stringValue).m4a"))
    }

    @Test("Network transcription failure writes retryable = true and retains audio clip")
    func networkFailureRetainsAudioRetryable() async throws {
        let (store, _, transcription, _, _, coordinator) = makeCoordinator()

        try await coordinator.toggle()
        let currentID = await coordinator.current!.id
        await store.addClipFile("\(currentID.stringValue).m4a")

        await transcription.setNextFailure(.network)

        do {
            try await coordinator.toggle()
            Issue.record("Expected network failure")
        } catch let failure as TranscriptionFailure {
            #expect(failure == .network)
        }

        #expect(await coordinator.state == .idle)

        let saved = try await store.fetch(id: currentID)
        #expect(saved != nil)
        #expect(saved?.transcript == nil)
        #expect(saved?.failureReason == "Network connection error")
        #expect(saved?.retryable == true) // Network is retryable

        // Audio clip file is preserved
        #expect(await store.existingClipFiles().contains("\(currentID.stringValue).m4a"))
    }

    // MARK: - Story 1.9: 120-second duration cap

    @Test("Firing the duration timer while recording stops the dictation automatically and transcribes the audio captured so far")
    func durationTimerFiringStopsRecordingAutomatically() async throws {
        let (store, _, transcription, _, clock, coordinator) = makeCoordinator()
        var transitions = coordinator.stateUpdates.makeAsyncIterator()

        try await coordinator.toggle()
        #expect(await transitions.next() == .recording)

        let currentID = await coordinator.current!.id
        await store.addClipFile("\(currentID.stringValue).m4a")
        await transcription.setNextTranscript(Transcript(id: currentID, text: "Auto-stopped transcript"))

        #expect(await clock.requestedDurations == [DictationCoordinator.maxRecordingDuration])

        await clock.fireAll()

        #expect(await transitions.next() == .transcribing)
        #expect(await coordinator.lastStopReason == .durationLimitReached)
        #expect(await transitions.next() == .idle)

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await transcription.transcribeCount == 1)

        let saved = try await store.fetch(id: currentID)
        #expect(saved?.transcript == "Auto-stopped transcript")
    }

    @Test("A manual stop before the duration timer fires cancels it, and firing it afterward produces no further transition")
    func manualStopCancelsDurationTimer() async throws {
        let (store, _, transcription, _, clock, coordinator) = makeCoordinator()
        var transitions = coordinator.stateUpdates.makeAsyncIterator()

        try await coordinator.toggle()
        #expect(await transitions.next() == .recording)

        try await coordinator.toggle() // manual stop, well before the 120s cap
        #expect(await coordinator.lastStopReason == .manual)
        #expect(await transitions.next() == .idle)

        for _ in 0..<100 where await clock.pendingSleepCount != 0 {
            await Task.yield()
        }
        #expect(await clock.pendingSleepCount == 0)

        let saveCountBeforeFire = await store.saveCount
        let transcribeCountBeforeFire = await transcription.transcribeCount

        // The pending timer was cancelled by the manual stop; resolving it
        // now (as the real clock eventually would have) must produce no
        // further transition and no further side effect.
        await clock.fireAll()
        try await Task.sleep(nanoseconds: 50_000_000) // 50ms bounded settle time, not a 120s wait

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await store.saveCount == saveCountBeforeFire)
        #expect(await transcription.transcribeCount == transcribeCountBeforeFire)
    }

    @Test("Starting a dictation requests exactly one 120-second duration timer")
    func startingADictationRequestsOneDurationTimer() async throws {
        let (_, _, _, _, clock, coordinator) = makeCoordinator()

        try await coordinator.toggle()

        #expect(await clock.requestedDurations == [DictationCoordinator.maxRecordingDuration])
    }

    @Test("A second dictation started after the first resolves gets its own independent duration timer")
    func secondDictationGetsIndependentDurationTimer() async throws {
        let (store, _, transcription, _, clock, coordinator) = makeCoordinator()
        var transitions = coordinator.stateUpdates.makeAsyncIterator()

        // First dictation: manual start/stop, well before any cap.
        try await coordinator.toggle()
        #expect(await transitions.next() == .recording)
        try await coordinator.toggle()
        #expect(await transitions.next() == .idle)

        // Second dictation.
        try await coordinator.toggle()
        #expect(await transitions.next() == .recording)
        let secondID = await coordinator.current!.id
        await store.addClipFile("\(secondID.stringValue).m4a")
        await transcription.setNextTranscript(Transcript(id: secondID, text: "Second dictation transcript"))

        #expect(await clock.requestedDurations == [
            DictationCoordinator.maxRecordingDuration,
            DictationCoordinator.maxRecordingDuration
        ])

        // Firing every pending timer must affect only the second (currently
        // recording) dictation; the first one's already-finished timer
        // leftover state must never resurrect or double-stop it.
        await clock.fireAll()

        #expect(await transitions.next() == .transcribing)
        #expect(await coordinator.lastStopReason == .durationLimitReached)
        #expect(await transitions.next() == .idle)

        #expect(await coordinator.state == .idle)
        let saved = try await store.fetch(id: secondID)
        #expect(saved?.transcript == "Second dictation transcript")
    }

    @Test("A manual toggle queued during automatic finalization cannot start a replacement dictation")
    func overlappingExpiryAndManualToggleStopExactlyOnce() async throws {
        let audioCapture = FakeAudioCapture()
        let clock = FakeClock()
        let (_, _, _, _, _, coordinator) = makeCoordinator(audioCapture: audioCapture, clock: clock)
        let gate = StopGate()
        await audioCapture.setOnStop { await gate.arriveAndWait() }

        try await coordinator.toggle()
        await clock.fireAll()
        await gate.waitForArrival()

        let manualToggle = Task { try await coordinator.toggle() }
        await gate.release()
        try await manualToggle.value

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await audioCapture.startCount == 1)
        #expect(await audioCapture.stopCount == 1)
    }

    // MARK: - Story 5.1: Mutual Exclusivity and Dual Hotkey Coordination

    @Test("toggleContinuous while standard recording is active is ignored and does not disrupt session")
    func continuousToggleWhileStandardRecordingIsIgnored() async throws {
        let (_, audioCapture, _, _, _, coordinator) = makeCoordinator()
        var transitions = coordinator.stateUpdates.makeAsyncIterator()

        // Start standard recording
        try await coordinator.toggle()
        #expect(await transitions.next() == .recording)
        #expect(await coordinator.state == .recording)
        #expect(await coordinator.activeMode == .standard)

        let standardDictationID = await coordinator.current?.id

        // Attempt continuous toggle while standard recording is active
        try await coordinator.toggleContinuous()

        // Standard recording must remain intact
        #expect(await coordinator.state == .recording)
        #expect(await coordinator.activeMode == .standard)
        #expect(await coordinator.current?.id == standardDictationID)
        #expect(await audioCapture.startCount == 1)
        #expect(await audioCapture.stopCount == 0)

        // Stopping via standard toggle works normally
        try await coordinator.toggle()
        #expect(await transitions.next() == .idle)
        #expect(await coordinator.state == .idle)
        #expect(await coordinator.activeMode == nil)
    }

    @Test("toggle while continuous recording is active is ignored and does not disrupt session")
    func standardToggleWhileContinuousRecordingIsIgnored() async throws {
        let (_, audioCapture, _, _, _, coordinator) = makeCoordinator()
        var transitions = coordinator.stateUpdates.makeAsyncIterator()

        // Start continuous recording
        try await coordinator.toggleContinuous()
        #expect(await transitions.next() == .recording)
        #expect(await coordinator.state == .recording)
        #expect(await coordinator.activeMode == .continuous)

        let continuousDictationID = await coordinator.current?.id

        // Attempt standard toggle while continuous recording is active
        try await coordinator.toggle()

        // Continuous recording must remain intact
        #expect(await coordinator.state == .recording)
        #expect(await coordinator.activeMode == .continuous)
        #expect(await coordinator.current?.id == continuousDictationID)
        #expect(await audioCapture.startCount == 1)
        #expect(await audioCapture.stopCount == 0)

        // Stopping via continuous toggle works normally
        try await coordinator.toggleContinuous()
        #expect(await transitions.next() == .idle)
        #expect(await coordinator.state == .idle)
        #expect(await coordinator.activeMode == nil)
    }

    @Test("Coordinator activeMode lifecycle: nil -> mode -> nil")
    func activeModeLifecycle() async throws {
        let (_, _, _, _, _, coordinator) = makeCoordinator()
        #expect(await coordinator.activeMode == nil)

        try await coordinator.toggle()
        #expect(await coordinator.activeMode == .standard)

        try await coordinator.toggle()
        #expect(await coordinator.activeMode == nil)

        try await coordinator.toggleContinuous()
        #expect(await coordinator.activeMode == .continuous)

        try await coordinator.toggleContinuous()
        #expect(await coordinator.activeMode == nil)
    }

    @Test("toggleContinuous while state is .transcribing is safely ignored and does not trigger subsequent recording")
    func toggleContinuousWhileTranscribingIsIgnored() async throws {
        let (store, audioCapture, transcription, _, _, coordinator) = makeCoordinator()

        let (gateStream, gateContinuation) = AsyncStream<Void>.makeStream()
        var gateIterator = gateStream.makeAsyncIterator()

        await transcription.setOnTranscribe {
            #expect(await coordinator.state == .transcribing)
            // Slipped continuous toggle while transcribing: must be safely ignored
            try? await coordinator.toggleContinuous()
            #expect(await coordinator.state == .transcribing)
            gateContinuation.yield()
        }

        try await coordinator.toggle() // Start standard recording
        #expect(await coordinator.state == .recording)

        let stopTask = Task {
            try await coordinator.toggle() // Stop and transcribe
        }

        _ = await gateIterator.next()
        try await stopTask.value

        // After transcription finishes, coordinator must be idle and NOT have queued a continuous recording
        #expect(await coordinator.state == .idle)
        #expect(await coordinator.activeMode == nil)
        #expect(await coordinator.current == nil)
        #expect(await audioCapture.startCount == 1)
        #expect(await store.saveCount == 2)
    }

    @Test("Snapshots are atomic, newest-only projections")
    func atomicSnapshotsAreNewestOnly() async throws {
        let (_, _, _, _, _, coordinator) = makeCoordinator()
        try await coordinator.toggle()
        try await coordinator.toggle()
        var snapshots = coordinator.snapshotUpdates.makeAsyncIterator()
        let latest = await snapshots.next()
        #expect(latest?.state == .idle)
        #expect(latest?.mode == nil)
        #expect(latest?.id == nil)
        #expect(latest?.deliveryOutcome == .copied)
    }

    @Test("Shutdown persists interruption, rejects new work, and is idempotent")
    func shutdownIsDurableAndIdempotent() async throws {
        let (store, audio, _, _, _, coordinator) = makeCoordinator()
        try await coordinator.toggle()
        let id = await coordinator.current!.id
        await store.addClipFile("\(id.stringValue).m4a")
        try await coordinator.shutdown()
        try await coordinator.shutdown()
        #expect(await coordinator.state == .idle)
        #expect(await audio.stopCount == 1)
        #expect(try await store.fetch(id: id)?.failureReason == "Interrupted by application shutdown")
        await #expect(throws: CancellationError.self) { try await coordinator.toggle() }
    }

    @Test("Shutdown cancels and awaits an in-flight provider before returning")
    func shutdownAwaitsProviderCancellation() async throws {
        let store = FakeStore()
        let audio = FakeAudioCapture()
        let transcription = FakeTranscription()
        let delivery = FakeDelivery()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        await transcription.setOnTranscribe {
            startedContinuation.yield()
            try? await Task.sleep(for: .seconds(60))
        }
        let coordinator = DictationCoordinator(
            store: store,
            audioCapture: audio,
            transcription: transcription,
            secrets: FakeSecrets(initialKey: "key"),
            delivery: delivery,
            clock: FakeClock()
        )
        try await coordinator.toggle()
        let id = await coordinator.current!.id
        let stop = Task { try await coordinator.toggle() }
        var starts = started.makeAsyncIterator()
        _ = await starts.next()

        try await coordinator.shutdown()

        await #expect(throws: CancellationError.self) { try await stop.value }
        #expect(await delivery.deliveryCount == 0)
        #expect(try await store.fetch(id: id)?.failureReason == "Transcription interrupted")
        #expect(await coordinator.state == .idle)
    }

    @Test("Shutdown stops continuous capture and rejects trailing chunk work")
    func shutdownStopsContinuousCapture() async throws {
        let delivery = FakeDelivery()
        let (store, audio, _, _, _, coordinator) = makeCoordinator(delivery: delivery)
        try await coordinator.toggleContinuous()
        let id = await coordinator.current!.id
        try await coordinator.shutdown()
        #expect(await audio.stopCount == 1)
        #expect(await delivery.deliveryCount == 0)
        #expect(try await store.fetch(id: id)?.failureReason == "Interrupted by application shutdown")
        #expect(await coordinator.state == .idle)
        await #expect(throws: CancellationError.self) { try await coordinator.toggleContinuous() }
    }

    @Test("Operational callbacks originate at stop and terminal failure")
    func operationalCallbacksFollowCoordinatorFlow() async throws {
        let stops = Mutex<[DictationID]>([])
        let errors = Mutex<[DictationID]>([])
        let successful = DictationCoordinator(
            store: FakeStore(), audioCapture: FakeAudioCapture(), transcription: FakeTranscription(),
            secrets: FakeSecrets(initialKey: "key"), delivery: FakeDelivery(), clock: FakeClock(),
            onStop: { id in stops.withLock { $0.append(id) } },
            onError: { id in errors.withLock { $0.append(id) } }
        )
        try await successful.toggle()
        let successID = await successful.current!.id
        try await successful.toggle()
        #expect(stops.withLock { $0 } == [successID])
        #expect(errors.withLock { $0 }.isEmpty)

        let failing = DictationCoordinator(
            store: FakeStore(), audioCapture: FakeAudioCapture(),
            transcription: FakeTranscription(nextFailure: .provider),
            secrets: FakeSecrets(initialKey: "key"), delivery: FakeDelivery(), clock: FakeClock(),
            onStop: { id in stops.withLock { $0.append(id) } },
            onError: { id in errors.withLock { $0.append(id) } }
        )
        try await failing.toggle()
        let failureID = await failing.current!.id
        await #expect(throws: TranscriptionFailure.provider) { try await failing.toggle() }
        #expect(stops.withLock { $0 }.last == failureID)
        #expect(errors.withLock { $0 } == [failureID])
    }
}

private actor StopGate {
    private var arrived = false
    private var released = false
    private var arrivalContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func arriveAndWait() async {
        arrived = true
        arrivalContinuation?.resume()
        arrivalContinuation = nil
        guard !released else { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitForArrival() async {
        guard !arrived else { return }
        await withCheckedContinuation { arrivalContinuation = $0 }
    }

    func release() {
        released = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

extension FakeStore {
    func setNextFailure(_ failure: StoreFailure?) {
        self.nextFailure = failure
    }
}

extension FakeTextGeneration {
    func setFailure(_ failure: TextGenerationFailure?) {
        nextFailure = failure
    }
}
