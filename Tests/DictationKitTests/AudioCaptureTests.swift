import Foundation
import Testing

import DictationKit
import DictationAdapters
import AVFoundation

@Suite("AudioCapture")
struct AudioCaptureTests {

    private func makeCoordinator(
        store: FakeStore = FakeStore(),
        audioCapture: FakeAudioCapture = FakeAudioCapture(permissionGranted: true)
    ) -> (FakeStore, FakeAudioCapture, FakeTranscription, FakeSecrets, DictationCoordinator) {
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
        return (store, audioCapture, transcription, secrets, coordinator)
    }

    @Test("AudioClip stores id, url, and duration")
    func audioClipStoresProperties() {
        let id = DictationID()
        let url = URL(fileURLWithPath: "/tmp/\(id.stringValue).m4a")
        let clip = AudioClip(id: id, url: url, duration: 3.5)

        #expect(clip.id == id)
        #expect(clip.url == url)
        #expect(clip.duration == 3.5)
    }

    @Test("Starting recording with permission granted begins audio capture to clip destination")
    func startWithPermissionBeginsCapture() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggle()

        #expect(await coordinator.state == .recording)
        #expect(await audioCapture.startCount == 1)
        #expect(await audioCapture.isRecording == true)

        let current = await coordinator.current
        #expect(current != nil)

