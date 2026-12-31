import Foundation

struct LiveWriting {
    private static let verbs: Set<String> = ["write", "type", "draft", "compose", "dictate", "reply"]
    private static let starts: Set<String> = ["write", "make", "create", "prepare", "record", "give", "start", "take", "build", "generate"]
    private static let kinds: Set<String> = ["a", "an", "the", "me", "down", "up", "my", "new", "another", "big", "long", "short", "quick", "detailed", "good", "better", "proper", "clear", "full"]
    private static let fillers: Set<String> = [
        "jarvis", "hey", "hi", "okay", "ok", "now", "please", "just", "so", "um", "uh", "and", "then", "also",
    ]
    private static let requests = [["can", "you"], ["could", "you"], ["will", "you"], ["would", "you"], ["i", "want", "you", "to"]]

    let command: ArraySlice<String>
    let isLong: Bool
    var trailsOff: Bool {
        guard let last = command.last else { return false }
        return ["basically", "saying", "telling", "about", "to", "the", "a", "and", "with", "but", "because", "if", "when", "while", "an", "is", "was", "i"].contains(last)
            || command.suffix(2) == ["for", "example"] || command.suffix(2) == ["that", "it"]
            || (last == "that" && (command.count == 2 || isLong))
    }

    init?(_ words: [String]) {
        var rest = words[...]
        while let first = rest.first {
            if Self.fillers.contains(first) { rest = rest.dropFirst() }
            else if let prefix = Self.requests.first(where: { rest.starts(with: $0) }) { rest = rest.dropFirst(prefix.count) }
            else { break }
        }
        guard let verb = rest.first else { return nil }
        isLong = rest.count >= 8
        if Self.verbs.contains(verb) || rest.starts(with: ["send", "a", "message"])
            || (["tell", "ask"].contains(verb) && rest.dropFirst().first == "the" && rest.contains("thread")) {
            command = rest
        } else if let index = rest.indices.first(where: { i in
            guard Self.starts.contains(rest[i]) else { return false }
            let target = rest[(i + 1)...].drop(while: { Self.kinds.contains($0) })
            return target.first == "prompt" || rest[i] == "write" && ["message", "email"].contains(target.first ?? "")
        }) {
            command = rest[index...]
        } else { return nil }
    }

    /// While a prompt is recorded any phrase may be exchanged, as long as it is about as long.
    static func recorded(apple: String, parakeet: String) -> String? {
        let old = LiveEndpoint.words(apple).count, new = LiveEndpoint.words(parakeet).count
        return old >= 4 && new * 3 >= old * 2 && new * 2 <= old * 3 + 4 ? parakeet : nil
    }

    /// Keep the address even when the second recognizer dropped or misspelled the name.
    static func replacement(apple: String, parakeet: String) -> String? {
        let original = LiveEndpoint.words(apple)
        let other = LiveEndpoint.words(parakeet)
        guard let request = LiveWriting(original), let verb = request.command.first else { return nil }
        var candidate = parakeet
        let opening = original[..<request.command.startIndex]
        if opening.contains("jarvis") {
            guard let index = other.prefix(opening.count + 3).firstIndex(of: verb) else { return nil }
            let prefix = other[..<index]
            if !prefix.contains("jarvis") {
                guard !prefix.contains(where: { ["not", "don't", "never", "stop", "cancel"].contains($0) }) else { return nil }
                func start(_ text: String, _ index: Int) -> String.Index? {
                    text.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.dropFirst(index).first?.startIndex
                }
                guard let a = start(apple, opening.count), let b = start(parakeet, index) else { return nil }
                candidate = String(apple[..<a]) + parakeet[b...]
            }
        }
        guard let result = LiveWriting(LiveEndpoint.words(candidate)), result.command.first == verb,
              result.command.count * 3 >= request.command.count * 2 else { return nil }
        return candidate
    }
}

/// Apple can finish the next command while a previous recording is still decoding.
@MainActor
final class LiveFinals {
    private final class Entry {
        let apple: String
        let helper: LiveTranscriber?
        let deliver: (String, Bool) -> Void
        var isRecorded = false
        var timer: Task<Void, Never>?
        var ready = false
        var replacement: String?

        init(_ apple: String, helper: LiveTranscriber?, deliver: @escaping (String, Bool) -> Void) {
            self.apple = apple
            self.helper = helper
            self.deliver = deliver
        }
    }
    private var entries: [Entry] = []
    var isEmpty: Bool { entries.isEmpty }

    func submit(_ apple: String, audio: LivePhraseAudio, helper: LiveTranscriber?, timeout: TimeInterval, isRecorded: Bool = false,
                deliver: @escaping (String, Bool) -> Void) {
        let entry = Entry(apple, helper: helper, deliver: deliver)
        entry.isRecorded = isRecorded
        entries.append(entry)
        guard let helper, timeout > 0 else { resolve(entry, nil); return }
        entry.timer = Task { [weak self, weak entry] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let entry else { return }
            self?.resolve(entry, nil)
        }
        audio.finish(using: helper) { [weak self, weak entry] text in
            Task { @MainActor in
                guard let entry else { return }
                self?.resolve(entry, text)
            }
        }
    }

    private func resolve(_ entry: Entry, _ text: String?) {
        guard !entry.ready else { return }
        entry.ready = true
        entry.timer?.cancel()
        entry.helper?.cancel()
        entry.replacement = text.flatMap { entry.isRecorded ? LiveWriting.recorded(apple: entry.apple, parakeet: $0) : LiveWriting.replacement(apple: entry.apple, parakeet: $0) }
        while let first = entries.first, first.ready {
            entries.removeFirst()
            first.deliver(first.replacement ?? first.apple, first.replacement != nil)
        }
    }

    func cancel() {
        for entry in entries {
            entry.timer?.cancel()
            entry.helper?.cancel()
        }
        entries.removeAll()
    }
}
