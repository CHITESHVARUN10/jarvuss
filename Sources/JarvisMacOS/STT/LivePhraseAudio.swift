import AVFoundation

/// Retain a short lead-in until either the meter or Apple detects speech.
struct LiveAudioRing {
    private let leadIn: Int
    private let limit: Int
    private var samples: [Int16] = []
    private var cursor = 0
    private var recording = false
    var count: Int { samples.count }

    init(leadIn: Int = 16_000, limit: Int = 120 * 16_000) {
        precondition(leadIn > 0 && limit >= leadIn)
        self.leadIn = leadIn
        self.limit = limit
    }

    mutating func begin() {
        guard !recording else { return }
        samples = take()
        recording = true
    }

    mutating func append(_ input: UnsafeBufferPointer<Int16>) {
        let capacity = recording ? limit : leadIn
        var remaining = input[...]
        if count < capacity {
            let fresh = remaining.prefix(capacity - count)
            samples.append(contentsOf: fresh)
            remaining = remaining.dropFirst(fresh.count)
        }
        while !remaining.isEmpty {
            let part = remaining.prefix(capacity - cursor)
            samples.replaceSubrange(cursor..<(cursor + part.count), with: part)
            cursor = (cursor + part.count) % capacity
            remaining = remaining.dropFirst(part.count)
        }
    }

    mutating func take() -> [Int16] {
        defer { samples = []; cursor = 0 }
        if cursor == 0 { return samples }
        return Array(samples[cursor...]) + samples[..<cursor]
    }
}

/// Captured by each accepted buffer. A phrase boundary swaps the destination
/// immediately, even if Apple's final result is still in flight.
final class LivePhraseAudio: @unchecked Sendable {
    private let queue: DispatchQueue
    private var ring = LiveAudioRing()
    private var transcriber: LiveTranscriber?

    init(queue: DispatchQueue) { self.queue = queue }

    func begin(using helper: LiveTranscriber? = nil) {
        queue.async { [self] in
            ring.begin()
            if let helper { transcriber = helper }
            feed()
        }
    }

    func observe(_ buffer: AVAudioPCMBuffer, voice: Bool) {
        guard let samples = buffer.int16ChannelData?[0] else { return }
        if voice { ring.begin() }
        ring.append(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
        feed()
    }

    private func feed() {
        if ring.count >= 15 * 16_000 { transcriber?.append(ring.take()) }
    }

    func finish(using helper: LiveTranscriber, completion: @escaping @Sendable (String?) -> Void) {
        queue.async { [self] in
            helper.append(ring.take())
            helper.finish(completion)
        }
    }
}
