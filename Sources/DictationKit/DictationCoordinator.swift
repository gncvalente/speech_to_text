import Foundation

public enum ContinuousPhase: Equatable, Sendable {
    case listening
    case speaking
    case pausing(since: Date)
    case transcribing
    case inserted
}

public struct DictationSnapshot: Equatable, Sendable {
    public let state: DictationState
    public let mode: DictationMode?
    public let id: DictationID?
    public let startedAt: Date?
    public let stopReason: StopReason?
    public let deliveryOutcome: DeliveryOutcome?
    public let captureFailure: AudioCaptureFailure?
    public let transcriptionFailure: TranscriptionFailure?
    public let textGenerationFailure: TextGenerationFailure?
    public let storageFailed: Bool
    public let secretsFailed: Bool
    public let wasCancelled: Bool
    public let continuousPhase: ContinuousPhase?
}

/// Owns the current dictation and every transition it makes.
///
/// Everything that can move a dictation forward arrives here as an `async`
/// message, and nothing else in the application holds mutable dictation state.
/// The task queue serializes complete operations across actor suspension points,
/// so a second dictation cannot begin while one is already running (AD-2).
///
/// Every started dictation is persisted to `StorePort` before reaching any state
/// beyond `.recording` (AD-5), satisfying the core promise of zero lost dictations.
///
/// The user interface reads ``stateUpdates`` and renders what it observes. It
/// never holds the truth.
public actor DictationCoordinator {

    /// The maximum duration a single dictation may record before it is
    /// stopped automatically.
    public static let maxRecordingDuration: TimeInterval = 120
    public static let continuousPauseThreshold: TimeInterval = 1.5

    /// Where the coordinator currently is.
    public private(set) var state: DictationState = .idle

    /// The active dictation mode, if a dictation is in progress.
    public private(set) var activeMode: DictationMode?

    /// The dictation in progress, if there is one.
    ///
    /// Readable so that the shell and the tests can observe what the
    /// coordinator owns; only the coordinator can change it.
    public private(set) var current: Dictation?

    /// The most recent audio capture failure, if one caused a start to abort.
    public private(set) var lastError: AudioCaptureFailure?

    /// The most recent transcription failure, if one occurred during transcription.
    public private(set) var lastTranscriptionFailure: TranscriptionFailure?

    /// The most recent AI generation failure, including automatic-stop failures.
    public private(set) var lastTextGenerationFailure: TextGenerationFailure?

    public private(set) var lastStorageFailure: StoreFailure?
    public private(set) var lastSecretsFailure: SecretsFailure?
    public private(set) var wasCancelled = false

    /// The most recent delivery outcome, if transcription succeeded and delivery completed.
    public private(set) var lastDeliveryOutcome: DeliveryOutcome?

    /// Why the most recent recording stopped: a manual toggle or the
    /// automatic duration cap.
    public private(set) var lastStopReason: StopReason?

    /// At most eight recent chunks for diagnostics; completed history lives on disk.
    public private(set) var recordedChunks: [AudioClip] = []
    public private(set) var recordedChunkCount = 0
    /// Only recent chunk metadata is kept for diagnostics; processing itself is not capped.
    public static let maximumPendingChunks = 8
    public var pendingContinuousChunks: Int { pendingChunks.count }
    public private(set) var continuousPhase: ContinuousPhase?

    /// Every transition, in the order it happened.
    ///
    /// Compatibility state stream. UI consumers should use ``snapshotUpdates``.
    public nonisolated let stateUpdates: AsyncStream<DictationState>
    public nonisolated let snapshotUpdates: AsyncStream<DictationSnapshot>

    private let transitions: AsyncStream<DictationState>.Continuation
    private let snapshots: AsyncStream<DictationSnapshot>.Continuation
    private let store: any StorePort
    private let audioCapture: any AudioCapturePort
    private let transcription: any TranscriptionPort
    private let textGeneration: (any TextGenerationPort)?
    private let secrets: any SecretsPort
    private let delivery: any DeliveryPort
    private let clock: any ClockPort
    private let targetProvider: @MainActor @Sendable () -> InsertionTarget?
    private let onStop: @Sendable (DictationID) -> Void
    private let onError: @Sendable (DictationID) -> Void
    private var queue: Task<Void, Never> = Task {}
    private var activeOperations: [UUID: Task<Void, Error>] = [:]
    private var shutdownTask: Task<Void, Error>?
    private var durationTimerTask: Task<Void, Never>?
    private var continuousChunkPipeline: Task<Void, Never> = Task {}
    private var pendingChunks: [AudioClip] = []
    private var processingChunks = false
    private var continuousSegments: [String] = []
    private var continuousFailure: TranscriptionFailure?
    private var continuousSecretsFailure: SecretsFailure?
    private var continuousCancelled = false
    private var pendingPersistence = false
    private var pendingDeletion = false
    private var pendingDelivery: (Transcript, InsertionTarget?)?
    private var activePromptRules: [PromptRule] = []
    private var shuttingDown = false

    /// Creates a coordinator in the idle state, backed by the given persistent store, audio capture, transcription, secrets, delivery, and clock adapters.
    public init(
        store: any StorePort,
        audioCapture: any AudioCapturePort,
        transcription: any TranscriptionPort,
        textGeneration: (any TextGenerationPort)? = nil,
        secrets: any SecretsPort,
        delivery: any DeliveryPort,
        clock: any ClockPort,
        targetProvider: @escaping @MainActor @Sendable () -> InsertionTarget? = { nil },
        onStop: @escaping @Sendable (DictationID) -> Void = { _ in },
        onError: @escaping @Sendable (DictationID) -> Void = { _ in }
    ) {
        let (stream, continuation) = AsyncStream<DictationState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (snapshotStream, snapshotContinuation) = AsyncStream<DictationSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.stateUpdates = stream
        self.transitions = continuation
        self.snapshotUpdates = snapshotStream
        self.snapshots = snapshotContinuation
        self.store = store
        self.audioCapture = audioCapture
        self.transcription = transcription
        self.textGeneration = textGeneration
        self.secrets = secrets
        self.delivery = delivery
        self.clock = clock
        self.targetProvider = targetProvider
        self.onStop = onStop
        self.onError = onError
    }

    deinit {
        durationTimerTask?.cancel()
        transitions.finish()
        snapshots.finish()
    }

    /// Starts a standard dictation when idle, stops the current one when recording.
    ///
    /// If the coordinator is currently `.transcribing` or continuous dictation is active,
    /// calls are safely ignored and return immediately (AD-2).
    public func toggle() async throws {
        try await enqueueToggle(mode: .standard)
    }

    /// Starts a continuous dictation when idle, stops the current one when recording.
    ///
    /// If the coordinator is currently `.transcribing` or standard dictation is active,
    /// calls are safely ignored and return immediately (AD-2).
    public func toggleContinuous() async throws {
        try await enqueueToggle(mode: .continuous)
    }

    /// Starts or stops one AI-assisted dictation using a snapshot of valid rules.
    public func toggleAssisted(rules: [PromptRule]) async throws {
        try await enqueueToggle(mode: .assisted, rules: rules)
    }

    private func enqueueToggle(mode: DictationMode, rules: [PromptRule] = []) async throws {
        guard !shuttingDown else { throw CancellationError() }
        guard state != .transcribing else { return }
        guard activeMode == nil || activeMode == mode else { return }
        let recordingID = state == .recording ? current?.id : nil
        let previous = queue
        let currentTask = Task {
            _ = await previous.result
            return try await self.performToggle(mode: mode, recordingID: recordingID, rules: rules)
        }
        let operationID = UUID()
        activeOperations[operationID] = currentTask
        defer { activeOperations.removeValue(forKey: operationID) }
        queue = Task {
            _ = await currentTask.result
        }
        do {
            try await withTaskCancellationHandler {
                try await currentTask.value
            } onCancel: {
                currentTask.cancel()
            }
        } catch {
            if let id = recordingID { onError(id) }
            throw error
        }
    }

    private func performToggle(mode: DictationMode, recordingID: DictationID?, rules: [PromptRule]) async throws {
        try Task.checkCancellation()
        if pendingPersistence || pendingDeletion {
            try await recoverStorage()
            return
        }
        guard state != .transcribing else { return }
        if let activeMode, activeMode != mode { return }

        if let recordingID {
            guard state == .recording, current?.id == recordingID, activeMode == mode else { return }
            lastError = nil
            lastTranscriptionFailure = nil
            lastTextGenerationFailure = nil
            lastDeliveryOutcome = nil
            lastStopReason = .manual
            try await stop()
            return
        }

        switch state {
        case .idle:
            lastError = nil
            lastTranscriptionFailure = nil
            lastTextGenerationFailure = nil
            lastDeliveryOutcome = nil
            lastStopReason = nil
            try await start(mode: mode, rules: rules)
        case .recording:
            guard activeMode == mode else { return }
            lastError = nil
            lastTranscriptionFailure = nil
            lastTextGenerationFailure = nil
            lastDeliveryOutcome = nil
            lastStopReason = .manual
            try await stop()
        case .transcribing:
            // Slipped press or toggle while transcription is actively running is ignored
            break
        }
    }

    /// Queues the automatic-stop expiry the same way `toggle()` queues a
    /// manual one, so the two can never interleave (AD-2).
    ///
    /// `private`: this is only ever called from the duration timer `Task`
    /// this coordinator itself owns, never from outside.
    private func expireRecording(for id: DictationID) async {
        let previous = queue
        let currentTask = Task {
            _ = await previous.result
            await self.performExpiry(for: id)
        }
        queue = Task {
            _ = await currentTask.result
        }
        await currentTask.value
    }

    private func performExpiry(for id: DictationID) async {
        // Guards against a manual stop (or a new dictation) having already
        // moved the coordinator on: whichever of a manual toggle and this
        // expiry runs first wins, and the other becomes a no-op here.
        guard state == .recording, current?.id == id else { return }
        lastStopReason = .durationLimitReached
        try? await stop()
    }

    private func scheduleDurationTimer(for id: DictationID, duration: TimeInterval) {
        durationTimerTask = Task { [clock, weak self] in
            do {
                try await clock.sleep(for: duration)
                try Task.checkCancellation()
            } catch is CancellationError {
                return
            } catch {
                // A broken clock must fail safe by stopping now, rather than
                // silently allowing an unbounded recording.
                await self?.expireRecording(for: id)
                return
            }
            await self?.expireRecording(for: id)
        }
    }

    private func handleRecordedChunk(_ chunk: AudioClip) {
        guard !shuttingDown, activeMode == .continuous, current?.id == chunk.id else { return }
        recordedChunkCount += 1
        if recordedChunks.count == Self.maximumPendingChunks { recordedChunks.removeFirst() }
        recordedChunks.append(chunk)
        if case .some(.speaking) = continuousPhase {
            // Speech may resume while the previous chunk is still with the API.
        } else if continuousPhase != .some(.transcribing) {
            continuousPhase = .transcribing
            publishSnapshot()
        }
        pendingChunks.append(chunk)
        guard !processingChunks else { return }
        processingChunks = true
        continuousChunkPipeline = Task { [weak self] in
            await self?.drainContinuousChunks()
        }
    }

    private func handleContinuousStatus(_ event: PauseDetectorEvent, for id: DictationID) {
        guard !shuttingDown, activeMode == .continuous, current?.id == id else { return }
        switch event {
        case .voiceOnset, .voiceResumed:
            continuousPhase = .speaking
        case .silenceStarted:
            continuousPhase = .pausing(since: Date())
        case .pauseTriggered:
            continuousPhase = .transcribing
        case .transientNoiseDiscarded:
            continuousPhase = .listening
        }
        publishSnapshot()
    }

    private func drainContinuousChunks() async {
        while !pendingChunks.isEmpty {
            guard !Task.isCancelled else {
                continuousCancelled = true
                wasCancelled = true
                pendingChunks.removeAll()
                break
            }
            let chunk = pendingChunks.removeFirst()
            await processContinuousChunk(chunk)
        }
        processingChunks = false
    }

    private func waitForContinuousChunks() async {
        let pipeline = continuousChunkPipeline
        await withTaskCancellationHandler {
            await pipeline.value
        } onCancel: {
            pipeline.cancel()
        }
    }

    private func start(mode: DictationMode, rules: [PromptRule]) async throws {
        lastStorageFailure = nil
        lastSecretsFailure = nil
        lastTextGenerationFailure = nil
        wasCancelled = false
        activeMode = mode
        activePromptRules = mode == .assisted ? rules : []
        recordedChunks = []
        recordedChunkCount = 0
        pendingChunks = []
        processingChunks = false
        continuousSegments = []
        continuousFailure = nil
        continuousSecretsFailure = nil
        continuousCancelled = false
        continuousChunkPipeline = Task {}
        continuousPhase = mode == .continuous ? .listening : nil
        let dictation = Dictation(id: DictationID(), startedAt: Date())
        current = dictation

        // The row owns the file from the first sample, including during launch sweep.
        do {
            try await store.save(dictation)
        } catch {
            onError(dictation.id)
            lastStorageFailure = error
            clearSession()
            throw error
        }

        do {
            await audioCapture.setFailureHandler { [weak self, id = dictation.id] failure in
                await self?.handleCaptureFailure(failure, for: id)
            }
            if mode == .continuous {
                await audioCapture.setContinuousStatusHandler { [weak self, id = dictation.id] event in
                    await self?.handleContinuousStatus(event, for: id)
                }
                try await audioCapture.startContinuousRecording(
                    for: dictation.id,
                    destinationProvider: { [store, id = dictation.id] chunkIndex in
                        store.clipURL(for: id, chunkIndex: chunkIndex)
                    },
                    pauseThreshold: Self.continuousPauseThreshold,
                    onChunk: { [weak self] chunk in
                        await self?.handleRecordedChunk(chunk)
                    }
                )
            } else {
                let clipURL = store.clipURL(for: dictation.id)
                try await audioCapture.startRecording(to: clipURL, for: dictation.id)
            }
        } catch {
            onError(dictation.id)
            lastError = error
            try await discard(dictation)
            throw error
        }

        transition(to: .recording)
        if let duration = mode.recordingDurationLimit {
            scheduleDurationTimer(for: dictation.id, duration: duration)
        }
    }

    private func processContinuousChunk(_ chunk: AudioClip) async {
        guard activeMode == .continuous else { return }

        let apiKey: String?
        do {
            apiKey = try await secrets.fetchAPIKey()
        } catch {
            continuousSecretsFailure = error
            lastSecretsFailure = error
            return
        }

        guard let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if continuousFailure == nil {
                continuousFailure = .account(reason: "No API key configured in Settings")
            }
            return
        }

        do {
            try Task.checkCancellation()
            onStop(chunk.id)
            let transcript = try await transcription.transcribe(clip: chunk, apiKey: apiKey, model: nil)
            guard !shuttingDown else { throw CancellationError() }
            let segment = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !segment.isEmpty { continuousSegments.append(segment) }
            let delivered = Transcript(id: chunk.id, text: transcript.text)
            // The active editor can rebuild its focused element after a paste;
            // recapture the current application for every completed chunk.
            let target = await targetProvider()
            lastDeliveryOutcome = await delivery.deliver(delivered, target: target)
            if case .some(.transcribing) = continuousPhase {
                continuousPhase = lastDeliveryOutcome == .notPasted ? .listening : .inserted
            }
            publishSnapshot()
        } catch is CancellationError {
            continuousCancelled = true
            wasCancelled = true
            lastDeliveryOutcome = nil
        } catch let failure as TranscriptionFailure {
            if continuousFailure == nil {
                continuousFailure = failure
                lastTranscriptionFailure = failure
            }
            lastDeliveryOutcome = nil
        } catch {
            let failure = TranscriptionFailure.provider
            if continuousFailure == nil {
                continuousFailure = failure
                lastTranscriptionFailure = failure
            }
            lastDeliveryOutcome = nil
        }
    }

    private func handleCaptureFailure(_ failure: AudioCaptureFailure, for id: DictationID) {
        guard current?.id == id else { return }
        lastError = failure
        requestCaptureStop(for: id, reason: .captureFailure)
    }

    private func requestCaptureStop(for id: DictationID, reason: StopReason) {
        let previous = queue
        let task = Task {
            _ = await previous.result
            guard self.current?.id == id, self.state == .recording else { return }
            self.lastStopReason = reason
            // stop() records and publishes storage/capture errors on every path.
            try? await self.stop()
        }
        queue = task
    }

    private func stop() async throws {
        durationTimerTask?.cancel()
        durationTimerTask = nil

        let mode = activeMode
        // Standard mode captures focus at stop (AD-11). Continuous mode
        // captures the current target when each chunk is delivered.
        let capturedTarget = mode == .continuous ? nil : await targetProvider()

        guard let dictation = current else {
            activeMode = nil
            transition(to: .idle)
            return
        }

        if mode == .continuous {
            try await stopContinuous(dictation: dictation)
            return
        }

        let clip: AudioClip
        do {
            clip = try await audioCapture.stopRecording()
        } catch AudioCaptureFailure.recordingTooShort {
            try await discard(dictation)
            return
        } catch {
            lastError = error
            try await discard(dictation)
            throw error
        }
        if clip.duration < 0.5 {
            try await discard(dictation)
            return
        }

        // Valid recording (duration >= 0.5s)
        onStop(dictation.id)
        // Transition to .transcribing (AR-4, AD-2)
        transition(to: .transcribing)

        // Fetch API key from SecretsPort
        let apiKey: String?
        do {
            apiKey = try await secrets.fetchAPIKey()
        } catch {
            lastSecretsFailure = error
            try await persistFailure(dictation, reason: "Cannot read API key from Keychain")
            throw error
        }

        guard let key = apiKey, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // Missing API key: no network request is issued.
            // Row is marked failed with retryable = true, audio retained (AD-8, FR-14).
            let failure = TranscriptionFailure.account(reason: "No API key configured in Settings")
            lastTranscriptionFailure = failure
            try await persistFailure(dictation, reason: "No API key configured in Settings")
            throw failure
        }

        // Only provider work belongs in this catch. Persistence cannot replace text.
        let transcript: Transcript
        do {
            try Task.checkCancellation()
            transcript = try await transcription.transcribe(clip: clip, apiKey: key, model: nil)
            guard !shuttingDown else { throw CancellationError() }
        } catch is CancellationError {
            wasCancelled = true
            try await persistFailure(dictation, reason: "Transcription interrupted")
            throw CancellationError()
        } catch let failure as TranscriptionFailure {
            lastTranscriptionFailure = failure
            try await persistFailure(dictation, reason: failure.description, retryable: failure.isRetryable)
            throw failure
        } catch {
            lastTranscriptionFailure = .provider
            try await persistFailure(dictation, reason: TranscriptionFailure.provider.description)
            throw error
        }
        // assisted: Whisper → one routing/generation call → persist → deliver
        let finalText: String
        if mode == .assisted {
            guard let textGeneration else {
                let failure = TextGenerationFailure.invalidRequest(reason: "AI generation service unavailable")
                lastTextGenerationFailure = failure
                var failed = dictation
                failed.transcript = transcript.text
                try await persistFailure(failed, reason: failure.description, retryable: failure.isRetryable)
                throw failure
            }
            do {
                try Task.checkCancellation()
                finalText = try await textGeneration.generate(
                    transcript: transcript.text,
                    rules: activePromptRules,
                    apiKey: key
                )
                guard !shuttingDown else { throw CancellationError() }
            } catch is CancellationError {
                wasCancelled = true
                var failed = dictation
                failed.transcript = transcript.text
                try await persistFailure(failed, reason: "AI processing interrupted")
                throw CancellationError()
            } catch let failure as TextGenerationFailure {
                lastTextGenerationFailure = failure
                var failed = dictation
                failed.transcript = transcript.text
                try await persistFailure(failed, reason: failure.description, retryable: failure.isRetryable)
                throw failure
            } catch {
                let failure = TextGenerationFailure.provider
                lastTextGenerationFailure = failure
                var failed = dictation
                failed.transcript = transcript.text
                try await persistFailure(failed, reason: failure.description)
                throw error
            }
        } else {
            finalText = transcript.text
        }

        let completed = Transcript(id: transcript.id, text: finalText)
        var resolved = dictation
        resolved.transcript = finalText
        resolved.failureReason = nil
        resolved.state = .idle
        pendingDelivery = (completed, capturedTarget)
        try await persist(resolved)
    }

    private func stopContinuous(dictation: Dictation) async throws {
        do {
            do {
                let trailing = try await audioCapture.stopRecording()
                if trailing.duration >= 0.5 {
                    handleRecordedChunk(trailing)
                }
            } catch AudioCaptureFailure.recordingTooShort {
                // Completed chunks remain valid; only the short trailing file is discarded.
            }
        } catch {
            if recordedChunkCount == 0 {
                lastError = error
                try await discard(dictation)
                throw error
            }

            transition(to: .transcribing)
            await waitForContinuousChunks()
            lastError = error
            lastDeliveryOutcome = nil
            try await finishContinuous(dictation: dictation, reason: "Audio capture failed")
            throw error
        }

        guard recordedChunkCount > 0 else {
            try await discard(dictation)
            return
        }

        transition(to: .transcribing)
        await waitForContinuousChunks()

        if let failure = continuousSecretsFailure {
            lastDeliveryOutcome = nil
            try await finishContinuous(dictation: dictation, reason: "Cannot read API key from Keychain")
            throw failure
        }
        if continuousCancelled || Task.isCancelled {
            wasCancelled = true
            lastDeliveryOutcome = nil
            try await finishContinuous(dictation: dictation, reason: "Transcription interrupted")
            throw CancellationError()
        }

        if let failure = continuousFailure {
            lastTranscriptionFailure = failure
            lastDeliveryOutcome = nil
            try await finishContinuous(dictation: dictation, reason: failure.description, retryable: failure.isRetryable)
            throw failure
        }

        var resolved = dictation
        resolved.transcript = continuousSegments.joined(separator: " ")
        resolved.failureReason = nil
        resolved.retryable = true
        resolved.state = .idle
        try await persist(resolved)
    }

    private func finishContinuous(dictation: Dictation, reason: String, retryable: Bool = true) async throws {
        var resolved = dictation
        resolved.transcript = continuousSegments.isEmpty ? nil : continuousSegments.joined(separator: " ")
        try await persistFailure(resolved, reason: reason, retryable: retryable)
    }

    private func persistFailure(_ dictation: Dictation, reason: String, retryable: Bool = true) async throws {
        var resolved = dictation
        resolved.failureReason = reason
        resolved.retryable = retryable
        resolved.state = .idle
        try await persist(resolved)
    }

    private func persist(_ dictation: Dictation) async throws {
        current = dictation
        pendingPersistence = true
        try await recoverStorage()
    }

    private func discard(_ dictation: Dictation) async throws {
        current = dictation
        pendingDeletion = true
        try await recoverStorage()
    }

    /// The next shortcut retries local persistence before it can start another recording.
    /// Keep text and the captured delivery target until both commit and cleanup succeed.
    private func recoverStorage() async throws {
        guard let dictation = current else { return }
        do {
            if pendingDeletion {
                try await store.delete(id: dictation.id)
            } else {
                try await store.save(dictation)
            }
        } catch {
            lastStorageFailure = error
            activeMode = nil
            transition(to: .idle)
            throw error
        }
        lastStorageFailure = nil
        pendingPersistence = false
        pendingDeletion = false
        if let (transcript, target) = pendingDelivery {
            pendingDelivery = nil
            lastDeliveryOutcome = await delivery.deliver(transcript, target: target)
        }
        clearSession()
        transition(to: .idle)
    }

    private func clearSession() {
        current = nil
        activeMode = nil
        activePromptRules = []
        continuousPhase = nil
    }

    private func transition(to next: DictationState) {
        state = next
        current?.state = next
        transitions.yield(next)
        publishSnapshot()
    }

    private func publishSnapshot() {
        snapshots.yield(snapshot())
    }

    private func snapshot() -> DictationSnapshot {
        DictationSnapshot(
            state: state,
            mode: activeMode,
            id: current?.id,
            startedAt: current?.startedAt,
            stopReason: lastStopReason,
            deliveryOutcome: lastDeliveryOutcome,
            captureFailure: lastError,
            transcriptionFailure: lastTranscriptionFailure,
            textGenerationFailure: lastTextGenerationFailure,
            storageFailed: lastStorageFailure != nil,
            secretsFailed: lastSecretsFailure != nil,
            wasCancelled: wasCancelled,
            continuousPhase: continuousPhase
        )
    }

    /// Stops accepting work and durably records any interrupted capture or provider work.
    public func shutdown() async throws {
        if let shutdownTask {
            return try await shutdownTask.value
        }
        shuttingDown = true
        let task = Task { try await self.performShutdown() }
        shutdownTask = task
        do {
            try await task.value
        } catch {
            shutdownTask = nil
            shuttingDown = false
            throw error
        }
    }

    private func performShutdown() async throws {
        durationTimerTask?.cancel()
        let operations = Array(activeOperations.values)
        for operation in operations { operation.cancel() }
        var stopFailure: (any Error)?
        if state == .recording {
            do { _ = try await audioCapture.stopRecording() }
            catch { stopFailure = error }
        }
        continuousChunkPipeline.cancel()
        await continuousChunkPipeline.value
        for operation in operations { _ = await operation.result }
        await queue.value
        if pendingPersistence || pendingDeletion { try await recoverStorage() }
        if state == .recording, let dictation = current {
            pendingDelivery = nil
            try await persistFailure(dictation, reason: "Interrupted by application shutdown")
        } else if state == .transcribing, let dictation = current {
            pendingDelivery = nil
            try await persistFailure(dictation, reason: "Interrupted by application shutdown")
        }
        if let stopFailure { throw stopFailure }
        transitions.finish()
        snapshots.finish()
    }
}
