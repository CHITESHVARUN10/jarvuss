import AVFoundation
import XCTest
@testable import JarvisMacOS

final class LiveWritingTests: XCTestCase {
    private let request = "Hey Jarvis, write a message saying the meeting is on Friday."

    func testWritingOpenersAndFillers() {
        for text in ["Okay Jarvis, now please can you type this", "I want you to draft a letter",
                     "compose", "dictate", "reply to this", "tell the active thread to continue",
                     "ask the other thread about this", "send a message", "help me write a prompt",
                     "could you write an email", "write"] {
            XCTAssertNotNil(LiveWriting(LiveEndpoint.words(text)), text)
        }
        for text in ["tell the time", "ask the team", "read a message", "open the thread",
                     "select the fourth and fifth images and move them into a folder", "I can write code"] {
            XCTAssertNil(LiveWriting(LiveEndpoint.words(text)), text)
        }
    }

    func testOnlyLongOrUnfinishedWritingWaits() {
        func reason(_ text: String, quiet: Double, stable: Double = 4, age: Double = 20, heard: Bool = true) -> String? {
            LiveEndpoint.reason(text: text, inSession: true, quietFor: quiet, stableFor: stable, lasting: age, heardVoice: heard)
        }
        for text in ["write", "type hello", "type it", "Jarvis please write a better prompt for that", "open a new window"] {
            XCTAssertEqual(reason(text, quiet: 0.56, stable: 0.3, age: 1), "silence")
        }
        XCTAssertEqual(reason("open a new window", quiet: 0), "speech finished")
        XCTAssertNil(reason(request, quiet: 0))
        XCTAssertNil(reason(request, quiet: 1.79))
        XCTAssertEqual(reason(request, quiet: 1.8), "silence")
        XCTAssertEqual(reason(request, quiet: 0, age: 120), "phrase limit")
        XCTAssertEqual(reason(request, quiet: 0, heard: false), "silence")
        for text in ["write that", "reply with", request + " and then", request + " for example"] {
            XCTAssertNil(reason(text, quiet: 2))
            XCTAssertEqual(reason(text, quiet: 2.5), "silence")
        }
    }

    func testReplacementPreservesAddressAndRejectsIncompleteOrUnrelatedText() {
        let corrected = "write a message saying the meeting is at nine on Friday."
        for start in ["", "Hey Jar Viz, ", "Jervis, "] {
            XCTAssertEqual(LiveWriting.replacement(apple: request, parakeet: start + corrected), "Hey Jarvis, " + corrected)
        }
        XCTAssertEqual(LiveWriting.replacement(apple: request, parakeet: request), request)
        for text in ["", "Jarvis write a message", "Open a new window and put the meeting in the calendar",
                     "Do not " + corrected, "Jarvis send a message saying the meeting is on Friday"] {
            XCTAssertNil(LiveWriting.replacement(apple: request, parakeet: text))
        }
    }

    func testRingKeepsLeadInAndBoundsRecordingAcrossWraps() {
        var ring = LiveAudioRing(leadIn: 3, limit: 7)
        func feed(_ range: ClosedRange<Int16>) { Array(range).withUnsafeBufferPointer { ring.append($0) } }
        feed(1...8)
        ring.begin()
        feed(9...10)
        XCTAssertEqual(ring.take(), Array(6...10))
        XCTAssertEqual(ring.count, 0)
        feed(11...30)
        feed(31...32)
        XCTAssertEqual(ring.count, 7)
        XCTAssertEqual(ring.take(), Array(26...32))
    }

    private final class Fake: LiveTranscriber, @unchecked Sendable {
        let started = XCTestExpectation(description: "Awaiting transcription")
        var reply: (@Sendable (String?) -> Void)?
        var samples: [Int16] = []
        var cancelled = false
        var onFirstChunk: (() -> Void)?
        func append(_ samples: [Int16]) {
            self.samples += samples
            onFirstChunk?()
            onFirstChunk = nil
        }
        func finish(_ completion: @escaping @Sendable (String?) -> Void) { reply = completion; started.fulfill() }
        func cancel() { cancelled = true }
    }

