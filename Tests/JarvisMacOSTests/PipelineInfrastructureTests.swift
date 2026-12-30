import AVFoundation
import XCTest
@testable import JarvisMacOS

final class PipelineInfrastructureTests: XCTestCase {
    func testStreamingHypothesesReplaceOverlapsAndKeepAdjacentSegments() {
        var segments = SpeechSegments()
        segments.update(start: 0, end: 1, text: "open")
        segments.update(start: 0, end: 1, text: "Open Chrome.")
        segments.update(start: 1, end: 2, text: "Then play music.")
        XCTAssertEqual(segments.text, "Open Chrome. Then play music.")
        segments.update(start: 0, end: 2, text: "Open Chrome, then play music.")
        XCTAssertEqual(segments.text, "Open Chrome, then play music.")
    }

    func testAudioIsCopiedAndFinishDrainsAcceptedBuffers() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false))
        let target = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false))
        let input = SpeechAudioInput(format: target) { _ in XCTFail("Unexpected conversion failure") }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        for i in 0..<160 { buffer.floatChannelData![0][i] = 0.25 }
        input.ingest(buffer)
        for i in 0..<160 { buffer.floatChannelData![0][i] = 0.5 }
        input.ingest(buffer)
        input.finish()
        var values: [Float] = []
        for await audio in input.stream {
            let pcm = audio.buffer
            withExtendedLifetime(pcm) { values.append(Float(pcm.int16ChannelData![0][0]) / 32768) }
        }
        XCTAssertEqual(values, [0.25, 0.5])
    }

    func testBudgetCancellationDoesNotLeakCapacity() async throws {
        let budget = InferenceBudget(capacity: 1)
        let first = try await budget.acquire()
        let waiting = Task { try await budget.acquire() }
        await Task.yield()
        waiting.cancel()
        do { _ = try await waiting.value; XCTFail("Cancelled admission succeeded") }
        catch is CancellationError {} catch { XCTFail("Unexpected \(error)") }
        await budget.release(first)
        let next = try await budget.acquire()
        await budget.release(next)
    }

    func testOptionalInferenceRefusedDuringSpeechAndPressure() async throws {
        let budget = InferenceBudget()
        await budget.setSpeechActive(true)
        do { _ = try await budget.acquire(.optional); XCTFail("Formatting admitted during speech") } catch {}
        let interactive = try await budget.acquire(.interactive)
        await budget.release(interactive)
        await budget.setSpeechActive(false)
        await budget.setPressure(true)
        do { _ = try await budget.acquire(.optional); XCTFail("Formatting admitted under memory pressure") } catch {}
        await budget.setPressure(false)
        let optional = try await budget.acquire(.optional)
        await budget.release(optional)
    }

    func testDiagnosticRotationAndPrivatePermissions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PipelineEventStore(directory: directory, limit: 1)
        store.append(["stage": "first"]); store.flush()
        store.append(["stage": "second"]); store.flush()
        let current = directory.appendingPathComponent("pipeline.jsonl")
        let previous = directory.appendingPathComponent("pipeline.previous.jsonl")
        XCTAssertTrue(try String(contentsOf: current).contains("second"))
        XCTAssertTrue(try String(contentsOf: previous).contains("first"))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: current.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testReviewedCorrectionPersistsWithoutOverwriting() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let correction = CommandCorrection(heard: "open chant gpt", intended: "open ChatGPT", cause: .transcription)
        try await correction.save(directory: directory)
        do { try await correction.save(directory: directory); XCTFail("Overwrote reviewed correction") } catch {}
        let url = directory.appendingPathComponent(correction.id.uuidString + ".json")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        XCTAssertEqual(saved["intended"] as? String, "open ChatGPT")
    }

    func testAcceptedRequestsAreNotReportedAsVerified() {
        XCTAssertEqual(ActionResult(action: .openURL("https://example.com"), success: true, message: "Opening").verification, .submitted)
        XCTAssertEqual(ControllerResult(message: "Failed", success: false, verification: .verified).verification, .failed)
    }

    func testGeneratedModelArgumentsCannotReplaceExplicitSongOrFilename() {
        XCTAssertEqual(IntentActionMapper.map([["name": "media.play_song", "args": ["title": "Invented"]]], sourceText: "play Rare Song by AB"), [.mediaControl(.playSong("Rare Song by AB"))])
        XCTAssertEqual(IntentActionMapper.map([["name": "file.create", "args": ["name": "wrong.txt"]]], sourceText: "create file CaseSensitive.TXT"), [.createFile("CaseSensitive.TXT")])
        XCTAssertEqual(IntentActionMapper.map([["name": "web.search", "args": ["engine": "Google", "query": "wrong"]]], sourceText: "search Google for CaseSensitive_API"), [.searchWeb(engine: "Google", query: "CaseSensitive_API")])
        XCTAssertEqual(IntentActionMapper.map([["name": "app.open", "args": ["name": "Spotify"]]], sourceText: "open Chrome"), [.openApp("Google Chrome")])
    }

    func testOldRoutineDefaultsToIndependentSteps() throws {
        let id = UUID()
        let data = Data("{\"id\":\"\(id)\",\"type\":\"pause\",\"value\":\"\"}".utf8)
        XCTAssertFalse(try JSONDecoder().decode(AutomationAction.self, from: data).requiresPreviousSuccess)
        let action = AutomationAction(type: .pause, requiresPreviousSuccess: true)
        XCTAssertTrue(try JSONDecoder().decode(AutomationAction.self, from: JSONEncoder().encode(action)).requiresPreviousSuccess)
    }

    /// Plays every WAV in a folder through the live listener in real time. Each
    /// file is named after its phrase, for example `Jarvis open Chrome.wav`.
    @MainActor
    func testLiveListenerHearsSpokenCommandsWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["JARVIS_LIVE_SPEECH_WAVS"] else {
            throw XCTSkip("Set JARVIS_LIVE_SPEECH_WAVS to a folder of recordings for the opt-in Apple speech test.")
        }
        let noise = Float(ProcessInfo.processInfo.environment["JARVIS_LIVE_SPEECH_NOISE"] ?? "") ?? 0.003
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }.sorted { $0.path < $1.path }
        let listener = LiveCommandListener.shared
        var heard: [(text: String, at: TimeInterval)] = []
        listener.vocabulary = { SpokenAppMatcher.installed().vocabulary(routines: []) }
        listener.onFinal = { text, _, _ in heard.append((text, ProcessInfo.processInfo.systemUptime)) }
        listener.onLog = { print("LIVE log", $0) }
        listener.onError = { XCTFail($0) }
        defer { listener.stop(); listener.onFinal = nil; listener.onError = nil; listener.onLog = nil }
        try await listener.start()
        // A shortcut recording takes the microphone away and gives it back.
        listener.setMuted(true, for: .shortcut)
        listener.setMuted(false, for: .shortcut)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        var due = ProcessInfo.processInfo.systemUptime
        func play(_ samples: [Float]) async throws {
            for start in stride(from: 0, to: samples.count, by: 800) {
                let chunk = samples[start..<min(start + 800, samples.count)]
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
                buffer.frameLength = AVAudioFrameCount(chunk.count)
                for (index, sample) in chunk.enumerated() {
                    buffer.floatChannelData![0][index] = sample + .random(in: -noise...noise)
                }
                LiveSpeechAudioBridge.shared.ingest(buffer)
                due += Double(chunk.count) / 16_000
                try await Task.sleep(for: .seconds(max(0, due - ProcessInfo.processInfo.systemUptime)))
            }
        }
        try await play([Float](repeating: 0, count: 16_000))
        var correct = 0
        for file in files {
            let audio = try AVAudioFile(forReading: file)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)))
            try audio.read(into: buffer)
            var samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))).map { $0 * 0.3 }
            while let last = samples.last, abs(last) < 0.002 { samples.removeLast() }
            heard = []
            try await play(samples)
            let ended = ProcessInfo.processInfo.systemUptime
            try await play([Float](repeating: 0, count: 24_000))
            let expected = LiveEndpoint.words(file.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "forty", with: "40"))
            let matched = heard.count == 1 && LiveEndpoint.words(heard[0].text) == expected
            if matched { correct += 1 }
            print("LIVE", matched ? "ok  " : "MISS", expected.joined(separator: " "), "=>",
                  heard.map { "\($0.text) [+\(String(format: "%.2f", $0.at - ended))s]" })
        }
        print("LIVE \(correct)/\(files.count) exact")
        XCTAssertGreaterThanOrEqual(Double(correct), Double(files.count) * 0.8)
    }
}
