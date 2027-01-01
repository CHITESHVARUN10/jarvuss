import Foundation
import NaturalLanguage

/// The bundled English model proposes punctuation and casing. Render from the
/// original tokens so its output cannot replace words, names, URLs or numbers.
enum DictationPunctuation {
    struct PreparedPrefix {
        let original: String
        let formatted: String

        func remaining(in text: String) -> String? {
            if text == original { return "" }
            guard text.hasPrefix(original + " ") else { return nil }
            return String(text.dropFirst(original.count + 1))
        }
    }

    static func completedPrefix(in partial: String) -> String? {
        // Leave the last sentence alone until the recognizer supplies words
        // after its boundary. Abbreviations and decimal points stay inside it.
        guard let boundary = partial.indices.last(where: { index in
            guard ".!?".contains(partial[index]) else { return false }
            let next = partial.index(after: index)
            return next < partial.endIndex && partial[next].isWhitespace &&
                partial[next...].contains(where: \.isLetter)
        }) else { return nil }
        return String(partial[...boundary])
    }

    static func format(_ text: String, prepared: PreparedPrefix? = nil, bundle: Bundle = .main) async -> String? {
        guard !text.contains(where: \.isNewline), text.utf8.count <= 32_768,
              NLLanguageRecognizer.dominantLanguage(for: text) == .english,
              let frameworks = bundle.privateFrameworksURL,
              let resources = bundle.resourceURL else { return nil }
        if let prepared, let remaining = prepared.remaining(in: text) {
            if remaining.isEmpty { return prepared.formatted }
            if let suffix = await format(remaining, bundle: bundle) {
                return prepared.formatted + " " + suffix
            }
        }
        let library = frameworks.appendingPathComponent("JarvisSpeech/libsherpa-onnx-c-api.dylib").path
        let model = resources.appendingPathComponent("punctuation-model").path
        let cancellation = CoreInferenceCancellation()
        return await withTaskCancellationHandler {
            await RustPipeline.runBlocking {
                corePunctuateDictation(text: text, library: library, model: model, cancellation: cancellation)
            }
        } onCancel: { cancellation.cancel() }
    }

    /// The phrases of a recorded prompt as clean text: no "um", sentences where the speaker ended them, spoken lists laid out.
    static func prompt(_ parts: [String], bundle: Bundle = .main) async -> String {
        // Without the model the stops of the speech model stay.
        let library = bundle.privateFrameworksURL?.appendingPathComponent("JarvisSpeech/libsherpa-onnx-c-api.dylib").path ?? ""
        let model = NLLanguageRecognizer.dominantLanguage(for: parts.joined(separator: " ")) == .english
            ? bundle.resourceURL?.appendingPathComponent("punctuation-model").path ?? "" : ""
        let cancellation = CoreInferenceCancellation()
        return await RustPipeline.runBlocking { coreFinishDictatedPrompt(parts: parts, library: library, model: model, cancellation: cancellation) }
    }

    static func applying(_ proposal: String, to original: String) -> String? {
        coreApplyDictationPunctuation(proposal: proposal, original: original)
    }
}
