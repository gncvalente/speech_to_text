import AVFoundation
import Foundation
import DictationKit

/// Engine and microphone lifecycle stay on the main actor. Both modes use the
/// same bounded writer; no AVFoundation object travels to the coordinator.
@MainActor
public final class AVAudioCapture: AudioCapturePort {
    private var engine: AVAudioEngine?
    private var writer: AudioWriter?
    private var chunkConsumer: Task<Void, Never>?
    private var hasTap = false
    private var generation = 0
    private var stopping = false
    private var configurationObserver: (any NSObjectProtocol)?
    private var failureHandler: (@Sendable (AudioCaptureFailure) async -> Void)?
    private var continuousStatusHandler: (@Sendable (PauseDetectorEvent) async -> Void)?
    public private(set) var lastMetrics = AudioCaptureMetrics()

    public init() {}

    isolated deinit {
        stopEngine()
        chunkConsumer?.cancel()
        if let writer { Task { _ = await writer.finish() } }
    }

    public static func isPermissionGranted() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    public func setFailureHandler(_ handler: (@Sendable (AudioCaptureFailure) async -> Void)?) {
        failureHandler = handler
    }

    public func setContinuousStatusHandler(_ handler: (@Sendable (PauseDetectorEvent) async -> Void)?) {
        continuousStatusHandler = handler
    }

    nonisolated static func tapBlock(for writer: AudioWriter) -> AVAudioNodeTapBlock {
        { buffer, _ in writer.enqueue(buffer) }
    }

    public func startRecording(to destination: URL, for id: DictationID) async throws(AudioCaptureFailure) {
        try await start(for: id, destinationProvider: { _ in destination }, pauseThreshold: nil, onChunk: { _ in })
    }

    public func startContinuousRecording(
        for id: DictationID,
        destinationProvider: @escaping @Sendable (Int) -> URL,
        pauseThreshold: TimeInterval,
        onChunk: @escaping @Sendable (AudioClip) async -> Void
    ) async throws(AudioCaptureFailure) {
        try await start(for: id, destinationProvider: destinationProvider, pauseThreshold: pauseThreshold, onChunk: onChunk)
    }

    private func start(
        for id: DictationID,
        destinationProvider: @escaping @Sendable (Int) -> URL,
        pauseThreshold: TimeInterval?,
        onChunk: @escaping @Sendable (AudioClip) async -> Void
    ) async throws(AudioCaptureFailure) {
        guard writer == nil, !stopping else { throw .captureFailed }
        generation += 1
        let token = generation
        guard await Self.isPermissionGranted() else { throw .microphonePermissionDenied }
        guard token == generation, !Task.isCancelled else { throw .captureFailed }

        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        let newWriter: AudioWriter
        let statusHandler = continuousStatusHandler
        do {
            newWriter = try AudioWriter(id: id, format: format, destinationProvider: destinationProvider,
                                        pauseThreshold: pauseThreshold) { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.stopEngine()
                    await self.failureHandler?(.captureFailed)
                }
            } onPauseEvent: { event in
                guard let statusHandler else { return }
                Task { await statusHandler(event) }
            }
        } catch { throw .captureFailed }

        writer = newWriter
        engine = newEngine
        chunkConsumer = Task {
            for await chunk in newWriter.chunks { await onChunk(chunk) }
        }
        // Only a bounded copy, atomic bookkeeping and a coalesced wakeup run here.
        input.installTap(onBus: 0, bufferSize: 2048, format: format, block: Self.tapBlock(for: newWriter))
        hasTap = true
        do {
            try newEngine.start()
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: newEngine, queue: nil
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.stopEngine()
                    self.writer?.fail()
                }
            }
        } catch {
            stopEngine()
            _ = await newWriter.finish()
            await chunkConsumer?.value
            writer = nil
            chunkConsumer = nil
            engine = nil
            throw .captureFailed
        }
    }

    private func stopEngine() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        if hasTap {
            engine?.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        engine?.stop()
    }

    public func stopRecording() async throws(AudioCaptureFailure) -> AudioClip {
        generation += 1
        guard let writer, !stopping else { throw .captureFailed }
        stopping = true
        defer { stopping = false }
        stopEngine()
        // Close acceptance first, drain accepted samples, flush/close the encoder,
        // then drain chunk notifications before exposing the trailing file.
        let result = await writer.finish()
        await chunkConsumer?.value
        lastMetrics = writer.metrics
        self.writer = nil
        engine = nil
        chunkConsumer = nil
        return try result.get()
    }
}
