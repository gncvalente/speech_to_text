import AVFoundation
import Foundation
import OSLog
import Synchronization
import DictationKit

public struct AudioCaptureMetrics: Sendable {
    public var callbacks: Int = 0
    public var droppedBuffers: Int = 0
    public var maximumCallbackNanoseconds: UInt64 = 0
    public var maximumQueuedBuffers: Int = 0
}

/// The sole unchecked bridge: a preallocated PCM buffer, owned by one ring slot.
/// The tap may mutate it only before publishing the write index (release); the
/// serial consumer reads it after acquire and releases the read index *after*
/// conversion/write returns. No consumer accesses PCM outside that interval.
private final class PCMSlot: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
}

/// Single producer (one engine tap), single serial consumer. No locks, allocation,
/// file access, conversion or logging on enqueue. Overflow is a terminal failure,
/// never a silent gap in a supposedly successful recording.
final class PCMBufferRing: Sendable {
    private let slots: [PCMSlot]
    private let readIndex = Atomic(0)
    private let writeIndex = Atomic(0)
    private let accepting = Atomic(true)
    private let producers = Atomic(0)
    private let failed = Atomic(false)
    private let callbacks = Atomic(0)
    private let drops = Atomic(0)
    private let maxNanoseconds = Atomic<UInt64>(0)
    private let highWater = Atomic(0)

    init(format: AVAudioFormat, capacity: Int = 8, frameCapacity: AVAudioFrameCount = 8192) throws {
        guard capacity > 0, frameCapacity > 0, format.sampleRate.isFinite,
              format.sampleRate > 0, format.channelCount > 0 else { throw AudioCaptureFailure.captureFailed }
        slots = try (0...capacity).map { _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else {
                throw AudioCaptureFailure.captureFailed
            }
            return PCMSlot(buffer)
        }
    }

    var hasFailed: Bool { failed.load(ordering: .acquiring) }
    var metrics: AudioCaptureMetrics {
        AudioCaptureMetrics(callbacks: callbacks.load(ordering: .relaxed),
                            droppedBuffers: drops.load(ordering: .relaxed),
                            maximumCallbackNanoseconds: maxNanoseconds.load(ordering: .relaxed),
                            maximumQueuedBuffers: highWater.load(ordering: .relaxed))
    }

    @discardableResult
    func enqueue(_ input: AVAudioPCMBuffer) -> Bool {
        guard accepting.load(ordering: .acquiring), !hasFailed else { return false }
        // A platform violating the one-tap/one-producer contract must fail closed,
        // not race over a slot. Admission is nonblocking, including during stop.
        guard producers.compareExchange(expected: 0, desired: 1, ordering: .acquiringAndReleasing).exchanged else {
            drops.wrappingAdd(1, ordering: .relaxed)
            failed.store(true, ordering: .releasing)
            return false
        }
        defer { producers.store(0, ordering: .releasing) }
        guard accepting.load(ordering: .acquiring) else { return false }
        let write = writeIndex.load(ordering: .relaxed)
        let next = (write + 1) % slots.count
        let read = readIndex.load(ordering: .acquiring)
        let output = slots[write].buffer
        guard next != read, input.frameLength <= output.frameCapacity, input.format == output.format else {
            drops.wrappingAdd(1, ordering: .relaxed)
            failed.store(true, ordering: .releasing)
            return false
        }
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input.audioBufferList))
        output.frameLength = input.frameLength
        let destination = UnsafeMutableAudioBufferListPointer(output.mutableAudioBufferList)
        guard source.count == destination.count else {
            failed.store(true, ordering: .releasing)
            return false
        }
        for index in source.indices {
            guard source[index].mDataByteSize == destination[index].mDataByteSize,
                  let from = source[index].mData, let to = destination[index].mData else {
                failed.store(true, ordering: .releasing)
                return false
            }
            memcpy(to, from, Int(source[index].mDataByteSize))
        }
        writeIndex.store(next, ordering: .releasing)
        let count = (next - read + slots.count) % slots.count
        if count > highWater.load(ordering: .relaxed) { highWater.store(count, ordering: .relaxed) }
        return true
    }

    func recordCallback(nanoseconds: UInt64) {
        callbacks.wrappingAdd(1, ordering: .relaxed)
        var previous = maxNanoseconds.load(ordering: .relaxed)
        while nanoseconds > previous {
            let update = maxNanoseconds.compareExchange(expected: previous, desired: nanoseconds, ordering: .relaxed)
            if update.exchanged { break }
            previous = update.original
        }
    }

    fileprivate func consume(_ body: (PCMSlot) throws -> Void) rethrows {
        while true {
            let read = readIndex.load(ordering: .relaxed)
            guard read != writeIndex.load(ordering: .acquiring) else { return }
            try body(slots[read])
            readIndex.store((read + 1) % slots.count, ordering: .releasing)
        }
    }

    /// Consumer-only close. Waiting happens on the writer queue, never on the tap.
    func close() {
        accepting.store(false, ordering: .releasing)
        while producers.load(ordering: .acquiring) != 0 { Thread.sleep(forTimeInterval: 0.0001) }
    }
}

