import Accelerate
import Foundation

protocol LiveTranscriber: AnyObject, Sendable {
    func append(_ samples: [Int16])
    func finish(_ completion: @escaping @Sendable (String?) -> Void)
    func cancel()
}

/// One helper per utterance. Blocking pipe I/O stays off both the tap and the audio queue.
final class LiveParakeet: LiveTranscriber, @unchecked Sendable {
    private let queue = DispatchQueue(label: "jarvis.live.parakeet", qos: .userInitiated)
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let lock = NSLock()
    private var cancelled = false
    private var launched = false
    private var pending: [Float] = []
    private var lines: [String] = []

    @MainActor static func installed() -> LiveParakeet? {
        guard let runtime = try? SpeechModels.shared.runtime("parakeet") else { return nil }
        return LiveParakeet(runtime: runtime)
    }

    init(runtime: SpeechModels.Runtime) {
        queue.async { [self] in
            guard !lock.withLock({ cancelled }) else { return }
            process.executableURL = runtime.executable
            process.arguments = ["parakeet", runtime.directory.path, "chunks"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { return }
            do {
                try process.run()
                if lock.withLock({ launched = true; return cancelled }) { cancel() }
            } catch { cancel() }
        }
    }

    func cancel() {
        // A blocked read or write cannot service a cancellation queued behind it.
        let running = lock.withLock { cancelled = true; return launched }
        if running, process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    func append(_ samples: [Int16]) {
        queue.async { [self] in
            guard process.isRunning, !samples.isEmpty else { return }
            pending += vDSP.divide(vDSP.integerToFloatingPoint(samples, floatingPointType: Float.self), 32768)
            do {
                while pending.count >= 240_000 {
                    // Cut in the quietest 100 ms in the last few seconds of a model window.
                    let cut = stride(from: 224_000, through: 176_000, by: -800).min { a, b in
                        vDSP.sumOfSquares(pending[(a - 800)..<(a + 800)]) < vDSP.sumOfSquares(pending[(b - 800)..<(b + 800)])
                    }!
                    try decode(pending[..<cut])
                    pending.removeFirst(cut)
                }
            } catch { cancel() }
        }
    }

    func finish(_ completion: @escaping @Sendable (String?) -> Void) {
        queue.async { [self] in
            guard process.isRunning else { completion(nil); return }
            do {
                if !pending.isEmpty { try decode(pending[...]) }
                pending = []
                try input.fileHandleForWriting.close()
                process.waitUntilExit()
                completion(process.terminationStatus == 0 ? lines.joined(separator: " ") : nil)
            } catch { cancel(); completion(nil) }
        }
    }

    private func decode(_ samples: ArraySlice<Float>) throws {
        var count = UInt32(samples.count).littleEndian
        var packet = withUnsafeBytes(of: &count) { Data($0) }
        samples.withUnsafeBytes { packet.append(contentsOf: $0) }
        try input.fileHandleForWriting.write(contentsOf: packet)
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while line.count <= 65_536 {
            let n = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            line.append(contentsOf: buffer.prefix(n))
            if line.last == 10, let text = String(data: line.dropLast(), encoding: .utf8) {
                if !text.isEmpty { lines.append(text) }
                return
            }
        }
        throw CocoaError(.fileReadCorruptFile)
    }
}
