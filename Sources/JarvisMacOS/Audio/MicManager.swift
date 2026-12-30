import Foundation
import AVFoundation
import Accelerate
import CDDCShim
import Synchronization

enum MicManagerError: LocalizedError {
    case permissionDenied
    case missingUsageDescription
    case inputUnavailable
    case inputFailure(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Microphone permission denied. Enable it in System Settings > Privacy & Security > Microphone."
        case .missingUsageDescription:
            return "Missing `NSMicrophoneUsageDescription` in app Info.plist. Launch as an app bundle with this key."
        case .inputUnavailable:
            return "No microphone input is ready. Reconnect or choose an input device, then try again."
        case .inputFailure(let detail):
            return "Microphone input could not be started: \(detail). Check the input device and Retry."
        }
    }
}

/// When the tap last delivered audio. Written on the audio thread.
private final class BufferClock: Sendable {
    private let last = Atomic<UInt64>(DispatchTime.now().uptimeNanoseconds)
    func mark() { last.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed) }
    var silence: Duration { .nanoseconds(Int64(DispatchTime.now().uptimeNanoseconds) - Int64(last.load(ordering: .relaxed))) }
}

/// Engine lifecycle is main-actor confined.
final class MicManager: @unchecked Sendable {
    static let shared = MicManager()

    private var audioEngine = AVAudioEngine()
    private var isTapInstalled = false
    private var configurationObserver: NSObjectProtocol?
    private var interruptionHandler: ((String) -> Void)?
    private var inputWatchdog: Timer?

    init() {
        observeConfiguration()
    }

    private func observeConfiguration() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isListening else { return }
                self.stopListening()
                self.replaceEngine()
                self.interruptionHandler?("Audio input changed. Microphone stopped; start it again when ready.")
            }
        }
    }

    /// An engine keeps the format of the device it first opened. After the
    /// device changes it refuses the new one, so start again from a fresh engine.
    private func replaceEngine() {
        audioEngine = AVAudioEngine()
        observeConfiguration()
    }

    @MainActor
    func setInterruptionHandler(_ handler: @escaping (String) -> Void) { interruptionHandler = handler }

    private var startGeneration = UUID()
    private(set) var isListening = false
    var voiceDetectionThresholdDB: Float = -35.0

    @MainActor
    func requestPermission() async -> Bool {
        if Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") == nil {
            NSLog("[Jarvis][Mic] NSMicrophoneUsageDescription missing in Bundle.main (%@) — still requesting access (dev run?). Launch .build/Jarvis.app for the system prompt.",
                  Bundle.main.bundlePath)
        }

        let status = AVCaptureDevice.authorizationStatus(for: .audio)

        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    @MainActor
    func startListening(
        onLevelUpdate: @escaping (Float) -> Void,
        onAudioBuffer: ((AVAudioPCMBuffer) -> Void)? = nil
    ) throws {
        guard !isListening else { return }

        let rate = JarvisAudioInputSampleRate(audioEngine)
        guard Self.isUsableInputFormat(sampleRate: rate, channels: 1) else {
            replaceEngine()
            throw MicManagerError.inputUnavailable
        }
        let clock = BufferClock()
        if let reason = JarvisStartAudioEngine(audioEngine, rate, { buffer, _ in
            clock.mark()
            onLevelUpdate(Self.rmsToDecibels(from: buffer))
            onAudioBuffer?(buffer)
        }) {
            replaceEngine()
            throw MicManagerError.inputFailure(reason as String)
        }
        isTapInstalled = true
        isListening = true
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isListening else { return }
                if !self.audioEngine.isRunning || clock.silence > .seconds(3) {
                    self.stopListening()
                    self.replaceEngine()
                    self.interruptionHandler?("Microphone input stopped delivering audio. Check the input device, close any app using it exclusively, then Retry.")
                }
            }
        }
        inputWatchdog = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @MainActor
    func stopListening() {
        startGeneration = UUID()
        inputWatchdog?.invalidate()
        inputWatchdog = nil
        guard isListening || isTapInstalled else { return }
        isListening = false
        let removeTap = isTapInstalled
        JarvisStopAudioEngine(audioEngine, removeTap)
        isTapInstalled = false

    }

    @MainActor
    func startListeningWithPermission(
        onLevelUpdate: @escaping (Float) -> Void,
        onAudioBuffer: ((AVAudioPCMBuffer) -> Void)? = nil
    ) async throws {
        if Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") == nil {
            NSLog("[Jarvis][Mic] NSMicrophoneUsageDescription missing in Bundle.main (%@). Continuing anyway — if the system prompt never appears, launch .build/Jarvis.app instead of `swift run`.",
                  Bundle.main.bundlePath)
        }

        let generation = startGeneration
        let granted = await requestPermission()
        guard generation == startGeneration, !Task.isCancelled else { throw CancellationError() }
        guard granted else {
            throw MicManagerError.permissionDenied
        }
        try startListening(onLevelUpdate: onLevelUpdate, onAudioBuffer: onAudioBuffer)
    }

    static func isUsableInputFormat(sampleRate: Double, channels: AVAudioChannelCount) -> Bool {
        sampleRate.isFinite && sampleRate > 0 && channels > 0
    }

    static func inputHasStalled(lastBufferAt: Date?, now: Date) -> Bool {
        guard let lastBufferAt else { return true }
        return now.timeIntervalSince(lastBufferAt) > 3
    }

    func isVoiceLikelyPresent(decibelLevel: Float) -> Bool {
        decibelLevel > voiceDetectionThresholdDB
    }

    deinit {
        inputWatchdog?.invalidate()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        // A tap can release the last reference on its audio thread. Retain
        // resources until main tears them down, without retaining this object.
        let engine = audioEngine
        let removeTap = isTapInstalled
        let teardown = { JarvisStopAudioEngine(engine, removeTap) }
        if Thread.isMainThread { teardown() }
        else { DispatchQueue.main.async(execute: teardown) }
    }

    nonisolated private static func rmsToDecibels(from buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData else { return -160.0 }
        let channel = channels[0]
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return -160.0 }

        var rms: Float = 0
        vDSP_rmsqv(channel, 1, &rms, vDSP_Length(frames))
        return 20 * log10(max(rms, sqrt(Float.leastNonzeroMagnitude)))
    }
}