/// All mutable encoder state is inside Mutex, and its operations run on one
/// serial queue. The mutex establishes checked Sendable ownership; it is never
/// touched by the tap. Notifications are bounded and drained by one consumer.
final class AudioWriter: Sendable {
    private static let log = Logger(subsystem: AdapterLog.subsystem, category: "audio")
    private let id: DictationID
    private let queue = DispatchQueue(label: "app_speech_to_text.audio-writer", qos: .userInitiated)
    private let wakeup: any DispatchSourceUserDataAdd
    let ring: PCMBufferRing
    let chunks: AsyncStream<AudioClip>
    private let chunkContinuation: AsyncStream<AudioClip>.Continuation
    private let onFailure: @Sendable () -> Void
    private let onPauseEvent: @Sendable (PauseDetectorEvent) -> Void
    private let storage: Mutex<State>

    private struct State {
        let id: DictationID
        let destinationProvider: @Sendable (Int) -> URL
        let pauseDetector: PauseDetector?
        let converter: AVAudioConverter?
        let converted: AVAudioPCMBuffer
        var file: AVAudioFile?
        var chunkIndex = 0
        var chunkFrames: AVAudioFramePosition = 0
        var totalFrames: AVAudioFramePosition = 0
        var chunkContainsSpeech = false
        var failed = false
        var finished: Result<AudioClip, AudioCaptureFailure>?

        static let settings: [String: any Sendable] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]

        mutating func openFile() throws {
            let url = destinationProvider(chunkIndex)
            try PrivateFiles.directory(url.deletingLastPathComponent())
            try PrivateFiles.file(url, create: true)
            file = try AVAudioFile(forWriting: url, settings: Self.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
            try PrivateFiles.file(url)
        }

        mutating func write(_ buffer: AVAudioPCMBuffer) throws {
            guard let file else { throw AudioCaptureFailure.captureFailed }
            try file.write(from: buffer)
            chunkFrames += AVAudioFramePosition(buffer.frameLength)
            totalFrames += AVAudioFramePosition(buffer.frameLength)
        }

        mutating func process(_ slot: PCMSlot) throws {
            if let converter {
                let supplied = Mutex(false)
                var error: NSError?
                let status = converter.convert(to: converted, error: &error) { _, outStatus in
                    let alreadySupplied = supplied.withLock { value in
                        defer { value = true }
                        return value
                    }
                    outStatus.pointee = alreadySupplied ? .noDataNow : .haveData
                    return alreadySupplied ? nil : slot.buffer
                }
                guard status != .error, error == nil else { throw AudioCaptureFailure.captureFailed }
                try write(converted)
            } else {
                try write(slot.buffer)
            }
        }

        mutating func flushConverter() throws {
            guard let converter else { return }
            while true {
                var error: NSError?
                let status = converter.convert(to: converted, error: &error) { _, outStatus in
                    outStatus.pointee = .endOfStream
                    return nil
                }
                guard status != .error, error == nil else { throw AudioCaptureFailure.captureFailed }
                try write(converted)
                if status == .endOfStream || converted.frameLength == 0 { return }
            }
        }

        mutating func finalize() throws -> AudioClip {
            file = nil // Release the AAC encoder and close the container before reading it.
            // After a rollover, a user can stop during the next silent interval.
            // Do not send that empty audio to the provider; silence often produces
            // hallucinated filler such as "Grazie".
            if pauseDetector != nil && !chunkContainsSpeech {
                throw AudioCaptureFailure.recordingTooShort
            }
            let duration = Double(chunkFrames) / 16000
            guard duration >= 0.5 else { throw AudioCaptureFailure.recordingTooShort }
            let url = destinationProvider(chunkIndex)
            let verified = try AVAudioFile(forReading: url)
            guard verified.length > 0, verified.processingFormat.sampleRate == 16000,
                  verified.processingFormat.channelCount == 1 else { throw AudioCaptureFailure.captureFailed }
            // AVAudioFile closes on release without a throwing close API. Decode
            // the completed container in bounded blocks to detect finalization errors.
            guard let verification = AVAudioPCMBuffer(pcmFormat: verified.processingFormat, frameCapacity: 4096) else {
                throw AudioCaptureFailure.captureFailed
            }
            while verified.framePosition < verified.length {
                try verified.read(into: verification)
                guard verification.frameLength > 0 else { throw AudioCaptureFailure.captureFailed }
            }
            return AudioClip(id: id, url: url, duration: duration)
        }
    }

