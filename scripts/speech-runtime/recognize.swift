import Accelerate
import CoreML
import Foundation

private let window = 240_000
private let frame = 1_280  // 8 mel frames of 10 ms

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func array(_ output: MLFeatureProvider, _ name: String) throws -> MLMultiArray {
    guard let value = output.featureValue(for: name)?.multiArrayValue else {
        throw Failure("Missing model output \(name)")
    }
    return value
}

private final class Recognizer {
    let preprocessor, encoder, decoder, joint: MLModel
    let pieces: [String]
    let audio, length, target, hidden, cell, encoderStep, decoderStep: MLMultiArray
    let audioInput, decoderInput, jointInput: MLDictionaryFeatureProvider
    let decoderOptions = MLPredictionOptions()

    init(directory: URL) throws {
        func load(_ name: String, _ units: MLComputeUnits = .cpuAndNeuralEngine) throws -> MLModel {
            let config = MLModelConfiguration()
            config.computeUnits = units
            return try MLModel(contentsOf: directory.appendingPathComponent(name + ".mlmodelc"), configuration: config)
        }
        let vocab = try Data(contentsOf: directory.appendingPathComponent("parakeet_vocab.json"))
        let table = try JSONDecoder().decode([Int: String].self, from: vocab)
        pieces = try (0..<1024).map { id in
            guard let piece = table[id] else { throw Failure("Missing vocabulary piece \(id)") }
            return piece.hasPrefix("<") && piece.hasSuffix(">") ? "" : piece
        }

        preprocessor = try load("Preprocessor", .cpuOnly)
        encoder = try load("Encoder")
        decoder = try load("Decoder")
        joint = try load("JointDecision")

        audio = try MLMultiArray(shape: [1, NSNumber(value: window)], dataType: .float32)
        length = try MLMultiArray(shape: [1], dataType: .int32)
        audioInput = try MLDictionaryFeatureProvider(dictionary: ["audio_signal": audio, "audio_length": length])

        target = try MLMultiArray(shape: [1, 1], dataType: .int32)
        let one = try MLMultiArray(shape: [1], dataType: .int32)
        one[0] = 1
        hidden = try MLMultiArray(shape: [2, 1, 640], dataType: .float32)
        cell = try MLMultiArray(shape: [2, 1, 640], dataType: .float32)
        decoderInput = try MLDictionaryFeatureProvider(dictionary: [
            "targets": target, "target_length": one, "h_in": hidden, "c_in": cell,
        ])
        encoderStep = try MLMultiArray(shape: [1, 1024, 1], dataType: .float32)
        decoderStep = try MLMultiArray(shape: [1, 640, 1], dataType: .float32)
        decoderOptions.outputBackings = ["h_out": hidden, "c_out": cell, "decoder": decoderStep]
        jointInput = try MLDictionaryFeatureProvider(dictionary: [
            "encoder_step": encoderStep, "decoder_step": decoderStep,
        ])
    }

    private func predict(_ token: Int) throws {
        target[0] = NSNumber(value: token)
        let output = try decoder.prediction(from: decoderInput, options: decoderOptions)
        // Core ML can decline a requested output backing.
        for (key, buffer) in [("decoder", decoderStep), ("h_out", hidden), ("c_out", cell)] {
            let value = try array(output, key)
            if value !== buffer {
                guard value.dataType == .float32, value.shape == buffer.shape, value.strides == buffer.strides else {
                    throw Failure("Invalid decoder output " + key)
                }
                memcpy(buffer.dataPointer, value.dataPointer, buffer.count * 4)
            }
        }
    }

