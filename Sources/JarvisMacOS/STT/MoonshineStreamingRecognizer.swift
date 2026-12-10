import AVFoundation
import Darwin

/// One helper per live listening session. Its input and output are private pipes.
private final class MoonshineStream: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let queue = DispatchQueue(label: "jarvis.moonshine.stream", qos: .userInitiated)
    private let processLock = NSLock()
    private var stopped = false
    private var received = Data()
    private var pending: [Float] = []
    private var segment: UUID?
    private var started = false

    init(runtime: SpeechModels.Runtime) {
        process.executableURL = runtime.executable
        process.arguments = ["moonshine", runtime.directory.path, "stream"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    func prepare() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    try launch()
                    let descriptor = input.fileHandleForWriting.fileDescriptor
                    _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
                    guard try readLine(timeout: 20) == "ready" else {
                        throw SpeechModelError(message: "Moonshine could not load its speech model.")
                    }
                    continuation.resume()
                } catch {
                    stop()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func launch() throws {
        processLock.lock()
        defer { processLock.unlock() }
        guard !stopped else { throw CancellationError() }
        try process.run()
    }

    func stop() {
        processLock.lock()
        defer { processLock.unlock() }
        stopped = true
        if process.isRunning { process.terminate() }
    }

    func activate(_ token: UUID) {
        queue.async { [self] in
            segment = token
            started = false
            pending.removeAll(keepingCapacity: true)
        }
    }

    func invalidate(_ token: UUID) {
        queue.async { [self] in
            if segment == token { segment = nil }
        }
    }

    func ingest(_ buffer: AVAudioPCMBuffer, token: UUID) throws -> String? {
        try queue.sync {
            guard segment == token else { return nil }
            guard let channel = buffer.floatChannelData?[0] else {
                throw SpeechModelError(message: "Moonshine requires mono floating-point audio.")
            }
            if !started {
                try writeSize(UInt32.max)
                _ = try readLine()
                started = true
            }
            pending.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            guard pending.count >= 3200 else { return nil }
            return try flush()
        }
    }

    func finalize(_ token: UUID) throws -> String {
        try queue.sync {
            guard segment == token, started else { return "" }
            if !pending.isEmpty { _ = try flush() }
            try writeSize(0)
            return try readLine()
        }
    }

    private func flush() throws -> String {
        try writeSize(UInt32(pending.count))
        try input.fileHandleForWriting.write(contentsOf: pending.withUnsafeBytes { Data($0) })
        pending.removeAll(keepingCapacity: true)
        return try readLine()
    }

    private func writeSize(_ length: UInt32) throws {
        var value = length.littleEndian
        try input.fileHandleForWriting.write(contentsOf: withUnsafeBytes(of: &value) { Data($0) })
    }

    private func readLine(timeout: TimeInterval = 5) throws -> String {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        let fd = output.fileHandleForReading.fileDescriptor
        while received.count < 65_536 {
            if let newline = received.firstIndex(of: 10) {
                let line = String(decoding: received.prefix(upTo: newline), as: UTF8.self)
                received.removeSubrange(...newline)
                return line
            }
            let remaining = end - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let status = poll(&ready, 1, Int32(remaining * 1000) + 1)
            if status == -1 && errno == EINTR { continue }
            guard status > 0 else { break }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == -1 && errno == EINTR { continue }
            guard count > 0 else { throw SpeechModelError(message: "Moonshine stopped unexpectedly. Check the model in Setup.") }
            received.append(contentsOf: bytes.prefix(count))
        }
        throw SpeechModelError(message: "Moonshine did not return a transcript in time.")
    }
}

@MainActor
final class MoonshineStreamingRecognizer {
    static let shared = MoonshineStreamingRecognizer()
    private var stream: MoonshineStream?
    private var input: SpeechAudioInput?
    private var generation = UUID()
    private var preparing = UUID()
    private var finishing = false
    private var trace: PipelineTrace?
    private var lastPartial = ""
    var onPartial: ((String) -> Void)?
    private var segmentStartedAt = Date.distantPast
    private var pendingVerification: Task<VoiceVerificationResult, Error>?
    var captureVoiceAudio: ((TimeInterval, PipelineTrace?) -> UtteranceVerification?)?
    var onFinal: ((String, PipelineTrace, UtteranceVerification?) -> Void)?
    var onError: ((String) -> Void)?

    func prepare() async throws {
        let token = UUID()
        preparing = token
        let candidate = MoonshineStream(runtime: try SpeechModels.shared.runtime("moonshine"))
        stream = candidate
        do {
            try await withTaskCancellationHandler {
                try await candidate.prepare()
            } onCancel: {
                candidate.stop()
            }
            try Task.checkCancellation()
            guard preparing == token else { throw CancellationError() }
        } catch {
            candidate.stop()
            if preparing == token { stream = nil }
            throw error
        }
    }

    func begin() {
        guard let stream, input == nil, !finishing,
              !STTRouter.shared.pillSuppressesCommandVAD else { return }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                         channels: 1, interleaved: false) else { return }
        let token = UUID()
        generation = token
        lastPartial = ""
        segmentStartedAt = Date()
        let trace = PipelineTrace(source: "moonshine_live")
        self.trace = trace
        trace.event("capture_started", fields: ["engine": "moonshine"])
        Task { await InferenceBudget.shared.setSpeechActive(true) }
        stream.activate(token)
        let input = SpeechAudioInput(format: format, onPCM: { [weak self] buffer in
            guard let text = try stream.ingest(buffer, token: token), !text.isEmpty else { return }
            Task { @MainActor in
                guard let self, self.generation == token, self.lastPartial != text else { return }
                if self.lastPartial.isEmpty { trace.event("first_partial") }
                self.lastPartial = text
                self.onPartial?(text)
            }
        }, failure: { [weak self] error in
            Task { @MainActor in self?.fail(error, token: token) }
        })
        self.input = input
        let samples = MicManager.shared.snapshotRecentSamples(durationSeconds: 0.5, targetSampleRate: 16000)
        if !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
           let destination = buffer.floatChannelData?[0] {
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { if let address = $0.baseAddress { destination.update(from: address, count: $0.count) } }
            input.ingest(buffer)
        }
        LiveSpeechAudioBridge.shared.set(input)
    }

    func end() {
        guard let input, let stream else { return }
        self.input = nil
        finishing = true
        LiveSpeechAudioBridge.shared.set(nil)
        let token = generation
        trace?.event("capture_stopped")
        let evidence = captureVoiceAudio?(Date().timeIntervalSince(segmentStartedAt), trace)
        pendingVerification = evidence?.pending
        input.finish { [weak self] in
            let result = Result { try stream.finalize(token) }
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.finishing = false
                self.pendingVerification = nil
                await InferenceBudget.shared.setSpeechActive(false)
                guard self.generation == token else {
                    evidence?.pending?.cancel()
                    return
                }
                switch result {
                case .success(let text):
                    guard let trace = self.trace else { return }
                    self.trace = nil
                    trace.event("transcript_final", fields: ["characters": String(text.count)], text: text)
                    if !text.isEmpty, let onFinal = self.onFinal { onFinal(text, trace, evidence) }
                    else { evidence?.pending?.cancel() }
                case .failure(let error):
                    evidence?.pending?.cancel()
                    self.fail(error.localizedDescription, token: token)
                }
            }
        }
    }

    func cancelSegment() {
        guard input != nil || finishing else { return }
        pendingVerification?.cancel()
        pendingVerification = nil
        stream?.invalidate(generation)
        generation = UUID()
        LiveSpeechAudioBridge.shared.set(nil)
        input?.finish()
        input = nil
        finishing = false
        trace?.event("capture_cancelled")
        trace = nil
        Task { await InferenceBudget.shared.setSpeechActive(false) }
    }

    func stop() {
        preparing = UUID()
        cancelSegment()
        stream?.stop()
        stream = nil
    }

    private func fail(_ message: String, token: UUID) {
        guard generation == token else { return }
        stop()
        onError?(message)
    }
}
