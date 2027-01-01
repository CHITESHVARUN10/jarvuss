import AVFoundation
import Speech

/// Results replace overlapping hypotheses; finalized words are never appended twice.
struct SpeechSegments {
    struct Segment { var start: Double; var end: Double; var text: String; var isFinal = false }
    private(set) var segments: [Segment] = []
    mutating func update(start: Double, end: Double, text: String, isFinal: Bool = false) {
        guard start.isFinite, end.isFinite, end >= start else { return }
        segments.removeAll { $0.start == start || ($0.start < end && start < $0.end) }
        segments.append(Segment(start: start, end: end, text: text, isFinal: isFinal))
        segments.sort { $0.start < $1.start }
    }
    func isSettled(through end: Double?) -> Bool {
        guard let end else { return segments.first?.isFinal == true }
        for segment in segments {
            if !segment.isFinal { return false }
            if segment.end >= end { return true }
        }
        return false
    }

    /// Keep the whole phrase, including any words still provisional at timeout.
    mutating func takeSettled(through end: Double? = nil) -> (text: String, end: Double) {
        guard let boundary = end ?? segments.last(where: \.isFinal)?.end ?? segments.last?.end else {
            return ("", 0)
        }
        let settled = segments.prefix { $0.start < boundary || $0.end == boundary }
        segments.removeFirst(settled.count)
        return (Self.join(settled), settled.last?.end ?? 0)
    }
    var text: String { Self.join(segments) }
    private static func join(_ segments: some Sequence<Segment>) -> String {
        segments.map(\.text).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The audio tap never waits for recognition. Buffers are copied before the tap
/// returns, converted on one queue, and bounded at both admission and delivery.
final class SpeechAudioInput: @unchecked Sendable {
    private let queue = DispatchQueue(label: "jarvis.streaming-speech.audio", qos: .userInitiated)
    private let slots = DispatchSemaphore(value: 16)
    private let lock = NSLock()
    private var active = true
    private var failed = false
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    // A closing stream can still drain buffers after its replacement starts.
    let meter = LiveVoiceMeter()
    private let format: AVAudioFormat
    private let failure: @Sendable (String) -> Void
    private var converter: AVAudioConverter?
    private var resampler: AVAudioConverter?
    private static let mono = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var audio: LivePhraseAudio
    let stream: AsyncStream<AnalyzerInput>

    init(format: AVAudioFormat, failure: @escaping @Sendable (String) -> Void) {
        let pair = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(2048))
        stream = pair.stream; continuation = pair.continuation
        self.format = format; self.failure = failure
        audio = LivePhraseAudio(queue: queue)
    }

    func beginPhrase(using helper: LiveTranscriber? = nil) {
        lock.withLock { audio.begin(using: helper) }
    }

    func endPhrase() -> LivePhraseAudio {
        lock.withLock {
            defer { audio = LivePhraseAudio(queue: queue) }
            return audio
        }
    }

    func ingest(_ source: AVAudioPCMBuffer) {
        lock.lock(); let accepts = active; lock.unlock()
        guard accepts else { return }
        // The transcriber's advertised formats are signed 16-bit mono.
        // AnalyzerInput traps on unsupported layouts instead of throwing.
        guard format.channelCount == 1, format.commonFormat == .pcmFormatInt16 else {
            fail("Unsupported Apple speech audio format."); return
        }
        guard slots.wait(timeout: .now()) == .success else { fail("Speech input could not keep up. Please try again."); return }
        guard let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength) else {
            slots.signal(); fail("Could not copy microphone audio."); return
        }
        copy.frameLength = source.frameLength
        let sourceList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: source.audioBufferList))
        let targetList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (sourceBuffer, targetBuffer) in zip(sourceList, targetList) {
            if let src = sourceBuffer.mData, let dst = targetBuffer.mData {
                memcpy(dst, src, Int(sourceBuffer.mDataByteSize))
            }
        }
        lock.lock()
        guard active else {
            lock.unlock()
            slots.signal()
            return
        }
        queue.async { [self, audio] in
            defer { slots.signal() }
            lock.lock(); let failed = failed; lock.unlock()
            guard !failed else { return }
            do {
                let output = try Self.convert(copy, to: format, using: &converter)
                guard output.frameLength > 0 else { return }
                let voice = meter.observe(output)
                if format.sampleRate == 16_000 {
                    audio.observe(output, voice: voice)
                } else if let mono = try? Self.convert(output, to: Self.mono, using: &resampler) {
                    audio.observe(mono, voice: voice)
                }
                if case .dropped = continuation.yield(AnalyzerInput(buffer: output)) {
                    fail("Speech recognition could not keep up with microphone audio. Please try again.")
                }
            } catch { fail(error.localizedDescription) }
        }
        lock.unlock()
    }

    private static func convert(_ copy: AVAudioPCMBuffer, to format: AVAudioFormat,
                                using converter: inout AVAudioConverter?) throws -> AVAudioPCMBuffer {
        if copy.format == format { return copy }
        if converter?.inputFormat != copy.format {
            converter = AVAudioConverter(from: copy.format, to: format)
            converter?.primeMethod = .none
        }
        guard let converter,
              let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(ceil(Double(copy.frameLength) * format.sampleRate / copy.format.sampleRate)) + 32)
        else { throw MicManagerError.inputFailure("Unsupported speech audio format.") }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, inputStatus in
            if supplied { inputStatus.pointee = .noDataNow; return nil }
            supplied = true; inputStatus.pointee = .haveData; return copy
        }
        if let error { throw error }
        guard status != .error else { throw MicManagerError.inputFailure("Speech audio conversion failed.") }
        return converted
    }

    private func fail(_ message: String) {
        lock.lock(); let notify = !failed; failed = true; active = false; lock.unlock()
        if notify { continuation.finish(); failure(message) }
    }

    func finish(afterDraining: (@Sendable () -> Void)? = nil) {
        // Stop accepting immediately, but drain previously accepted audio.
        lock.lock()
        active = false
        audio = LivePhraseAudio(queue: queue)
        queue.async { [continuation] in
            continuation.finish()
            afterDraining?()
        }
        lock.unlock()
    }
}

