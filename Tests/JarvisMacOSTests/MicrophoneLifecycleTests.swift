import AVFoundation
import XCTest
@testable import JarvisMacOS

private final class DeferredMicrophone: AudioCapturing {
    var continuation: CheckedContinuation<Void, Never>?
    var started: XCTestExpectation?
    var capturing = false
    var interruption: ((String) -> Void)?
    func setInterruptionHandler(_ handler: @escaping (String) -> Void) { interruption = handler }
    var starts = 0
    var stops = 0
    var exports = 0

    @MainActor
    func startListeningWithPermission(onLevelUpdate: @escaping (Float) -> Void,
                                     onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?) async throws {
        starts += 1
        await withCheckedContinuation {
            continuation = $0
            started?.fulfill()
        }
        // Deliberately ignore cancellation, as a system permission prompt can.
        capturing = true
    }
    func stopListening() { stops += 1; capturing = false }
    func exportRecentAudioSample(durationSeconds: Double, targetSampleRate: Double?) throws -> VoiceAudioSample {
        exports += 1
        throw MicManagerError.insufficientAudio
    }
}

@MainActor
final class MicrophoneLifecycleTests: XCTestCase {
    private var directory: URL!
    private var app: AppState!
    private var microphone: DeferredMicrophone!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        microphone = DeferredMicrophone()
        app = AppState(micManager: microphone,
            logger: Logger(logURL: directory.appendingPathComponent("commands.log")),
            dbManager: DBManager(configuration: [:]),
            statsRecorder: StatsRecorder(buffer: StatsBufferStore(fileURL: directory.appendingPathComponent("stats.json")), retryInterval: 0),
            intentLog: IntentRouterLog(enabled: false), activateServices: false)
    }

    override func tearDownWithError() throws {
        app = nil
        microphone = nil
        try FileManager.default.removeItem(at: directory)
    }

    func testTransientlyUnavailableInputFormatIsRejectedBeforeInstallingATap() {
        XCTAssertFalse(MicManager.isUsableInputFormat(sampleRate: 0, channels: 1))
        XCTAssertFalse(MicManager.isUsableInputFormat(sampleRate: 48000, channels: 0))
        XCTAssertFalse(MicManager.isUsableInputFormat(sampleRate: .nan, channels: 1))
        XCTAssertTrue(MicManager.isUsableInputFormat(sampleRate: 48000, channels: 2))
    }

    func testInputWatchdogDistinguishesSilentBuffersFromStoppedDelivery() {
        let now = Date()
        XCTAssertFalse(MicManager.inputHasStalled(lastBufferAt: now, now: now))
        XCTAssertFalse(MicManager.inputHasStalled(lastBufferAt: now.addingTimeInterval(-2), now: now))
        XCTAssertTrue(MicManager.inputHasStalled(lastBufferAt: now.addingTimeInterval(-4), now: now))
        XCTAssertTrue(MicManager.inputHasStalled(lastBufferAt: nil, now: now))
    }

    func testInputDeviceChangeStopsTheVisibleMicrophoneSession() async {
        microphone.started = expectation(description: "permission pending")
        let start = Task { await app.startMicrophone() }
        await fulfillment(of: [microphone.started!], timeout: 1)
        microphone.continuation?.resume()
        await start.value
        XCTAssertTrue(app.micActive)
        microphone.interruption?("Input device changed")
        XCTAssertFalse(app.micActive)
        XCTAssertFalse(microphone.capturing)
    }

    func testStopDuringPermissionPromptCannotRestartMicrophone() async {
        microphone.started = expectation(description: "permission pending")
        let start = Task { await app.startMicrophone() }
        await fulfillment(of: [microphone.started!], timeout: 1)
        app.stopMicrophone()
        microphone.continuation?.resume()
        await start.value
        XCTAssertFalse(app.micActive)
        XCTAssertFalse(app.isLiveListening)
        XCTAssertFalse(microphone.capturing)
    }

    func testRepeatedStartsDoNotOpenCompetingCaptureSessions() async {
        microphone.started = expectation(description: "permission pending")
        let first = Task { await app.startMicrophone() }
        await fulfillment(of: [microphone.started!], timeout: 1)
        await app.startMicrophone()
        XCTAssertEqual(microphone.starts, 1)
        microphone.continuation?.resume()
        await first.value
        XCTAssertTrue(app.micActive)
        app.stopMicrophone()
        XCTAssertFalse(microphone.capturing)
    }

    func testTransientCleanupAlsoCancelsAnUnfinishedStart() async {
        microphone.started = expectation(description: "permission pending")
        app.markTransientMicStart()
        let start = Task { await app.startMicrophone() }
        await fulfillment(of: [microphone.started!], timeout: 1)
        app.restoreMicAfterTransientStartIfNeeded()
        microphone.continuation?.resume()
        await start.value
        XCTAssertFalse(app.micActive)
        XCTAssertFalse(app.micTransientAutoStart)
        XCTAssertFalse(microphone.capturing)
    }
    func testSuppliedCommandAudioIsUsedWithoutOpeningOrExportingAnotherMicrophone() async throws {
        let sample = VoiceAudioSample(samples: [0], sampleRate: 16000)
        do {
            _ = try await app.attemptVerification(capturedAudio: sample)
            XCTFail("Silence must be rejected locally before contacting any service")
        } catch {
            XCTAssertEqual(microphone.exports, 0)
            XCTAssertEqual(microphone.starts, 0)
        }
    }

    func testRecentAudioHistoryRetainsOnlyTheNewestSamplesInOrder() throws {
        let history = try XCTUnwrap(RecentAudioHistory(sampleRate: 4, maxSeconds: 2))
        XCTAssertTrue(history.snapshot(seconds: 2).samples.isEmpty)
        let first: [Float] = [0, 1, 2, 3, 4, 5]
        let wrapped: [Float] = [6, 7, 8, 9, 10]
        first.withUnsafeBufferPointer { history.append($0) }
        wrapped.withUnsafeBufferPointer { history.append($0) }
        XCTAssertEqual(history.snapshot(seconds: 2).samples, Array(3...10).map(Float.init))
        XCTAssertEqual(history.snapshot(seconds: 0.5).samples, [9, 10])
        let oversized = Array(11...22).map(Float.init)
        oversized.withUnsafeBufferPointer { history.append($0) }
        XCTAssertEqual(history.snapshot(seconds: 2).samples, Array(15...22).map(Float.init))
    }

    func testLiveEndpointRequiresAStableCompleteCommandAndWakeContext() {
        func endpoint(_ text: String, stable: Double = 0.25, inSession: Bool = false) -> Double {
            AppState.liveSilenceDuration(partial: text, stableFor: stable, inSession: inSession, fallback: 0.65)
        }
        XCTAssertEqual(endpoint("Jarvis, pause."), 0.25)
        XCTAssertEqual(endpoint("next song", inSession: true), 0.25)
        XCTAssertEqual(endpoint("pause"), 0.65)
        XCTAssertEqual(endpoint("Jarvis pause", stable: 0.1), 0.65)
        XCTAssertEqual(endpoint("Jarvis pause and"), 0.85)
        XCTAssertEqual(endpoint("Jarvis pause notifications"), 0.65)
    }

    func testVoiceSampleEncodesFloatWavAndMeasuresItsSamples() throws {
        let url = directory.appendingPathComponent("level.wav")
        let sample = VoiceAudioSample(samples: [0.125, -0.125], sampleRate: 16000)
        XCTAssertEqual(sample.rms, 0.125, accuracy: 0.0001)
        XCTAssertEqual(VoiceAudioSample(samples: [.nan], sampleRate: 16000).rms, 0)
        try sample.waveData().write(to: url)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.length, 2)
        XCTAssertEqual(file.processingFormat.sampleRate, 16000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2))
        try file.read(into: buffer)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 2)), sample.samples)
    }

}
