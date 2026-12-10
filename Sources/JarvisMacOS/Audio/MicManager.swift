import Foundation
import AVFoundation
import Accelerate
import CDDCShim
import Synchronization

enum MicManagerError: LocalizedError {
    case permissionDenied
    case missingUsageDescription
    case insufficientAudio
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
        case .insufficientAudio:
            return "Not enough recent microphone audio collected yet."
        }
    }
}

/// An owned snapshot of the recording used for one voice-auth request.
struct VoiceAudioSample {
    let samples: [Float]
    let sampleRate: Double

    var rms: Float {
        guard !samples.isEmpty else { return 0 }
        var power: Double = 0
        for sample in samples {
            guard sample.isFinite else { return 0 }
            let value = Double(sample)
            power += value * value
        }
        return Float(sqrt(power / Double(samples.count)))
    }

    func waveData() throws -> Data {
        guard let rate = UInt32(exactly: sampleRate), rate > 0, rate <= 384_000,
              !samples.isEmpty, samples.count <= (10 * 1024 * 1024 - 58) / 4 else {
            throw MicManagerError.insufficientAudio
        }
        let byteCount = UInt32(samples.count * 4)
        var wave = Data(capacity: 58 + Int(byteCount))
        func append<T: FixedWidthInteger>(_ number: T) {
            var littleEndian = number.littleEndian
            withUnsafeBytes(of: &littleEndian) { wave.append(contentsOf: $0) }
        }
        wave.append(contentsOf: "RIFF".utf8)
        append(byteCount + 50)
        wave.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(18))
        append(UInt16(3)) // IEEE float
        append(UInt16(1))
        append(rate)
        append(rate * 4)
        append(UInt16(4))
        append(UInt16(32))
        append(UInt16(0))
        wave.append(contentsOf: "fact".utf8)
        append(UInt32(4))
        append(UInt32(samples.count))
        wave.append(contentsOf: "data".utf8)
        append(byteCount)
        // Jarvis runs on little-endian Macs.
        samples.withUnsafeBytes { wave.append(contentsOf: $0) }
        return wave
    }
}

/// Single-writer history. Snapshots can race the tap without taking its lock.
final class RecentAudioHistory: @unchecked Sendable {
    let sampleRate: Double
    private let ring: OpaquePointer
    private let capacity: Int
    let startedAt = DispatchTime.now().uptimeNanoseconds

    init?(sampleRate: Double, maxSeconds: Double = 8) {
        guard sampleRate.isFinite, sampleRate >= 1, sampleRate <= 384_000 else { return nil }
        let capacity = max(1, Int(sampleRate * maxSeconds))
        guard let ring = JarvisRecentAudioCreate(capacity) else { return nil }
        self.sampleRate = sampleRate
        self.capacity = capacity
        self.ring = ring
    }

    deinit { JarvisRecentAudioDestroy(ring) }

    var lastBufferTimestamp: UInt64 { max(startedAt, JarvisRecentAudioTimestamp(ring)) }

    func append(_ samples: UnsafeBufferPointer<Float>) {
        guard let base = samples.baseAddress, !samples.isEmpty else { return }
        JarvisRecentAudioAppend(ring, base, samples.count, DispatchTime.now().uptimeNanoseconds)
    }

    func snapshot(seconds: Double) -> VoiceAudioSample {
        let count = seconds.isFinite && seconds > 0
            ? Int(min(seconds, Double(capacity) / sampleRate) * sampleRate) : capacity
        let samples = [Float](unsafeUninitializedCapacity: count) { output, initialized in
            guard let base = output.baseAddress else { return }
            initialized = JarvisRecentAudioSnapshot(ring, base, count)
        }
        return VoiceAudioSample(samples: samples, sampleRate: sampleRate)
    }
}

/// Engine lifecycle is main-actor confined. A fixed-size circular buffer
/// retains the tap's trailing audio for pre-roll and verification.
final class MicManager: @unchecked Sendable {
    /// Shared instance — AppState's default and the STT pre-roll need the
    /// SAME audio ring: the pre-roll is only correct if it observes exactly
    /// the samples captured by the tap that drives the VAD.
    static let shared = MicManager()