    init(id: DictationID, format: AVAudioFormat, destinationProvider: @escaping @Sendable (Int) -> URL,
         pauseThreshold: TimeInterval? = nil, capacity: Int = 8,
         onFailure: @escaping @Sendable () -> Void = {},
         onPauseEvent: @escaping @Sendable (PauseDetectorEvent) -> Void = { _ in }) throws {
        self.id = id
        ring = try PCMBufferRing(format: format, capacity: capacity)
        let outputCapacity = 8192 * 16000 / format.sampleRate + 256
        guard outputCapacity.isFinite, outputCapacity >= 1, outputCapacity <= Double(UInt32.max) else {
            throw AudioCaptureFailure.captureFailed
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(outputCapacity))
        else { throw AudioCaptureFailure.captureFailed }
        let converter = format == target ? nil : AVAudioConverter(from: format, to: target)
        guard format == target || converter != nil else { throw AudioCaptureFailure.captureFailed }
        var state = State(id: id, destinationProvider: destinationProvider,
                          pauseDetector: pauseThreshold.map { PauseDetector(configuration: .init(pauseThreshold: $0)) },
                          converter: converter, converted: converted)
        try state.openFile()
        storage = Mutex(state)
        // ponytail: queue file-backed chunk metadata without an artificial cap; disk capacity remains the ceiling.
        (chunks, chunkContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(Int.max))
        self.onFailure = onFailure
        self.onPauseEvent = onPauseEvent
        wakeup = DispatchSource.makeUserDataAddSource(queue: queue)
        wakeup.setEventHandler { [weak self] in self?.drain() }
        wakeup.resume()
    }

    var metrics: AudioCaptureMetrics { ring.metrics }

    /// Device reconfiguration makes the current stream unreliable, even if the
    /// already written prefix happens to be decodable.
    func fail() {
        queue.async { [self] in
            let notify = storage.withLock { state in
                guard !state.failed, state.finished == nil else { return false }
                state.failed = true
                state.file = nil
                return true
            }
            if notify { onFailure() }
        }
    }

    deinit {
        wakeup.cancel()
        chunkContinuation.finish()
    }

    func enqueue(_ buffer: AVAudioPCMBuffer) {
        let began = DispatchTime.now().uptimeNanoseconds
        ring.enqueue(buffer)
        wakeup.add(data: 1)
        ring.recordCallback(nanoseconds: DispatchTime.now().uptimeNanoseconds - began)
    }

    private func drain() {
        let didFail = storage.withLock { state -> Bool in
            guard !state.failed, state.finished == nil else { return false }
            do {
                guard !ring.hasFailed else { throw AudioCaptureFailure.captureFailed }
                try ring.consume { slot in
                    try state.process(slot)
                    let buffer = state.converter == nil ? slot.buffer : state.converted
                    let event = state.pauseDetector?.process(power: Self.power(buffer), timestamp: Double(state.totalFrames) / 16000)
                    if event == .voiceOnset || event == .voiceResumed { state.chunkContainsSpeech = true }
                    // The finalized chunk itself marks the transition to transcription.
                    if let event, event != .pauseTriggered { onPauseEvent(event) }
                    if event == .pauseTriggered {
                        let chunk = try state.finalize()
                        guard case .enqueued = chunkContinuation.yield(chunk) else { throw AudioCaptureFailure.captureFailed }
                        state.chunkIndex += 1
                        state.chunkFrames = 0
                        state.chunkContainsSpeech = false
                        try state.openFile()
                    }
                }
                return false
            } catch {
                state.failed = true
                state.file = nil
                return true
            }
        }
        if didFail {
            Self.log.error("Audio writer failed for \(self.id.stringValue, privacy: .public); dropped buffers: \(self.metrics.droppedBuffers, privacy: .public)")
            onFailure()
        }
    }

    func finish() async -> Result<AudioClip, AudioCaptureFailure> {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                ring.close()
                drain()
                let result = storage.withLock { state -> Result<AudioClip, AudioCaptureFailure> in
                    if let finished = state.finished { return finished }
                    let result: Result<AudioClip, AudioCaptureFailure>
                    do {
                        guard !state.failed else { throw AudioCaptureFailure.captureFailed }
                        try state.flushConverter()
                        result = .success(try state.finalize())
                    } catch let failure as AudioCaptureFailure {
                        result = .failure(failure)
                    } catch {
                        result = .failure(.captureFailed)
                    }
                    state.file = nil
                    state.finished = result
                    return result
                }
                chunkContinuation.finish()
                wakeup.cancel()
                Self.log.info("Audio \(self.id.stringValue, privacy: .public): callback count: \(self.metrics.callbacks, privacy: .public), max ns: \(self.metrics.maximumCallbackNanoseconds, privacy: .public), queue peak: \(self.metrics.maximumQueuedBuffers, privacy: .public)")
                continuation.resume(returning: result)
            }
        }
    }

    /// A serial barrier for deterministic offline replay and measurement. Live
    /// capture only uses enqueue; it never waits for this barrier.
    func drainPendingBuffers() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                drain()
                continuation.resume()
            }
        }
    }

    private static func power(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return -160 }
        var energy: Float = 0
        for index in 0..<Int(buffer.frameLength) { energy += samples[index] * samples[index] }
        return min(0, max(-160, 10 * log10(max(energy / Float(buffer.frameLength), 1e-16))))
    }
}
