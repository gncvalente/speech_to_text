import Foundation
import Testing

@testable import DictationKit

@Suite("PauseDetector")
struct PauseDetectorTests {

    @Test("Invalid configuration falls back to finite safe defaults")
    func validatesConfiguration() {
        let config = PauseDetectorConfiguration(pauseThreshold: -.infinity, minSpeechDuration: -1,
                                                initialNoiseFloor: .nan, speechThresholdOffset: -10,
                                                minSpeechThreshold: .infinity, adaptationRate: 2)
        #expect(config == PauseDetectorConfiguration())
        #expect(PauseDetectorConfiguration(adaptationRate: 0).adaptationRate == 0)
        #expect(PauseDetectorConfiguration(adaptationRate: 1).adaptationRate == 1)
    }

    @Test("Out-of-order and non-finite timestamps cannot corrupt durations; reset accepts a fresh timeline")
    func validatesMonotonicTimeline() {
        let detector = PauseDetector()
        #expect(detector.process(power: -30, timestamp: 100) == .voiceOnset)
        #expect(detector.process(power: -58, timestamp: 99) == nil)
        #expect(detector.process(power: -58, timestamp: .infinity) == nil)
        #expect(detector.process(power: -58, timestamp: .nan) == nil)
        #expect(detector.state == .speaking)
        #expect(detector.process(power: -58, timestamp: 102) == .silenceStarted)
        #expect(detector.speechDuration == 2)
        detector.reset()
        #expect(detector.process(power: -30, timestamp: 0) == .voiceOnset)
    }

