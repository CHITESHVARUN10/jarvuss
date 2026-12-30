import Foundation

/// What happens to a dictation after the rules: numbered speech becomes a list, and
/// the punctuation model marks up longer prose. Neither can change the words said.
enum DictationFormatter {
    enum Outcome: String { case list, punctuation, rules }
    struct Result {
        let text: String
        let outcome: Outcome
        var elapsedMs = 0
    }

    /// The speech models hear the pauses and punctuate well. Marking their text up again
    /// only added wrong commas, so the punctuation model gets long text that has hardly any.
    static func needsModel(_ rules: TranscriptFormatter.Output) -> Bool {
        let marks = rules.text.filter { ".,!?;:".contains($0) }.count
        return rules.outputWords > 25 && marks * 25 < rules.outputWords
    }

    static func format(_ rules: TranscriptFormatter.Output, sessionID: String? = nil,
                       prepared: DictationPunctuation.PreparedPrefix? = nil) async -> Result {
        if let list = TranscriptFormatter.list(in: rules.text) { return Result(text: list, outcome: .list) }
        guard needsModel(rules) else { return Result(text: rules.text, outcome: .rules) }
        let started = Date()
        let punctuated = await DictationPunctuation.format(rules.text, prepared: prepared)
        let result = Result(text: punctuated ?? rules.text, outcome: punctuated == nil ? .rules : .punctuation,
                            elapsedMs: Int(Date().timeIntervalSince(started) * 1000))
        var fields = ["event": punctuated == nil ? "unavailable" : "punctuation",
                      "words": String(rules.outputWords), "milliseconds": String(result.elapsedMs)]
        fields["session_id"] = sessionID
        DictationDevLog.append(fields, fileName: "dictation_polish.jsonl")
        return result
    }
}