/// Second-order Butterworth filter (RBJ cookbook), direct form II transposed.
struct Biquad {
    private let b0, b1, b2, a1, a2: Float
    private var z1: Float = 0, z2: Float = 0

    init(highPass frequency: Double, sampleRate: Double) { self.init(frequency, sampleRate, high: true) }
    init(lowPass frequency: Double, sampleRate: Double) { self.init(frequency, sampleRate, high: false) }

    private init(_ frequency: Double, _ sampleRate: Double, high: Bool) {
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / 2.0.squareRoot(), c = cos(w), a0 = 1 + alpha
        let edge = (high ? 1 + c : 1 - c) / a0
        b0 = Float(edge / 2); b1 = Float(high ? -edge : edge); b2 = Float(edge / 2)
        a1 = Float(-2 * c / a0); a2 = Float((1 - alpha) / a0)
    }

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// Measures speech against the room on the audio queue.
///
/// Fan rumble sits below the voice and hiss mostly above it, and either can be
/// nearly as loud as a person across the desk, so the level is taken from the
/// 200–2000 Hz band where vowels carry. It only decides when a phrase has ended;
/// recognition hears everything, so a misread level never loses words.
final class LiveVoiceMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var gate = AdaptiveVoiceGate(minimumStartDB: -62, minimumContinueDB: -66)
    private var level: Float?
    private var highPass = Biquad(highPass: 200, sampleRate: 16_000)
    private var lowPass = Biquad(lowPass: 2000, sampleRate: 16_000)
    private var filterRate = 16_000.0
    private var inVoice = false
    private var lastVoice = -TimeInterval.infinity
    private var voicedSeconds = 0.0

    /// System uptime when speech was last audible.
    var lastVoiceAt: TimeInterval { lock.lock(); defer { lock.unlock() }; return lastVoice }

    /// Seconds of speech since the last call to `resetVoiced`.
    var voiced: TimeInterval { lock.lock(); defer { lock.unlock() }; return voicedSeconds }
    func resetVoiced() { lock.lock(); voicedSeconds = 0; lock.unlock() }

