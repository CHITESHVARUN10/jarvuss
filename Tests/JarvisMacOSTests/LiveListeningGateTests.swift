import AVFoundation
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
        XCTAssertEqual(gate.startThresholdDB, gate.minimumStartDB)
        XCTAssertEqual(gate.continueThresholdDB, gate.minimumContinueDB)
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

    func testPhraseEndsOnSilenceSettledWordsOrLimit() {
        func reason(_ text: String, quiet: Double = 0, stable: Double = 0.3, lasting: Double = 2, inSession: Bool = false) -> String? {
            LiveEndpoint.reason(text: text, inSession: inSession, quietFor: quiet, stableFor: stable, lasting: lasting)
        }
        XCTAssertNil(reason("", quiet: 9, stable: 9, lasting: 99))
        XCTAssertNil(reason("Jarvis open Chrome", quiet: 0.4))
        XCTAssertEqual(reason("Jarvis open Chrome", quiet: 0.6), "silence")
        XCTAssertNil(reason("Jarvis open Chrome", quiet: 0.6, stable: 0.1), "words are still arriving")
        // A trailing verb or preposition is mid-command.
        XCTAssertNil(reason("Jarvis open", quiet: 0.9, stable: 0.9))
        XCTAssertEqual(reason("Jarvis open", quiet: 1.3, stable: 1.3), "silence")
        // A room that never goes quiet still ends the phrase.
        XCTAssertEqual(reason("Jarvis open Chrome", stable: 1.2), "speech finished")
        XCTAssertEqual(reason("words over music", stable: 0.1, lasting: 15), "phrase limit")
        // Whole one-shot commands run early, but only when Jarvis is addressed.
        XCTAssertEqual(reason("Jarvis, pause.", quiet: 0.25), "complete command")
        XCTAssertEqual(reason("some lyrics Jarvis pause", stable: 0.6), "complete command")
        XCTAssertEqual(reason("next song", quiet: 0.3, inSession: true), "complete command")
        XCTAssertNil(reason("pause", quiet: 0.3))
        XCTAssertNil(reason("Jarvis pause notifications", quiet: 0.3))
    }

    func testMeterHearsAVoiceOverLouderLowFrequencyRumble() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let meter = LiveVoiceMeter()
        var frame = 0
        func feed(seconds: Double, voice: Float) throws {
            for _ in 0..<Int(seconds * 100) {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
                buffer.frameLength = 160
                for index in 0..<160 {
                    let time = Float(frame) / 16_000; frame += 1
                    let sample = 0.02 * sin(2 * .pi * 60 * time) + Float.random(in: -0.001...0.001) + voice * sin(2 * .pi * 900 * time)
                    buffer.int16ChannelData![0][index] = Int16(sample * 32767)
                }
                meter.observe(buffer)
            }
        }
        try feed(seconds: 2, voice: 0)
        XCTAssertEqual(meter.lastVoiceAt, -.infinity, "rumble alone is not speech")
        try feed(seconds: 0.5, voice: 0.01)
        XCTAssertTrue(meter.lastVoiceAt.isFinite, "a voice quieter than the rumble must register")
        let ended = meter.lastVoiceAt
        try feed(seconds: 0.3, voice: 0) // decay
        let decayed = meter.lastVoiceAt
        try feed(seconds: 1, voice: 0)
        XCTAssertEqual(meter.lastVoiceAt, decayed, "speech must read as finished once only rumble remains")
        XCTAssertGreaterThanOrEqual(decayed, ended)
    }

    func testSettledWordsAreHandedOverOnceAndLaterSpeechIsKept() {
        var segments = SpeechSegments()
        segments.update(start: 0, end: 1, text: "Jarvis open", isFinal: false)
        segments.update(start: 0, end: 2, text: "Jarvis open Chrome", isFinal: true)
        segments.update(start: 2.5, end: 3, text: "pause", isFinal: false)
        let settled = segments.takeSettled()
        XCTAssertEqual(settled.text, "Jarvis open Chrome")
        XCTAssertEqual(settled.end, 2)
        XCTAssertEqual(segments.text, "pause")
        XCTAssertEqual(segments.takeSettled().text, "pause", "unsettled words are still delivered")
        XCTAssertEqual(segments.text, "")
    }

    func testDrainingAudioCannotEndAPhraseInTheNextSession() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let old = SpeechAudioInput(format: format) { XCTFail($0) }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3200))
        buffer.frameLength = 3200
        for frame in 0..<6 {
            let amplitude = frame < 4 ? 30.0 : 3000.0
            for i in 0..<3200 {
                buffer.int16ChannelData![0][i] = Int16(amplitude * sin(2 * .pi * 900 * Double(i) / 16_000))
            }
            old.ingest(buffer)
        }
        old.finish()
        let next = SpeechAudioInput(format: format) { XCTFail($0) }
        defer { next.finish() }
        for await _ in old.stream {}
        XCTAssertGreaterThanOrEqual(old.meter.voiced, 0.3)
        XCTAssertEqual(next.meter.voiced, 0)
        XCTAssertEqual(next.meter.lastVoiceAt, -.infinity)
    }

    func testLaterFinalDoesNotDiscardEarlierWords() {
        var segments = SpeechSegments()
        segments.update(start: 0, end: 1, text: "Jarvis open")
        segments.update(start: 1, end: 2, text: "Notes", isFinal: true)
        XCTAssertEqual(segments.takeSettled().text, "Jarvis open Notes")
        XCTAssertEqual(segments.text, "")
    }

    func testFinalPrefixWaitsForTheTargetAndLeavesTheNextCommandAlone() {
        var segments = SpeechSegments()
        segments.update(start: 0, end: 1, text: "Jarvis open", isFinal: true)
        segments.update(start: 1, end: 2, text: "Notes")
        XCTAssertFalse(segments.isSettled(through: 2))
        var timedOut = segments
        XCTAssertEqual(timedOut.takeSettled(through: 2).text, "Jarvis open Notes")
        segments.update(start: 1, end: 2, text: "Photos", isFinal: true)
        segments.update(start: 2, end: 3, text: "pause", isFinal: true)
        XCTAssertTrue(segments.isSettled(through: 2))
        XCTAssertEqual(segments.takeSettled(through: 2).text, "Jarvis open Photos")
        XCTAssertEqual(segments.text, "pause")
    }

    func testZeroDurationFinalIsDeliveredOnlyOnce() {
        var segments = SpeechSegments()
        segments.update(start: 1, end: 1, text: "pause", isFinal: true)
        XCTAssertEqual(segments.takeSettled().text, "pause")
        XCTAssertEqual(segments.takeSettled().text, "")
    }

    func testMisheardAppNamesResolveOnlyToOneInstalledApp() {
        let apps = SpokenAppMatcher(names: ["Google Chrome", "WhatsApp", "Brave Browser", "Spotify", "Safari", "Docker", "Notes"])
        XCTAssertEqual(apps.repair("Open groom"), "open Google Chrome")
        XCTAssertEqual(apps.repair("closed chrome"), "close chrome")
        for unchanged in ["open chrome", "open Safari", "open youtube", "open downloads", "play chrome hearts", "open room", "take me to downloads"] {
            XCTAssertEqual(apps.repair(unchanged), unchanged)
        }
    }

    func testOnlyTheWordsAddressedToJarvisAreCommands() {
        func commands(_ text: String) -> [String] {
            AppState.commandsAddressedToJarvis(text) { $0.lowercased().hasPrefix("open") }
        }
        XCTAssertEqual(commands("Jarvis open Chrome"), ["open Chrome"])
        XCTAssertEqual(commands("so I told him Jarvis open Chrome"), ["open Chrome"])
        XCTAssertEqual(commands("Jarvis open Chrome Jarvis pause"), ["open Chrome", "pause"])
        XCTAssertEqual(commands("open Chrome Jarvis"), ["open Chrome"])
        XCTAssertEqual(commands("I was talking about Jarvis"), [])
        XCTAssertEqual(commands("Jarvis."), [])
        XCTAssertEqual(commands("Open Jarvis"), [])
        // The name inside a request belongs to it.
        XCTAssertEqual(commands("Open the thread that is running in T3 code in Jarvis code"), ["Open the thread that is running in T3 code in Jarvis code"])
        XCTAssertEqual(commands("Jarvis open the thread in Jarvis code"), ["open the thread in Jarvis code"])
        XCTAssertEqual(commands("open the thread from the side bar Jarvis cool"), ["open the thread from the side bar Jarvis cool"])
        XCTAssertEqual(commands("open the project Jarvis"), ["open the project Jarvis"])
        XCTAssertEqual(commands("Jarvis, type please check it"), ["type please check it"])
        // Cleaning keeps the name and the words of a message too.
        for text in ["open the thread from the side bar Jarvis cool", "type please check the small screens in T3 code"] {
            XCTAssertEqual(TranscriptSanitizer.cleanVoiceSegment(text), text)
        }
        XCTAssertEqual(commands("open Chrome Jarvis please"), ["please"])
        XCTAssertEqual(commands("open the door Jarvis what time is it"), ["what time is it"])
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

    @MainActor func testAssistantRequestsNeedNoWakeWordButTalkIsIgnored() {
        for text in ["click continue", "where do I change the font", "can you summarize this page", "scroll down", "I want to write a new email", "minimise the window",
                     "mention all of them which it has mentioned in the response if you see at the top where it has mentioned 2GB each the whole line",
                     "if you see my screen currently there is three tables in the first table the last row I want those all", "there are two of them I wanted to delete both"] {
            XCTAssertTrue(AppState.isRequest(text), text)
        }
        for text in ["yeah", "she said it was fine", "I think so", "how come", "that was a good film", "um", "it was raining the whole day and we stayed inside", "if you see her say hello"] {
            XCTAssertFalse(AppState.isRequest(text), text)
        }
    }
}