    private func recognize(_ samples: ArraySlice<Float>, preparing: Bool = false) throws -> String {
        if !preparing && samples.allSatisfy({ $0 == 0 }) { return "" }
        let count = samples.count
        samples.withUnsafeBytes { bytes in
            memcpy(audio.dataPointer, bytes.baseAddress!, bytes.count)
            memset(audio.dataPointer + bytes.count, 0, (window - count) * 4)
        }
        let valid = min(window, (count + frame - 1) / frame * frame)
        length[0] = NSNumber(value: valid)
        let mel = try preprocessor.prediction(from: audioInput)
        let encoded = try encoder.prediction(from: mel)
        let features = try array(encoded, "encoder")
        let frames = try min(array(encoded, "encoder_length")[0].intValue, (valid + frame - 1) / frame)
        guard features.dataType == .float32, features.shape.count == 3,
              features.shape[1] == 1024, frames > 0, frames <= features.shape[2].intValue else {
            throw Failure("Invalid encoder output")
        }

        let blank = pieces.count
        memset(hidden.dataPointer, 0, hidden.count * 4)
        memset(cell.dataPointer, 0, cell.count * 4)
        try predict(blank)
        var text = ""
        var index = 0
        var emitted = 0
        let channelStride = features.strides[1].intValue
        let timeStride = features.strides[2].intValue
        let step = encoderStep.dataPointer.assumingMemoryBound(to: Float.self)
        while index < frames {
            let source = features.dataPointer.assumingMemoryBound(to: Float.self) + index * timeStride
            for i in 0..<1024 { step[i] = source[i * channelStride] }
            let decision = try joint.prediction(from: jointInput)
            let token = try array(decision, "token_id")[0].intValue
            var skip = try array(decision, "duration")[0].intValue
            guard (0...blank).contains(token), (0...4).contains(skip) else {
                throw Failure("Invalid joint decision")
            }
            if token == blank {
                skip = max(1, skip)
            } else {
                text += pieces[token]
                emitted += 1
                if emitted >= 2 { skip = max(1, skip) }
                if index + skip < frames { try predict(token) }
            }
            if skip > 0 { emitted = 0 }
            index += skip
        }
        return text.replacingOccurrences(of: "▁", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func prepare() throws {
        _ = try recognize(Array(repeating: 0, count: window)[...], preparing: true)
    }

    func transcribe(_ samples: [Float]) throws -> String {
        if samples.count <= window { return try recognize(samples[...]) }
        // Minimize energy in a 100 ms region with both halves fitting one window.
        var cut = samples.count / 2
        var best = Float.infinity
        let margin = max(frame, samples.count - window)
        for i in stride(from: margin, through: samples.count - margin, by: 160) {
            let energy = vDSP.sumOfSquares(samples[(i - 800)..<(i + 800)])
            if energy < best || (energy == best && abs(i - samples.count / 2) < abs(cut - samples.count / 2)) {
                best = energy
                cut = i
            }
        }
        return try [recognize(samples[..<cut]), recognize(samples[cut...])].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

private func run() throws {
    let args = CommandLine.arguments
    guard args.count == 4, args[1] == "parakeet", ["chunks", "prepare"].contains(args[3]) else {
        throw Failure("Usage: JarvisSpeech parakeet <directory> chunks|prepare")
    }
    let recognizer = try autoreleasepool {
        try Recognizer(directory: URL(fileURLWithPath: args[2]))
    }
    if args[3] == "prepare" {
        try recognizer.prepare()
        return
    }
    while true {
        var size: UInt32 = 0
        let read = fread(&size, 1, 4, stdin)
        if read == 0 && feof(stdin) != 0 { return }
        guard read == 4, (1...336_000).contains(size) else { throw Failure("Invalid recording size") }
        var samples = [Float](repeating: 0, count: Int(size))
        guard fread(&samples, 4, Int(size), stdin) == size else { throw Failure("Incomplete recording") }
        let text = try autoreleasepool { try recognizer.transcribe(samples) }
        let line = text.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        guard puts(line) >= 0, fflush(stdout) == 0 else { throw Failure("Failed to write transcript") }
    }
}

signal(SIGPIPE, SIG_IGN)
do {
    try run()
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
