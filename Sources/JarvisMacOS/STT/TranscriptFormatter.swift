import Foundation

/// Wispr-Flow-style deterministic cleanup of a dictated transcript.
///
/// The rules pass lives in the Rust core. Swift owns the `Output` contract.
enum TranscriptFormatter {

    struct Output {
        let text: String
        let fillerRemovals: Int
        let correctionResolves: Int
        let unboundedCorrections: Int
        let inputWords: Int

        var outputWords: Int { text.split(separator: " ").count }
    }

    static func format(_ raw: String) -> Output {
        let value = coreFormatTranscript(raw: raw)
        return Output(
            text: value.text,
            fillerRemovals: Int(value.fillerRemovals),
            correctionResolves: Int(value.correctionResolves),
            unboundedCorrections: Int(value.unboundedCorrections),
            inputWords: Int(value.inputWords)
        )
    }

    /// "First milk, second eggs, third bread" as a list, or nil for ordinary speech.
    static func list(in text: String) -> String? { coreFormatSpokenList(text: text) }
}