    @Test("Concurrent processing and reset keep the detector state protected")
    func concurrentProcessAndReset() async {
        let detector = PauseDetector()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<100 {
                        detector.process(power: -30)
                        detector.reset()
                        detector.process(power: -58)
                    }
                }
            }
        }
        #expect(detector.noiseFloor.isFinite)
        #expect(detector.speechDuration >= 0)
        #expect(detector.pauseDuration >= 0)
    }

    @Test("Auto-calibrating noise floor adapts toward ambient level and speech threshold updates dynamically")
    func autoCalibratingNoiseFloorAdaptsDynamically() {
        let config = PauseDetectorConfiguration(
            pauseThreshold: 1.5,
            minSpeechDuration: 0.5,
            initialNoiseFloor: -55.0,
            speechThresholdOffset: 10.0,
            minSpeechThreshold: -50.0,
            adaptationRate: 0.1
        )
        let detector = PauseDetector(configuration: config)

        #expect(detector.state == .listening)
        #expect(detector.noiseFloor == -55.0)
        #expect(detector.speechThreshold == -45.0)

        // Process ambient noise of -60 dBFS
        let event = detector.process(power: -60.0, timestamp: 0.1)
        #expect(event == nil)
        #expect(detector.state == .listening)

        // Noise floor must adapt toward -60.0 dBFS
        #expect(detector.noiseFloor < -55.0)
        #expect(detector.noiseFloor > -60.0)

        // Speech threshold must update dynamically
        #expect(detector.speechThreshold < -45.0)
        #expect(detector.speechThreshold == max(detector.noiseFloor + 10.0, -50.0))

        // Multiple ambient readings converge closer to -60.0
        for i in 2...10 {
            detector.process(power: -60.0, timestamp: Double(i) * 0.1)
        }
        #expect(detector.noiseFloor < -57.0)
    }

    @Test("Voice onset transitions state from .listening to .speaking and records start time")
    func voiceOnsetTransitionsToSpeaking() {
        let detector = PauseDetector()

        #expect(detector.state == .listening)
        #expect(detector.speechStartTime == nil)

        let event = detector.process(power: -30.0, timestamp: 1.0)

        #expect(event == .voiceOnset)
        #expect(detector.state == .speaking)
        #expect(detector.speechStartTime != nil)
    }

    @Test("Short speech burst (< 0.5s) is discarded as transient noise without entering pause timer")
    func transientNoiseBurstDiscarded() {
        let detector = PauseDetector()

        // Voice onset at t = 1.0
        let onsetEvent = detector.process(power: -30.0, timestamp: 1.0)
        #expect(onsetEvent == .voiceOnset)
        #expect(detector.state == .speaking)

        // Power drops below speech threshold at t = 1.1s (duration = 0.1s < 0.5s)
        let dropEvent = detector.process(power: -58.0, timestamp: 1.1)

        #expect(dropEvent == .transientNoiseDiscarded)
        #expect(detector.state == .listening)
        #expect(detector.speechStartTime == nil)
        #expect(detector.pauseStartTime == nil)
    }

    @Test("Natural intra-sentence pause (< 1.5s) does not trigger pause and speech remains contiguous")
    func intraSentencePauseDoesNotTriggerPause() {
        let detector = PauseDetector()

        // Speech active for 2.0s (t = 1.0 to t = 3.0)
        _ = detector.process(power: -30.0, timestamp: 1.0)
        _ = detector.process(power: -30.0, timestamp: 2.0)
        _ = detector.process(power: -30.0, timestamp: 3.0)
        #expect(detector.state == .speaking)

        // Power drops to -58 dBFS at t = 3.0s (silence starts)
        let silenceEvent = detector.process(power: -58.0, timestamp: 3.0)
        #expect(silenceEvent == .silenceStarted)
        #expect(detector.state == .pausing)

        // Silence continues for 0.8s (t = 3.8s)
        let intermediateEvent = detector.process(power: -58.0, timestamp: 3.8)
        #expect(intermediateEvent == nil)
        #expect(detector.state == .pausing)

        // Voice resumes at t = 3.8s (above threshold)
        let resumeEvent = detector.process(power: -30.0, timestamp: 3.8)
        #expect(resumeEvent == .voiceResumed)
        #expect(detector.state == .speaking)
        #expect(detector.pauseStartTime == nil)
    }

    @Test("Sustained technical pause (>= 1.5s) emits .pauseTriggered and resets state for next chunk")
    func sustainedTechnicalPauseTriggersPause() {
        let detector = PauseDetector()

        // Speech active for 2.0s
        _ = detector.process(power: -30.0, timestamp: 1.0)
        _ = detector.process(power: -30.0, timestamp: 3.0)
        #expect(detector.state == .speaking)

        // Silence starts at t = 3.0
        let silenceEvent = detector.process(power: -58.0, timestamp: 3.0)
        #expect(silenceEvent == .silenceStarted)
        #expect(detector.state == .pausing)

        // Silence at 1.0s (t = 4.0) -> not yet 1.5s
        let intermediateEvent = detector.process(power: -58.0, timestamp: 4.0)
        #expect(intermediateEvent == nil)
        #expect(detector.state == .pausing)

        // Silence reaches 1.5s (t = 4.5)
        let pauseEvent = detector.process(power: -58.0, timestamp: 4.5)
        #expect(pauseEvent == .pauseTriggered)

        // State machine resets for next chunk
        #expect(detector.state == .listening)
        #expect(detector.speechStartTime == nil)
        #expect(detector.pauseStartTime == nil)
    }

    @Test("Configurable pause threshold triggers only when custom duration is reached")
    func configurablePauseThreshold() {
        let config = PauseDetectorConfiguration(pauseThreshold: 2.0)
        let detector = PauseDetector(configuration: config)

        // Speech for 2.0s
        _ = detector.process(power: -30.0, timestamp: 0.0)
        _ = detector.process(power: -30.0, timestamp: 2.0)

        // Silence starts at t = 2.0
        _ = detector.process(power: -58.0, timestamp: 2.0)
        #expect(detector.state == .pausing)

        // At 1.5s silence (t = 3.5), must NOT trigger because threshold is 2.0s
        let at1_5 = detector.process(power: -58.0, timestamp: 3.5)
        #expect(at1_5 == nil)
        #expect(detector.state == .pausing)

        // At 2.0s silence (t = 4.0), triggers exactly
        let at2_0 = detector.process(power: -58.0, timestamp: 4.0)
        #expect(at2_0 == .pauseTriggered)
        #expect(detector.state == .listening)
    }

    @Test("Reset clears speech and pause timing back to listening state")
    func resetClearsTimers() {
        let detector = PauseDetector()

        _ = detector.process(power: -30.0, timestamp: 0.0)
        _ = detector.process(power: -30.0, timestamp: 2.0)
        _ = detector.process(power: -58.0, timestamp: 2.0)
        #expect(detector.state == .pausing)

        detector.reset()

        #expect(detector.state == .listening)
        #expect(detector.speechStartTime == nil)
        #expect(detector.pauseStartTime == nil)
        #expect(detector.speechDuration == 0)
        #expect(detector.pauseDuration == 0)
    }

    @Test("NaN and infinite power inputs are safely ignored without altering state")
    func nanAndInfinitePowerIgnored() {
        let detector = PauseDetector()
        #expect(detector.process(power: .nan) == nil)
        #expect(detector.process(power: .infinity) == nil)
        #expect(detector.process(power: -.infinity) == nil)
        #expect(detector.state == .listening)
    }
}