    @discardableResult func observe(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let samples = buffer.int16ChannelData?[0], buffer.frameLength > 0 else { return false }
        lock.lock(); defer { lock.unlock() }
        if buffer.format.sampleRate != filterRate {
            filterRate = buffer.format.sampleRate
            highPass = Biquad(highPass: 200, sampleRate: filterRate)
            lowPass = Biquad(lowPass: 2000, sampleRate: filterRate)
        }
        var power: Float = 0
        for index in 0..<Int(buffer.frameLength) {
            let sample = lowPass.process(highPass.process(Float(samples[index]) / 32768))
            power += sample * sample
        }
        let decibels = 10 * log10(max(power / Float(buffer.frameLength), 1e-16))
        let elapsed = Double(buffer.frameLength) / buffer.format.sampleRate
        // Same smoothing time whatever buffer size the input device delivers.
        let weight = Float(1 - exp(-elapsed / 0.05))
        let smoothed = level.map { $0 + (decibels - $0) * weight } ?? decibels
        level = smoothed
        gate.observe(smoothed, inVoice: inVoice, elapsed: elapsed)
        inVoice = gate.isVoice(smoothed, wasVoice: inVoice)
        if inVoice { lastVoice = ProcessInfo.processInfo.systemUptime; voicedSeconds += elapsed }
        return inVoice
    }
}

/// Decides when a spoken phrase is complete. Pure, so the timing is testable.
enum LiveEndpoint {
    static let silenceSeconds: TimeInterval = 0.55
    /// "Jarvis, open …" is unfinished; give the speaker time to name the target.
    static let unfinishedSilenceSeconds: TimeInterval = 1.3
    /// Words that stop changing end the phrase even when the room stays loud.
    static let settledSeconds: TimeInterval = 1.2
    static let maximumSeconds: TimeInterval = 15
    /// While a prompt is recorded, a pause to think must not cut a sentence in two.
    static let recordingSilenceSeconds: TimeInterval = 1.5

    private static let unfinishedEndings: Set<String> = [
        "and", "for", "to", "in", "then", "with", "or", "on", "the", "a", "my", "at", "of",
        "open", "close", "launch", "start", "quit", "play", "search", "find", "set", "create", "show", "turn",
        "all", "where", "which", "want", "need", "point", "select", "click", "type", "outline", "please",
    ]
    /// "Can you …" is only the start of a request.
    private static let unfinishedPhrases = ["can you", "could you", "would you", "will you"]
    static func isUnfinished(_ text: String) -> Bool {
        isUnfinished(words(text))
    }
    private static func isUnfinished(_ words: [String]) -> Bool {
        unfinishedEndings.contains(words.last ?? "") || unfinishedPhrases.contains(words.suffix(2).joined(separator: " "))
    }

    /// The verb of a phrase that names no target ("open"), else nil.
    static func danglingVerb(_ command: String) -> String? {
        let words = words(command)
        guard words.count == 1, ["open", "close", "launch", "quit", "search", "find", "set", "create", "show"].contains(words[0])
        else { return nil }
        return words[0]
    }

