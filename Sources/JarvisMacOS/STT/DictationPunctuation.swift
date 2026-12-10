import Foundation
import NaturalLanguage

/// The bundled English model proposes punctuation and casing. Render from the
/// original tokens so its output cannot replace words, names, URLs or numbers.
enum DictationPunctuation {
    private static let marks = CharacterSet(charactersIn: ".,?!:;")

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
        let process = Process()
        process.executableURL = frameworks.appendingPathComponent("JarvisSpeech/JarvisPunctuation")
        let model = resources.appendingPathComponent("punctuation-model")
        process.arguments = [model.appendingPathComponent("model.int8.onnx").path,
                             model.appendingPathComponent("bpe.vocab").path]
        guard let result = try? await process.runCapturingOutputAsync(timeout: 1, input: Data(text.utf8)),
              result.status == 0, !Task.isCancelled else { return nil }
        return applying(result.stdout, to: text)
    }

    static func applying(_ proposal: String, to original: String) -> String? {
        let observed = proposal.split(whereSeparator: \.isWhitespace)
        let source = original.split(whereSeparator: \.isWhitespace)
        guard observed.count == source.count, !source.isEmpty else { return nil }
        var verified: [String] = []
        verified.reserveCapacity(source.count)
        for (word, suggested) in zip(source, observed) {
            let base = String(word.reversed().drop(while: isMark).reversed())
            let candidate = String(suggested.reversed().drop(while: isMark).reversed())
            guard !base.isEmpty, base.lowercased() == candidate.lowercased() else { return nil }
            let hasExistingSuffix = word.count != base.count
            let suffix = hasExistingSuffix ? word.dropFirst(base.count) : suggested.dropFirst(candidate.count)
            let isPlain = base.allSatisfy(\.isLetter)
            let mayCapitalize = isPlain && base == base.lowercased() &&
                candidate.first?.isUppercase == true
            let cased = mayCapitalize ? base.prefix(1).uppercased() + base.dropFirst() : base
            let mutableSuffix = isPlain && suffix.count <= 1
            verified.append(cased +
                            (hasExistingSuffix || mutableSuffix ? String(suffix) : ""))
        }
        return verified.joined(separator: " ")
    }

    private static func isMark(_ character: Character) -> Bool {
        character.unicodeScalars.count == 1 && character.unicodeScalars.allSatisfy(marks.contains)
    }
}
