import AVFoundation
import Foundation
import Testing
import Synchronization
import DictationKit
@testable import DictationAdapters

@Suite("Audio writer")
struct AudioWriterTests {
    @Test("Repeatable synthetic callback latency benchmark",
          .enabled(if: ProcessInfo.processInfo.environment["RUN_AUDIO_BENCHMARKS"] == "1"))
    func callbackLatencyBenchmark() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let format = try format()
        let input = try buffer(format, frames: 2048)
        let settings: [String: Any] = [AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 16000.0,
                                       AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
        // Isolate the operation removed from the old tap. This synchronous-write
        // baseline excludes its other work (conversion, locks and pause detection).
        let baseline = try AVAudioFile(forWriting: dir.appendingPathComponent("baseline.m4a"), settings: settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
        var synchronous: [UInt64] = []
        for _ in 0..<256 {
            let start = DispatchTime.now().uptimeNanoseconds
            try baseline.write(from: input)
            synchronous.append(DispatchTime.now().uptimeNanoseconds - start)
        }
        let writer = try AudioWriter(id: DictationID(), format: format,
                                     destinationProvider: { _ in dir.appendingPathComponent("queued.m4a") })
        var queued: [UInt64] = []
        for index in 0..<256 {
            let start = DispatchTime.now().uptimeNanoseconds
            writer.enqueue(input)
            queued.append(DispatchTime.now().uptimeNanoseconds - start)
            if index % 4 == 3 { await writer.drainPendingBuffers() }
        }
        _ = try await writer.finish().get()
        synchronous.sort()
        queued.sort()
        print("AUDIO_BENCHMARK samples=256 frames=2048 rate=16000 synchronous_write_p50_ns=\(synchronous[128]) synchronous_write_p95_ns=\(synchronous[243]) callback_p50_ns=\(queued[128]) callback_p95_ns=\(queued[243]) callback_max_ns=\(writer.metrics.maximumCallbackNanoseconds) drops=\(writer.metrics.droppedBuffers) queue_peak=\(writer.metrics.maximumQueuedBuffers)")
        #expect(writer.metrics.droppedBuffers == 0)
        #expect(writer.metrics.maximumQueuedBuffers <= 8)
    }

    private func format(rate: Double = 16000, channels: AVAudioChannelCount = 1) throws -> AVAudioFormat {
        try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false))
    }

    private func buffer(_ format: AVAudioFormat, amplitude: Float = 0.1, frames: AVAudioFrameCount = 8192) throws -> AVAudioPCMBuffer {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try #require(buffer.floatChannelData)
        for channel in 0..<Int(format.channelCount) {
            for index in 0..<Int(frames) { channels[channel][index] = amplitude }
        }
        return buffer
    }

    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-writer-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Tap callback accepts audio away from the main actor")
    func tapCallbackIsNonisolated() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let format = try format()
        let writer = try AudioWriter(id: DictationID(), format: format,
                                     destinationProvider: { _ in dir.appendingPathComponent("capture.m4a") })
        let callback = Mutex(AVAudioCapture.tapBlock(for: writer))
        let input = Mutex(try buffer(format))

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue(label: "app_speech_to_text.tap-regression").async {
                #expect(!Thread.isMainThread)
                callback.withLock { callback in
                    input.withLock { callback($0, AVAudioTime()) }
                }
                continuation.resume()
            }
        }

        let clip = try await writer.finish().get()
        #expect(abs(clip.duration - 8192 / 16000) < 0.001)
        #expect(writer.metrics.callbacks == 1)
    }

    @Test("Real AAC output closes before return and duration counts samples, including resampling", arguments: [16000.0, 48000.0])
    func realEncoderAndResampling(rate: Double) async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("capture.m4a")
        let inputFormat = try format(rate: rate, channels: rate == 48000 ? 2 : 1)
        let writer = try AudioWriter(id: DictationID(), format: inputFormat, destinationProvider: { _ in url })
        let input = try buffer(inputFormat)
        for _ in 0..<5 { writer.enqueue(input) }
        let clip = try await writer.finish().get()
        #expect(abs(clip.duration - 40960 / rate) < 0.002)
        let file = try AVAudioFile(forReading: clip.url)
        #expect(file.processingFormat.sampleRate == 16000)
        #expect(file.processingFormat.channelCount == 1)
        #expect(file.length > 0)
        let decoded = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: decoded)
        #expect(decoded.frameLength > 0)
        #expect(writer.metrics.callbacks == 5)
        #expect(writer.metrics.droppedBuffers == 0)
        #expect(writer.metrics.maximumQueuedBuffers <= 8)
        #expect(writer.metrics.maximumCallbackNanoseconds > 0)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test("Ring capacity is fixed; overflow and oversized buffers fail instead of dropping silently")
    func ringBounds() throws {
        let format = try format()
        let input = try buffer(format)
        let ring = try PCMBufferRing(format: format, capacity: 1)
        #expect(ring.enqueue(input))
        #expect(!ring.enqueue(input))
        #expect(ring.hasFailed)
        #expect(ring.metrics.droppedBuffers == 1)
        #expect(ring.metrics.maximumQueuedBuffers == 1)
        let small = try PCMBufferRing(format: format, frameCapacity: 100)
        #expect(!small.enqueue(input))
        #expect(small.hasFailed)
        small.close()
        #expect(!small.enqueue(input))
    }

    @Test("Pause rollover publishes only finalized files and stop drains trailing samples")
    func rolloverAndStop() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let format = try format()
        let writer = try AudioWriter(id: DictationID(), format: format,
                                     destinationProvider: { dir.appendingPathComponent("chunk_\($0).m4a") }, pauseThreshold: 0.5)
        let speech = try buffer(format)
        let silence = try buffer(format, amplitude: 0)
        writer.enqueue(speech)
        writer.enqueue(speech)
        writer.enqueue(silence)
        writer.enqueue(silence)
        writer.enqueue(speech)
        let trailing = try await writer.finish().get()
        var chunks: [AudioClip] = []
        for await chunk in writer.chunks {
            #expect(try AVAudioFile(forReading: chunk.url).length > 0)
            chunks.append(chunk)
        }
        #expect(chunks.count == 1)
        #expect(chunks.first?.url.lastPathComponent == "chunk_0.m4a")
        #expect(trailing.url.lastPathComponent == "chunk_1.m4a")
        #expect(abs(trailing.duration - 0.512) < 0.001)
    }

    @Test("A silent trailing chunk after rollover is not finalized")
    func silentTrailingChunkIsIgnored() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let format = try format()
        let writer = try AudioWriter(id: DictationID(), format: format,
                                     destinationProvider: { dir.appendingPathComponent("chunk_\($0).m4a") }, pauseThreshold: 0.5)
        let speech = try buffer(format)
        let silence = try buffer(format, amplitude: 0)
        writer.enqueue(speech)
        writer.enqueue(speech)
        writer.enqueue(silence)
        writer.enqueue(silence)

        #expect(await writer.finish() == .failure(.recordingTooShort))
        var chunks: [AudioClip] = []
        for await chunk in writer.chunks { chunks.append(chunk) }
        #expect(chunks.count == 1)
        #expect(chunks[0].url.lastPathComponent == "chunk_0.m4a")
    }

    @Test("Short capture reports too-short and leaves unlink to the store")
    func shortFileIsNotUnlinkedByCapture() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("short.m4a")
        let format = try format()
        let writer = try AudioWriter(id: DictationID(), format: format, destinationProvider: { _ in url })
        writer.enqueue(try buffer(format, frames: 1000))
        #expect(await writer.finish() == .failure(.recordingTooShort))
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Rollover file creation failure is terminal and keeps already completed audio")
    func rolloverFailureIsTerminal() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let valid = dir.appendingPathComponent("first.m4a")
        let blocked = dir.appendingPathComponent("not-a-directory")
        try Data([1]).write(to: blocked)
        let failures = Mutex(0)
        let format = try format()
        let writer = try AudioWriter(id: DictationID(), format: format,
                                     destinationProvider: { $0 == 0 ? valid : blocked.appendingPathComponent("next.m4a") },
                                     pauseThreshold: 0.5, onFailure: { failures.withLock { $0 += 1 } })
        let speech = try buffer(format)
        let silence = try buffer(format, amplitude: 0)
        writer.enqueue(speech)
        writer.enqueue(speech)
        writer.enqueue(silence)
        writer.enqueue(silence)
        #expect(await writer.finish() == .failure(.captureFailed))
        #expect(failures.withLock { $0 } == 1)
        #expect(try AVAudioFile(forReading: valid).length > 0)
        #expect(await writer.finish() == .failure(.captureFailed))
    }

    @Test("Concurrent finish calls return the same closed file once")
    func concurrentFinish() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("concurrent.m4a")
        let format = try format()
        let writer = try AudioWriter(id: DictationID(), format: format, destinationProvider: { _ in url })
        writer.enqueue(try buffer(format))
        async let first = writer.finish()
        async let second = writer.finish()
        let results = await (first, second)
        #expect(results.0 == results.1)
        #expect(try results.0.get().url == url)
        writer.enqueue(try buffer(format)) // A late callback cannot reopen or extend the file.
        #expect(await writer.finish() == results.0)
    }

    @Test("A writer notified of device loss returns failure even with a decodable prefix")
    func deviceLossDoesNotReturnPartialSuccess() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("device-loss.m4a")
        let format = try format()
        let writer = try AudioWriter(id: DictationID(), format: format, destinationProvider: { _ in url })
        writer.enqueue(try buffer(format))
        writer.fail()
        #expect(await writer.finish() == .failure(.captureFailed))
    }
}