    /// Complete by themselves, so they run without waiting for full silence.
    private static let instantCommands: Set<String> = [
        "pause", "pause music", "pause the music", "mute", "unmute", "next song", "previous song",
        "volume up", "volume down", "faster", "slower", "stop scrolling",
    ]

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }

    /// The command so far when the speaker is addressing Jarvis, else nil.
    static func addressedCommand(_ text: String, inSession: Bool) -> String? {
        let words = words(text)
        if let wake = words.lastIndex(of: "jarvis") { return words[(wake + 1)...].joined(separator: " ") }
        return inSession ? words.joined(separator: " ") : nil
    }

    /// Why the phrase is over, or nil to keep listening.
    static func reason(text: String, inSession: Bool, quietFor: TimeInterval,
                       stableFor: TimeInterval, lasting: TimeInterval, heardVoice: Bool = true, isRecording: Bool = false) -> String? {
        let words = words(text)
        guard !words.isEmpty else { return nil }
        let unfinished = isUnfinished(words)
        // "Done", "stop" and "Jarvis, …" stay as quick as ever.
        if isRecording, words.count > 3, words[0] != "jarvis", PromptRecorder.order(text) == nil, PromptRecorder.ending(text) == nil {
            if (heardVoice ? quietFor : stableFor) >= recordingSilenceSeconds, stableFor >= 0.2 { return "silence" }
            return lasting >= 60 ? "phrase limit" : nil
        }
        if let writing = LiveWriting(words), writing.isLong || unfinished || writing.trailsOff {
            let silence = unfinished || writing.trailsOff ? 2.5 : 1.8
            if (heardVoice ? quietFor : stableFor) >= silence, stableFor >= 0.2 { return "silence" }
            if lasting >= 120 { return "phrase limit" }
            return nil
        }
        if let command = addressedCommand(text, inSession: inSession), instantCommands.contains(command),
           stableFor >= 0.2, quietFor >= 0.25 || stableFor >= 0.6 { return "complete command" }
        if quietFor >= (unfinished ? unfinishedSilenceSeconds : silenceSeconds), stableFor >= 0.2 { return "silence" }
        if stableFor >= settledSeconds + (unfinished ? 0.8 : 0) { return "speech finished" }
        if lasting >= maximumSeconds { return "phrase limit" }
        return nil
    }
}

/// Continuous on-device recognition for live commands.
///
/// One Apple `DictationTranscriber` stream runs for as long as live listening is
/// on. Audio is never gated, so nothing is lost at the start of a phrase or while
/// the previous one is finishing. The engine is biased toward "Jarvis" and the
/// apps on this Mac, and the model runs in a macOS service, outside Jarvis.
@MainActor
final class LiveCommandListener {
    static let shared = LiveCommandListener()

    enum MuteReason: Hashable { case shortcut, speaking }

    private struct Session {
        let id: UUID
        let analyzer: SpeechAnalyzer
        let input: SpeechAudioInput
        let startedAt: TimeInterval
        var tasks: [Task<Void, Never>] = []
    }

    private struct Phrase {
        let startedAt: TimeInterval
        let trace: PipelineTrace
        var text = ""
        var changedAt: TimeInterval
        var prepared = false
        var helper: LiveTranscriber?
    }

    private(set) var isRunning = false
    private var locale: Locale?
    private var format: AVAudioFormat?
    private var session: Session?
    private var segments = SpeechSegments()
    /// Audio time already delivered; late results before it are ignored.
    private var deliveredThrough = 0.0
    private var phrase: Phrase?
    private var finishing = false
    /// Words were said that have not been delivered yet.
    var isSettling: Bool { finishing || phrase != nil || !finals.isEmpty }
    private let finals = LiveFinals()
    private var mutes: Set<MuteReason> = []
    private var recentFailures: [TimeInterval] = []
    private var preparation = UUID()

    /// Words the engine should expect, read whenever a stream opens.
    var vocabulary: () -> [String] = { ["Jarvis", "Hey Jarvis"] }
    /// True while a follow-up is accepted without the wake word.
    var inSession: () -> Bool = { false }
    var onPartial: ((String) -> Void)?
    var onFinal: ((String, PipelineTrace) -> Void)?
    var onLog: ((String) -> Void)?
    /// Recognition stopped and could not recover.
    var onError: ((String) -> Void)?