    @MainActor func testPendingWritingKeepsFollowingAudioAndFinalsSeparate() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let input = SpeechAudioInput(format: format) { XCTFail($0) }
        defer { input.finish() }
        func clip(_ sample: Int16) throws -> LivePhraseAudio {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
            buffer.frameLength = 160
            for i in 0..<160 { buffer.int16ChannelData![0][i] = sample }
            input.ingest(buffer)
            return input.endPhrase()
        }
        let finals = LiveFinals(), first = Fake(), second = Fake()
        var delivered: [String] = []
        let done = expectation(description: "Both delivered")
        finals.submit(request, audio: try clip(111), helper: first, timeout: 2) { text, _ in delivered.append(text) }
        finals.submit("pause", audio: try clip(222), helper: second, timeout: 2) { text, _ in
            delivered.append(text)
            done.fulfill()
        }
        await fulfillment(of: [first.started, second.started], timeout: 1)
        XCTAssertEqual(first.samples, Array(repeating: 111, count: 160))
        XCTAssertEqual(second.samples, Array(repeating: 222, count: 160))
        second.reply?(nil)
        await Task.yield()
        XCTAssertTrue(delivered.isEmpty)
        first.reply?(request)
        first.reply?(nil)
        await fulfillment(of: [done], timeout: 1)
        XCTAssertEqual(delivered, [request, "pause"])
    }

    @MainActor func testCancelSuppressesLateResultsAndTimeoutUsesAppleOnce() async {
        let finals = LiveFinals()
        let audio = LivePhraseAudio(queue: DispatchQueue(label: "test.audio"))
        let cancelled = Fake(), slow = Fake()
        var delivered: [String] = []
        finals.submit(request, audio: audio, helper: cancelled, timeout: 2) { _, _ in XCTFail("Delivered after cancel") }
        await fulfillment(of: [cancelled.started], timeout: 1)
        finals.cancel()
        XCTAssertTrue(cancelled.cancelled)
        let fallback = expectation(description: "Apple fallback")
        finals.submit(request, audio: audio, helper: slow, timeout: 0.05) { text, replaced in
            XCTAssertFalse(replaced)
            delivered.append(text)
            fallback.fulfill()
        }
        cancelled.reply?(request)
        await fulfillment(of: [slow.started, fallback], timeout: 1)
        XCTAssertTrue(slow.cancelled)
        slow.reply?(request)
        await Task.yield()
        XCTAssertEqual(delivered, [request])
        XCTAssertTrue(finals.isEmpty)
    }

    @MainActor func testMissingHelperReturnsAppleWithoutWaitingForTimeout() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let helper = LiveParakeet(runtime: .init(executable: missing, directory: missing))
        let finals = LiveFinals()
        let done = expectation(description: "Helper failed")
        finals.submit(request, audio: LivePhraseAudio(queue: DispatchQueue(label: "test.audio")), helper: helper, timeout: 2.5) { text, replaced in
            XCTAssertEqual(text, self.request)
            XCTAssertFalse(replaced)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 1)
    }

    func testAudioFeedsAFullWindowBeforeFinishingAndResamplesOnce() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: false))
        let input = SpeechAudioInput(format: format) { XCTFail($0) }
        defer { input.finish() }
        let helper = Fake()
        let early = expectation(description: "First window sent")
        helper.onFirstChunk = { early.fulfill() }
        input.beginPhrase(using: helper)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2400))
        buffer.frameLength = 2400
        for i in 0..<2400 { buffer.int16ChannelData![0][i] = 1000 }
        var stream = input.stream.makeAsyncIterator()
        for _ in 0..<170 {
            input.ingest(buffer)
            _ = await stream.next()
        }
        await fulfillment(of: [early], timeout: 1)
        input.endPhrase().finish(using: helper) { _ in }
        await fulfillment(of: [helper.started], timeout: 1)
        XCTAssertEqual(helper.samples.count, 17 * 16_000)
    }
}
