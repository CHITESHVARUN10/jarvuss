import Foundation

/// Pure text policy lives in Rust. Swift delivers diagnostics and validates the
/// final command through the existing command admission path.
enum TranscriptSanitizer {
    static func isHallucinatedSingleton(_ text: String) -> Bool { coreHallucinatedSingleton(text: text) }
    static func normalizeCompact(_ text: String) -> String { coreNormalizeCompact(text: text) }
    static func normalizedTokens(from text: String) -> [String] { coreNormalizedTokens(text: text) }
    static func sanitizeSpokenCommand(_ text: String) -> String { coreSanitizeSpoken(text: text) }
    static func containsWakeWord(_ text: String) -> Bool { coreContainsWakeWord(text: text) }

    /// Spellings speech engines produce for a spoken "Jarvis". Safe anywhere:
    /// none of them is a common word.
    private static let wakeVariants = try! NSRegularExpression(
        pattern: #"\b(?:jarvis(?:'s|es)?|jervis|javis|jarvas|jarvus|jarviss|jarbis|jarviz|jarves|jaarvis|jarwis|jarvish|jarvesh|jar vis)\b"#,
        options: [.caseInsensitive])
    /// Real names or fragments that only mean "Jarvis" when they open the
    /// utterance, optionally after "hey" / "okay".
    private static let leadingWakeVariants = try! NSRegularExpression(
        pattern: #"^(\W*(?:(?:hey|hi|ok|okay)\W+)?)(?:travis|charvis|chavis|garvis|jawa|jargus|jarvi|jarv)\b"#,
        options: [.caseInsensitive])

    /// Rewrites misheard wake words to "Jarvis" so the wake-word split and
    /// live endpointing see the word the user actually said.
    static func canonicalizeWakeWord(_ text: String) -> String {
        var result = text
        var range = NSRange(result.startIndex..., in: result)
        result = leadingWakeVariants.stringByReplacingMatches(in: result, range: range, withTemplate: "$1Jarvis")
        range = NSRange(result.startIndex..., in: result)
        return wakeVariants.stringByReplacingMatches(in: result, range: range, withTemplate: "Jarvis")
    }
    static func normalizeMisheardTargets(in command: String) -> String { coreNormalizeMisheardTargets(command: command) }
    static func removeTrailingWakeWordFragment(from command: String) -> String { coreRemoveWakeFragment(command: command) }
    static func collapseRepeatedWords(_ text: String) -> String { coreCollapseRepeatedWords(text: text) }
    static func collapseRepeatedPhrases(_ text: String, maxPhraseWords: Int = 10, minRepeats: Int = 3) -> String {
        coreCollapseRepeatedPhrases(text: text, maxPhraseWords: Int64(maxPhraseWords), minRepeats: Int64(minRepeats))
    }
    static func hasRepeatedPhraseLoop(_ text: String) -> Bool { coreRepeatedPhraseLoop(text: text) }

    static func cleanVoiceSegment(_ segment: String, onLog: ((String) -> Void)? = nil) -> String? {
        if corePersonalCommand(raw: segment) != nil { return segment }
        // Words for a T3 Code message are kept exactly, "please" included.
        let thread = coreT3Command(raw: segment).flatMap { RustPipeline.map($0) }
        if case .desktop(let command)? = thread, [.threadWrite, .t3Find].contains(command.op), !command.target.isEmpty { return segment }
        let result = corePrepareVoiceSegment(text: segment)
        if result.normalized != result.beforeNormalization {
            onLog?("[Normalize] '\(result.beforeNormalization)' → '\(result.normalized)'")
        }
        // A long request is never cut short, because its end may change what it means.
        let command = result.normalized
        guard let validated = CommandValidator.validate(command) else {
            // "Open the thread that is on the left under the project …" is long and still clear.
            if thread != nil { return command }
            if !command.isEmpty { onLog?("[Validator] Rejected segment: '\(command)'") }
            return nil
        }
        return validated
    }

    static func sanitizeBatch(_ raw: [String], maxBatchSize: Int = 3, onLog: ((String) -> Void)? = nil) -> [String] {
        let result = coreSanitizeTranscriptBatch(raw: raw, maxBatchSize: Int64(maxBatchSize))
        result.logs.forEach { onLog?($0) }
        return result.commands
    }
}
