import XCTest
@testable import JarvisMacOS

final class LiveListeningGateTests: XCTestCase {
    private let tick: TimeInterval = 0.1

    /// Drives the gate like AppState does and returns the voice decision per level.
    private func run(_ gate: inout AdaptiveVoiceGate, levels: [Float], voice: inout Bool) -> [Bool] {
        levels.map { level in
            gate.observe(level, inVoice: voice, elapsed: tick)
            voice = gate.isVoice(level, wasVoice: voice)
            return voice
        }
    }

    func testNoisyRoomSilenceNeverOpensARecording() {
        // Measured on a real Mac: background sits at -41 dB with ±1 dB jitter,
        // which the old fixed -42 dB start threshold read as speech.
        var gate = AdaptiveVoiceGate()
        var voice = false
        let room = (0..<200).map { Float(-41.5) + Float($0 % 3) * 0.6 }
        XCTAssertFalse(run(&gate, levels: room, voice: &voice).contains(true))
        XCTAssertEqual(gate.noiseFloorDB, -41, accuracy: 1.5)
    }

    func testNoisyRoomSpeechStartsAndEndsWhenTheSpeakerStops() {
        var gate = AdaptiveVoiceGate()
        var voice = false
        _ = run(&gate, levels: Array(repeating: -41, count: 30), voice: &voice)
        let speech = run(&gate, levels: Array(repeating: -33, count: 20), voice: &voice)
        XCTAssertTrue(speech.allSatisfy { $0 }, "speech 8 dB over the room must read as voice")
        let after = run(&gate, levels: Array(repeating: -41, count: 5), voice: &voice)
        XCTAssertFalse(after.last!, "returning to the room level must end the recording (old gate needed -50 dB)")
    }

    func testQuietRoomKeepsTheOriginalThresholds() {
        var gate = AdaptiveVoiceGate()
        var voice = false
        _ = run(&gate, levels: Array(repeating: -70, count: 30), voice: &voice)
        XCTAssertEqual(gate.startThresholdDB, AdaptiveVoiceGate.minimumStartDB)
        XCTAssertEqual(gate.continueThresholdDB, AdaptiveVoiceGate.minimumContinueDB)
        XCTAssertFalse(run(&gate, levels: [-45], voice: &voice)[0])
        XCTAssertTrue(run(&gate, levels: [-38], voice: &voice)[0])
    }

    func testCalibrationIgnoresSpeechAndDigitalSilenceAtMicStart() {
        var gate = AdaptiveVoiceGate()
        var voice = false
        XCTAssertFalse(run(&gate, levels: [-160, -160, -41, -41, -41], voice: &voice).contains(true))
        XCTAssertTrue(gate.isCalibrating)
        _ = run(&gate, levels: Array(repeating: -41, count: 5), voice: &voice)
        XCTAssertFalse(gate.isCalibrating)
    }

    func testStreamingRecordingEndsOnStableTranscriptOrLimit() {
        func reason(silence: Double = 0, partial: String = "", stable: Double = 0, length: Double = 1) -> String? {
            AppState.streamingEndReason(silence: silence, silenceNeeded: 0.65, partial: partial,
                                        partialStableFor: stable, recordingFor: length)
        }
        XCTAssertEqual(reason(silence: 0.7), "silence detected")
        XCTAssertEqual(reason(partial: "Jarvis open Chrome", stable: 1.5), "speech finished")
        XCTAssertNil(reason(partial: "Jarvis open", stable: 0.6))
        XCTAssertNil(reason(partial: "", stable: 5, length: 5))
        XCTAssertEqual(reason(partial: "", length: 6), "no speech heard")
        XCTAssertEqual(reason(partial: "Jarvis open the", stable: 0.5, length: 15), "recording limit reached")
    }

    func testMisheardWakeWordsBecomeJarvis() {
        let cases = [
            "Jervis, open Chrome.": "Jarvis, open Chrome.",
            "Javis open Spotify": "Jarvis open Spotify",
            "Travis, what time is it?": "Jarvis, what time is it?",
            "Hey Travis open notes": "Hey Jarvis open notes",
            "Jarvis's open Safari": "Jarvis open Safari",
            "jar vis close Brave": "Jarvis close Brave",
        ]
        for (heard, expected) in cases {
            let canonical = TranscriptSanitizer.canonicalizeWakeWord(heard)
            XCTAssertEqual(canonical, expected)
            XCTAssertTrue(TranscriptSanitizer.containsWakeWord(canonical))
        }
        // Names only count as the wake word at the start of an utterance.
        XCTAssertEqual(TranscriptSanitizer.canonicalizeWakeWord("Call Travis now"), "Call Travis now")
        XCTAssertEqual(TranscriptSanitizer.canonicalizeWakeWord("open Chrome"), "open Chrome")
    }
}