        let lastDest = await audioCapture.lastDestination
        #expect(lastDest == store.clipURL(for: current!.id))
    }

    @Test("Starting recording without microphone permission throws microphonePermissionDenied and aborts start")
    func startWithoutPermissionThrowsPermissionDenied() async {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: false)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        await #expect(throws: AudioCaptureFailure.microphonePermissionDenied) {
            try await coordinator.toggle()
        }

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await coordinator.lastError == .microphonePermissionDenied)
        #expect(await audioCapture.startCount == 0)
        #expect(await audioCapture.isRecording == false)
        #expect(await store.saveCount == 1)
        #expect(await store.deleteCount == 1)
        #expect(await store.savedRecords().isEmpty)
    }

    @Test("Stopping a valid recording (>= 0.5s) produces finalized clip and keeps record")
    func stopValidRecordingPreservesRecord() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true, simulatedDuration: 2.5)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggle()
        #expect(await coordinator.state == .recording)
        let recordedID = await coordinator.current?.id
        #expect(recordedID != nil)

        try await coordinator.toggle()
        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await audioCapture.stopCount == 1)
        #expect(await audioCapture.isRecording == false)

        // Store record is preserved (not deleted)
        let fetched = try await store.fetch(id: recordedID!)
        #expect(fetched != nil)
        #expect(await store.deleteCount == 0)
    }

    @Test("Stopping a short recording (< 0.5s) cleans up database row and clip without error")
    func stopShortRecordingCleansUpRowAndClip() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true, simulatedDuration: 0.2)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggle()
        #expect(await coordinator.state == .recording)
        let recordedID = await coordinator.current?.id
        #expect(recordedID != nil)

        // Stopping should resolve cleanly without throwing
        try await coordinator.toggle()

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await audioCapture.stopCount == 1)

        // Store record is cleaned up / deleted and no Failed Dictation is created
        #expect(await store.deleteCount == 1)
        let fetched = try await store.fetch(id: recordedID!)
        #expect(fetched == nil)
    }

    @Test("Device loss mid-dictation finalizes captured portion cleanly")
    func deviceLossMidDictationFinalizesCleanly() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true, simulatedDuration: 1.8)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggle()
        #expect(await coordinator.state == .recording)
        let dictationID = await coordinator.current?.id
        #expect(dictationID != nil)

        // Device disconnected mid-dictation: stop is triggered and finalizes 1.8s audio
        try await coordinator.toggle()

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await store.deleteCount == 0)
        let fetched = try await store.fetch(id: dictationID!)
        #expect(fetched != nil)
    }

    @Test("Device loss with short duration (< 0.5s) is cleaned up")
    func deviceLossShortDurationIsCleanedUp() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true, simulatedDuration: 0.3)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggle()
        let dictationID = await coordinator.current?.id
        #expect(dictationID != nil)

        try await coordinator.toggle()

        #expect(await coordinator.state == .idle)
        #expect(await store.deleteCount == 1)
        let fetched = try await store.fetch(id: dictationID!)
        #expect(fetched == nil)
    }

    @Test("Capture initialization failure aborts start and keeps coordinator idle")
    func captureInitFailureAbortsStart() async {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture()
        await audioCapture.setNextStartFailure(.captureFailed)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        await #expect(throws: AudioCaptureFailure.captureFailed) {
            try await coordinator.toggle()
        }

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await coordinator.lastError == .captureFailed)
        #expect(await store.saveCount == 1)
        #expect(await store.deleteCount == 1)
        #expect(await store.savedRecords().isEmpty)
    }

    @Test("Stop recording hardware failure cleans up and resets coordinator to idle")
    func stopRecordingHardwareFailureCleansUpAndReturnsToIdle() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true, simulatedDuration: 2.0)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggle()
        #expect(await coordinator.state == .recording)
        let dictationID = await coordinator.current?.id
        #expect(dictationID != nil)

        await audioCapture.setNextStopFailure(.captureFailed)

        await #expect(throws: AudioCaptureFailure.captureFailed) {
            try await coordinator.toggle()
        }

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.current == nil)
        #expect(await store.deleteCount == 1)
        let fetched = try await store.fetch(id: dictationID!)
        #expect(fetched == nil)
    }

    // MARK: - Continuous Audio Capture & Chunk Rollover Tests

    @Test("StorePort default clipURL(for:chunkIndex:) generates <id>_chunk_<index>.m4a URLs")
    func storePortDefaultChunkURL() {
        let store = FakeStore()
        let id = DictationID()

        let chunk0 = store.clipURL(for: id, chunkIndex: 0)
        let chunk1 = store.clipURL(for: id, chunkIndex: 1)
        let chunk2 = store.clipURL(for: id, chunkIndex: 2)

        #expect(chunk0.lastPathComponent == "\(id.stringValue)_chunk_0.m4a")
        #expect(chunk1.lastPathComponent == "\(id.stringValue)_chunk_1.m4a")
        #expect(chunk2.lastPathComponent == "\(id.stringValue)_chunk_2.m4a")
    }

    @Test("Starting continuous recording begins continuous capture and configures destination provider")
    func startContinuousRecordingBeginsCapture() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggleContinuous()

        #expect(await coordinator.state == .recording)
        #expect(await coordinator.activeMode == .continuous)
        #expect(await audioCapture.isRecording == true)
        #expect(await audioCapture.isContinuous == true)
        #expect(await audioCapture.continuousStartCount == 1)
        #expect(await audioCapture.chunkIndex == 0)

        let current = await coordinator.current
        #expect(current != nil)
        let expectedFirstChunk = store.clipURL(for: current!.id, chunkIndex: 0)
        #expect(await audioCapture.lastDestination == expectedFirstChunk)
    }

    @Test("Starting continuous recording without permission throws microphonePermissionDenied")
    func startContinuousWithoutPermissionThrows() async {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: false)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        await #expect(throws: AudioCaptureFailure.microphonePermissionDenied) {
            try await coordinator.toggleContinuous()
        }

        #expect(await coordinator.state == .idle)
        #expect(await coordinator.activeMode == nil)
        #expect(await coordinator.lastError == .microphonePermissionDenied)
        #expect(await audioCapture.isRecording == false)
    }

    @Test("Continuous recording synthetic power simulation triggers pause and seamless chunk rollover")
    func continuousPowerSimulationTriggersPauseAndRollover() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true, simulatedDuration: 2.0)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggleContinuous()
        let dictationID = await coordinator.current!.id

        // Speech power (-30 dBFS) for >= 0.5s
        await audioCapture.simulatePower(level: -30.0, timestamp: 0.0)
        await audioCapture.simulatePower(level: -30.0, timestamp: 2.0)

        // Silence power (-58 dBFS) starts at t = 2.0
        await audioCapture.simulatePower(level: -58.0, timestamp: 2.0)
        await audioCapture.simulatePower(level: -58.0, timestamp: 3.0) // 1.0s silence

        // Capture still on chunk 0
        #expect(await audioCapture.chunkIndex == 0)
        #expect(await coordinator.recordedChunks.isEmpty)

        // Sustained silence reaches 1.5s at t = 3.5
        await audioCapture.simulatePower(level: -58.0, timestamp: 3.5)

        // Rollover occurred! Chunk 0 finalized and emitted to coordinator
        #expect(await audioCapture.chunkIndex == 1)
        let emitted = await audioCapture.emittedChunks
        #expect(emitted.count == 1)
        #expect(emitted[0].id == dictationID)
        #expect(emitted[0].url.lastPathComponent == "\(dictationID.stringValue)_chunk_0.m4a")

        // Coordinator received the chunk in recordedChunks
        let coordChunks = await coordinator.recordedChunks
        #expect(coordChunks.count == 1)
        #expect(coordChunks[0].url == emitted[0].url)

        // Capture is STILL recording seamlessly
        #expect(await audioCapture.isRecording == true)
        #expect(await audioCapture.lastDestination?.lastPathComponent == "\(dictationID.stringValue)_chunk_1.m4a")
    }

    @Test("simulateChunk emits chunks directly to onChunk and coordinator collects them")
    func simulateChunkEmitsDirectlyToCoordinator() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggleContinuous()
        let dictationID = await coordinator.current!.id

        await audioCapture.simulateChunk(duration: 2.5)
        await audioCapture.simulateChunk(duration: 3.0)

        #expect(await audioCapture.chunkIndex == 2)
        #expect(await audioCapture.emittedChunks.count == 2)

        let coordChunks = await coordinator.recordedChunks
        #expect(coordChunks.count == 2)
        #expect(coordChunks[0].duration == 2.5)
        #expect(coordChunks[0].url.lastPathComponent == "\(dictationID.stringValue)_chunk_0.m4a")
        #expect(coordChunks[1].duration == 3.0)
        #expect(coordChunks[1].url.lastPathComponent == "\(dictationID.stringValue)_chunk_1.m4a")
    }

    @Test("Continuous stop with valid trailing chunk (>= 0.5s) finalizes trailing chunk and returns AudioClip")
    func continuousStopValidTrailingChunk() async throws {
        let audioCapture = FakeAudioCapture(permissionGranted: true)
        let dictationID = DictationID()
        let chunk0URL = URL(fileURLWithPath: "/tmp/\(dictationID.stringValue)_chunk_0.m4a")
        let chunk1URL = URL(fileURLWithPath: "/tmp/\(dictationID.stringValue)_chunk_1.m4a")

        try await audioCapture.startContinuousRecording(
            for: dictationID,
            destinationProvider: { idx in
                idx == 0 ? chunk0URL : chunk1URL
            },
            pauseThreshold: 1.5,
            onChunk: { _ in }
        )

        // Simulate chunk 0 rollover
        await audioCapture.simulateChunk(duration: 2.0)
        #expect(await audioCapture.emittedChunks.count == 1)

        // Trailing chunk 1 duration configured to 1.8s
        await audioCapture.setSimulatedTrailingDuration(1.8)

        let finalClip = try await audioCapture.stopRecording()
        #expect(finalClip.id == dictationID)
        #expect(finalClip.duration == 1.8)
        #expect(finalClip.url == chunk1URL)
        #expect(await audioCapture.isRecording == false)
    }

    @Test("Continuous stop with short trailing chunk (< 0.5s) throws recordingTooShort")
    func continuousStopShortTrailingChunkThrows() async throws {
        let audioCapture = FakeAudioCapture(permissionGranted: true)
        let dictationID = DictationID()
        let chunk0URL = URL(fileURLWithPath: "/tmp/\(dictationID.stringValue)_chunk_0.m4a")

        try await audioCapture.startContinuousRecording(
            for: dictationID,
            destinationProvider: { _ in chunk0URL },
            pauseThreshold: 1.5,
            onChunk: { _ in }
        )

        // Trailing chunk duration configured to 0.2s (< 0.5s)
        await audioCapture.setSimulatedTrailingDuration(0.2)

        await #expect(throws: AudioCaptureFailure.recordingTooShort) {
            try await audioCapture.stopRecording()
        }

        #expect(await audioCapture.isRecording == false)
    }

    @Test("Store deletes and sweeps multi-chunk files alongside primary clip")
    func storeCleansUpChunkFiles() async throws {
        let store = FakeStore()
        let id1 = DictationID()
        let id2 = DictationID()

        // id1 has primary clip and 2 chunks
        await store.addClipFile("\(id1.stringValue).m4a")
        await store.addClipFile("\(id1.stringValue)_chunk_0.m4a")
        await store.addClipFile("\(id1.stringValue)_chunk_1.m4a")

        // id2 has chunks
        await store.addClipFile("\(id2.stringValue)_chunk_0.m4a")

        // Save active dictation record for id1 (retained audio)
        let d1 = Dictation(id: id1, startedAt: Date())
        try await store.save(d1)

        // Sweep should delete id2 chunk because id2 is not in the database
        let swept = try await store.sweepOrphanedClips()
        #expect(swept.contains("\(id2.stringValue)_chunk_0.m4a"))
        #expect(!swept.contains("\(id1.stringValue)_chunk_0.m4a"))

        // Explicitly delete id1 -> all id1 files removed
        try await store.delete(id: id1)
        let remaining = await store.existingClipFiles()
        #expect(!remaining.contains("\(id1.stringValue).m4a"))
        #expect(!remaining.contains("\(id1.stringValue)_chunk_0.m4a"))
        #expect(!remaining.contains("\(id1.stringValue)_chunk_1.m4a"))
    }

    @Test("Coordinator toggleContinuous stop with valid trailing chunk preserves all chunks")
    func coordinatorContinuousStopValidTrailingChunk() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggleContinuous()
        let dictationID = await coordinator.current!.id

        // Emit chunk 0 via rollover
        await audioCapture.simulateChunk(duration: 2.5)

        // Trailing chunk has valid duration
        await audioCapture.setSimulatedTrailingDuration(1.8)

        // Stop continuous session
        try await coordinator.toggleContinuous()

        let chunks = await coordinator.recordedChunks
        #expect(chunks.count == 2)
        #expect(chunks[0].duration == 2.5)
        #expect(chunks[0].url.lastPathComponent == "\(dictationID.stringValue)_chunk_0.m4a")
        #expect(chunks[1].duration == 1.8)
        #expect(chunks[1].url.lastPathComponent == "\(dictationID.stringValue)_chunk_1.m4a")

        // Dictation record is preserved in store
        let saved = try await store.fetch(id: dictationID)
        #expect(saved != nil)
    }

    @Test("Coordinator toggleContinuous stop with short trailing chunk preserves prior chunks and store record")
    func coordinatorContinuousStopShortTrailingChunkPreservesPriorChunks() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true)
        let (_, _, _, _, coordinator) = makeCoordinator(store: store, audioCapture: audioCapture)

        try await coordinator.toggleContinuous()
        let dictationID = await coordinator.current!.id

        // Emit chunk 0 via rollover
        await audioCapture.simulateChunk(duration: 3.0)
        #expect(await coordinator.recordedChunks.count == 1)

        // Trailing chunk is too short (< 0.5s)
        await audioCapture.setSimulatedTrailingDuration(0.2)

        // Stopping should NOT throw, should transition to idle, and should NOT delete dictation
        try await coordinator.toggleContinuous()

        #expect(await coordinator.state == .idle)
        let chunks = await coordinator.recordedChunks
        #expect(chunks.count == 1)
        #expect(chunks[0].duration == 3.0)
        #expect(chunks[0].url.lastPathComponent == "\(dictationID.stringValue)_chunk_0.m4a")

        // Dictation record in store is preserved
        let saved = try await store.fetch(id: dictationID)
        #expect(saved != nil)
    }

    @Test("Continuous chunks are transcribed, delivered, and persisted in capture order")
    func continuousChunksAreDeliveredInOrder() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true)
        let transcription = FakeTranscription()
        let secrets = FakeSecrets(initialKey: "gsk_test_api_key")
        let delivery = FakeDelivery(simulatedOutcome: .pasteRequested)
        let coordinator = DictationCoordinator(
            store: store,
            audioCapture: audioCapture,
            transcription: transcription,
            secrets: secrets,
            delivery: delivery,
            clock: FakeClock()
        )

        try await coordinator.toggleContinuous()
        let id = await coordinator.current!.id
        await transcription.setResponseQueue([
            .success(Transcript(id: id, text: "uno ")),
            .success(Transcript(id: id, text: "due ")),
            .success(Transcript(id: id, text: "tre"))
        ])

        await audioCapture.simulateChunk(duration: 2.0)
        await audioCapture.simulateChunk(duration: 2.0)
        await audioCapture.setSimulatedTrailingDuration(1.8)
        try await coordinator.toggleContinuous()

        #expect(await transcription.transcribedClips.count == 3)
        #expect(await delivery.deliveredTranscripts.map(\.text) == ["uno ", "due ", "tre"])
        #expect(await coordinator.state == .idle)
        #expect(await coordinator.recordedChunks.count == 3)

        let saved = try await store.fetch(id: id)
        #expect(saved?.transcript == "uno due tre")
        #expect(saved?.failureReason == nil)
    }

    @Test("A continuous transcription failure preserves earlier text and retained audio")
    func continuousFailurePreservesPartialTranscript() async throws {
        let store = FakeStore()
        let audioCapture = FakeAudioCapture(permissionGranted: true)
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

        try await coordinator.toggleContinuous()
        let id = await coordinator.current!.id
        await transcription.setResponseQueue([
            .success(Transcript(id: id, text: "prima")),
            .failure(.network)
        ])
        await audioCapture.simulateChunk(duration: 2.0)
        await audioCapture.simulateChunk(duration: 2.0)
        await audioCapture.setSimulatedTrailingDuration(0.2)

        await #expect(throws: TranscriptionFailure.network) {
            try await coordinator.toggleContinuous()
        }

        let saved = try await store.fetch(id: id)
        #expect(saved?.transcript == "prima")
        #expect(saved?.failureReason != nil)
        #expect(await store.deleteCount == 0)
        #expect(await delivery.deliveryCount == 1)
    }
}