    private var audioEngine = AVAudioEngine()
    private var isTapInstalled = false
    private let recentAudio = Mutex<RecentAudioHistory?>(nil)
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
                self.interruptionHandler?("Audio input changed. Microphone stopped; start it again when ready.")
            }
        }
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
        guard let history = RecentAudioHistory(sampleRate: rate) else { throw MicManagerError.inputUnavailable }
        recentAudio.withLock { $0 = history }
        if let reason = JarvisStartAudioEngine(audioEngine, rate, { buffer, _ in
            if let channel = buffer.floatChannelData?[0], buffer.format.sampleRate == rate {
                history.append(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            }
            onLevelUpdate(Self.rmsToDecibels(from: buffer))
            onAudioBuffer?(buffer)
        }) {
            recentAudio.withLock { $0 = nil }
            audioEngine = AVAudioEngine()
            observeConfiguration()
            throw MicManagerError.inputFailure(reason as String)
        }
        isTapInstalled = true
        isListening = true
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isListening else { return }
                let last = history.lastBufferTimestamp
                let elapsed = DispatchTime.now().uptimeNanoseconds - last
                if !self.audioEngine.isRunning || elapsed > 3_000_000_000 {
                    self.stopListening()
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

    func exportRecentAudioSample(durationSeconds: Double, targetSampleRate: Double?) throws -> VoiceAudioSample {
        let exported = snapshotTail(durationSeconds: durationSeconds)
        guard !exported.samples.isEmpty else { throw MicManagerError.insufficientAudio }
        let rate = targetSampleRate ?? exported.sampleRate
        return VoiceAudioSample(samples: Self.resampleLinear(exported.samples, from: exported.sampleRate, to: rate),
                                sampleRate: rate)
    }

    private func snapshotTail(durationSeconds: Double) -> VoiceAudioSample {
        let history = recentAudio.withLock { $0 }
        return history?.snapshot(seconds: durationSeconds) ?? VoiceAudioSample(samples: [], sampleRate: 16_000)
    }

    /// Pre-roll snapshot for wake-path STT: the trailing `durationSeconds` of
    /// hardware audio, resampled to `targetSampleRate` (16 kHz). The VAD fires
    /// 250–400 ms after speech starts, so without this the wake word's first
    /// syllables exist nowhere the Rust capture can see them.
    func snapshotRecentSamples(durationSeconds: Double, targetSampleRate: Double) -> [Float] {
        let snapshot = snapshotTail(durationSeconds: durationSeconds)
        guard !snapshot.samples.isEmpty else { return [] }
        if snapshot.sampleRate == targetSampleRate {
            return snapshot.samples
        }
        return Self.resampleLinear(snapshot.samples, from: snapshot.sampleRate, to: targetSampleRate)
    }

    /// Minimal linear-interpolation resampler (mono). No dependency, no
    /// allocation beyond the output — good enough for 48 kHz → 16 kHz
    /// downsampling of short voice clips. `internal` because the pre-roll
    /// splice (WhisperCommandListener) shares this exact path.
    static func resampleLinear(_ samples: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
        guard !samples.isEmpty, sourceRate > 0, targetRate > 0, sourceRate != targetRate else {
            return samples
        }
        let ratio = sourceRate / targetRate
        // Light anti-aliasing for captured audio. Center the filter in the
        // snapshot so the pre-roll timestamps and endpoint samples stay aligned.
        func filtered(_ index: Int) -> Float {
            guard ratio >= 2, index > 0, index < samples.count - 1 else { return samples[index] }
            return (samples[index - 1] + samples[index] + samples[index + 1]) / 3
        }
        let outCount = max(1, Int(Double(samples.count) / ratio))
        var out = [Float]()
        out.reserveCapacity(outCount)
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = Int(pos)
            let frac = Float(pos - Double(idx))
            let a = filtered(min(idx, samples.count - 1))
            let b = filtered(min(idx + 1, samples.count - 1))
            out.append(a + (b - a) * frac)
        }
        return out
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