    /// A stream is replaced after this long, during silence.
    private static let sessionLifetime: TimeInterval = 600

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start() async throws {
        stop()
        let token = UUID(); preparation = token
        let requested = Locale(identifier: UserDefaults.standard.string(forKey: "jarvis.liveSpeech.locale") ?? "en-IN")
        guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: requested) else {
            throw MicManagerError.inputFailure("Apple speech does not support \(requested.identifier). Choose another language in Voice & Speech")
        }
        let module = Self.transcriber(supported)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            onLog?("Installing Apple speech for \(supported.identifier)…")
            try await request.downloadAndInstall()
        }
        guard let audioFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw MicManagerError.inputFailure("Apple speech has no compatible audio format")
        }
        guard preparation == token, !Task.isCancelled else { throw CancellationError() }
        locale = supported; format = audioFormat
        recentFailures = []
        isRunning = true
        openSession()
    }

    func stop() {
        preparation = UUID()
        isRunning = false
        closeSession()
    }

    /// Shortcut recordings and spoken replies own the microphone while they last.
    func setMuted(_ muted: Bool, for reason: MuteReason) {
        let wasMuted = !mutes.isEmpty
        if muted { mutes.insert(reason) } else { mutes.remove(reason) }
        guard isRunning, wasMuted != !mutes.isEmpty else { return }
        if mutes.isEmpty { openSession() } else { closeSession() }
    }

    private static func transcriber(_ locale: Locale) -> DictationTranscriber {
        DictationTranscriber(locale: locale, contentHints: [.shortForm], transcriptionOptions: [],
                             reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
    }

    private func openSession() {
        guard isRunning, mutes.isEmpty, session == nil, let locale, let format else { return }
        let id = UUID()
        let module = Self.transcriber(locale)
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .lingering))
        let input = SpeechAudioInput(format: format) { [weak self] message in
            Task { @MainActor in self?.fail(message, session: id) }
        }
        segments = SpeechSegments(); deliveredThrough = 0
        var opened = Session(id: id, analyzer: analyzer, input: input, startedAt: Self.now)
        // Attach first: audio queues here while the engine gets ready.
        LiveSpeechAudioBridge.shared.set(input)
        let context = AnalysisContext()
        context.contextualStrings[.general] = vocabulary()
        opened.tasks.append(Task { [weak self] in
            do {
                for try await result in module.results {
                    guard let self, self.session?.id == id else { return }
                    self.receive(String(result.text.characters), start: result.range.start.seconds,
                                 end: CMTimeRangeGetEnd(result.range).seconds, isFinal: result.isFinal)
                }
                self?.fail("Apple speech ended unexpectedly.", session: id)
            } catch { self?.fail(error.localizedDescription, session: id) }
        })
        opened.tasks.append(Task { [weak self] in
            do {
                try await analyzer.setContext(context)
                try await analyzer.prepareToAnalyze(in: format)
                try await analyzer.start(inputSequence: input.stream)
            } catch { self?.fail(error.localizedDescription, session: id) }
        })
        opened.tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, self.session?.id == id else { return }
                self.tick()
            }
        })
        session = opened
    }

    private func closeSession() {
        guard let closing = session else { return }
        session = nil
        LiveSpeechAudioBridge.shared.set(nil)
        closing.input.finish()
        closing.tasks.forEach { $0.cancel() }
        Task { await closing.analyzer.cancelAndFinishNow() }
        phrase?.helper?.cancel()
        finals.cancel()
        phrase?.trace.event("capture_cancelled")
        phrase = nil
        finishing = false
        segments = SpeechSegments()
    }

    private func receive(_ text: String, start: Double, end: Double, isFinal: Bool) {
        guard end > deliveredThrough + 0.01 else { return }
        segments.update(start: start, end: end, text: text, isFinal: isFinal)
        // While a phrase is being settled its words must not start another one.
        if !finishing { refreshPhrase() }
    }

    private func refreshPhrase() {
        let text = segments.text
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return }
        let now = Self.now
        if phrase == nil {
            let trace = PipelineTrace(source: "live")
            trace.event("first_partial", fields: ["engine": "apple"])
            phrase = Phrase(startedAt: now, trace: trace, changedAt: now)
            session?.input.beginPhrase()
        }
        guard phrase?.text != text else { return }
        phrase?.text = text
        phrase?.changedAt = now
        if phrase?.prepared == false, PromptRecorder.shared.isOn || LiveWriting(LiveEndpoint.words(text)) != nil {
            phrase?.prepared = true
            phrase?.helper = LiveParakeet.installed()
            session?.input.beginPhrase(using: phrase?.helper)
        }
        onPartial?(text)
    }

    private func tick() {
        guard let session, !finishing else { return }
        let meter = session.input.meter
        let now = Self.now
        guard let phrase else {
            // In a noisy room the engine can sit on its words until asked, so
            // speech that ended without any text yet still finishes a phrase.
            if meter.voiced >= 0.3, now - meter.lastVoiceAt >= LiveEndpoint.silenceSeconds {
                let voiced = meter.voiced
                finish(Phrase(startedAt: meter.lastVoiceAt - voiced, trace: PipelineTrace(source: "live"), changedAt: now),
                       in: session, reason: "silence before words")
                return
            }
            if finals.isEmpty, now - session.startedAt > Self.sessionLifetime, now - meter.lastVoiceAt > 2 {
                closeSession(); openSession()
            }
            return
        }
        // Speech the meter never noticed ends on its words settling instead.
        let heard = meter.lastVoiceAt >= phrase.startedAt - 3
        guard let reason = LiveEndpoint.reason(
            text: phrase.text, inSession: inSession(), quietFor: heard ? now - meter.lastVoiceAt : 0,
            stableFor: now - phrase.changedAt, lasting: now - phrase.startedAt, heardVoice: heard, isRecording: PromptRecorder.shared.isOn) else { return }
        finish(phrase, in: session, reason: reason)
    }

    private func finish(_ phrase: Phrase, in session: Session, reason: String) {
        finishing = true
        let stopped = Self.now
        let audio = session.input.endPhrase()
        let phraseEnd = segments.segments.last?.end
        session.input.meter.resetVoiced()
        phrase.trace.event("capture_stopped", fields: ["reason": reason])
        // A stuck system service must not end live listening.
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.fail("Apple speech did not finish the phrase.", session: session.id)
        }
        Task { [weak self] in
            defer { watchdog.cancel() }
            do { try await session.analyzer.finalize(through: nil) }
            catch { self?.fail(error.localizedDescription, session: session.id); return }
            // Final results arrive on the result stream just after finalize returns.
            for _ in 0..<(phrase.text.isEmpty ? 10 : 20) {
                guard let self, self.session?.id == session.id else { return }
                if self.segments.isSettled(through: phraseEnd) { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard let self, self.session?.id == session.id else { return }
            let settled = self.segments.takeSettled(through: phraseEnd)
            self.deliveredThrough = max(self.deliveredThrough, settled.end)
            self.phrase = nil
            self.finishing = false
            guard self.isRunning, self.session?.id == session.id else { return }
            let recorded = PromptRecorder.shared.isOn
            let writing = recorded ? LiveEndpoint.words(settled.text).count >= 4 : LiveWriting(LiveEndpoint.words(settled.text))?.isLong == true
            if !writing { phrase.helper?.cancel() }
            let helper = writing ? (phrase.prepared ? phrase.helper : LiveParakeet.installed()) : nil
            self.finals.submit(settled.text, audio: audio, helper: helper, timeout: 2.5 - (Self.now - stopped), isRecorded: recorded) {
                [weak self, trace = phrase.trace, id = session.id] text, replaced in
                guard let self, self.session?.id == id else { return }
                if writing {
                    let engine = replaced ? "Parakeet" : "Apple"
                    self.onLog?("[Speech] Writing used \(engine) in \(Int((Self.now - stopped) * 1000)) ms.")
                }
                trace.event("transcript_final", fields: ["characters": String(text.count), "reason": reason], text: text)
                if !text.isEmpty { self.onFinal?(text, trace) }
            }
            self.refreshPhrase() // Words spoken while this phrase was settling.
        }
    }

    private func fail(_ message: String, session id: UUID) {
        guard session?.id == id else { return }
        phrase?.trace.event("speech_failed", fields: ["reason": message])
        closeSession()
        guard isRunning else { return }
        let now = Self.now
        recentFailures = recentFailures.filter { now - $0 < 60 } + [now]
        guard recentFailures.count <= 3 else {
            isRunning = false
            onError?(message)
            return
        }
        onLog?("[Speech] \(message) Reconnecting…")
        let token = preparation
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, self.preparation == token else { return }
            self.openSession()
        }
    }
}

/// Thread-safe handoff from MicManager's existing tap; never touches UI there.
final class LiveSpeechAudioBridge: @unchecked Sendable {
    static let shared = LiveSpeechAudioBridge()
    private let lock = NSLock()
    private var input: SpeechAudioInput?
    func set(_ input: SpeechAudioInput?) { lock.lock(); self.input = input; lock.unlock() }
    func ingest(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); let current = input; lock.unlock(); current?.ingest(buffer)
    }
}
