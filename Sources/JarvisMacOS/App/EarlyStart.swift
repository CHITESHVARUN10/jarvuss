import Foundation

/// Starts a safe command while the user is still speaking, and keeps it from
/// running again when the whole sentence arrives. Opening an app and scrolling
/// are the only commands that may start early: a wrong guess harms nothing.
@MainActor
final class EarlyStart {
    /// Words that stay the same this long are no longer being corrected.
    static let steady: Duration = .milliseconds(200)
    private(set) var started: PlannedAction?
    private var waiting: Task<Void, Never>?
    private var heard = ""

    /// The words so far. `run` gets a command that can start now and tells whether it was taken.
    func hear(_ text: String, apps: SpokenAppMatcher, run: @escaping (String) -> Bool) {
        guard started == nil, text != heard else { return }
        heard = text
        waiting?.cancel()
        // "Open Safari and …": the first part is complete, whatever follows.
        if let (head, _) = Self.split(text), let action = Self.command(in: head, apps: apps), case .openApp = action {
            if run(head) { started = action }
            return
        }
        guard let action = Self.command(in: text, apps: apps) else { return }
        waiting = Task { [weak self] in
            try? await Task.sleep(for: Self.steady)
            guard !Task.isCancelled, let self, started == nil, run(text) else { return }
            started = action
        }
    }

    /// The sentence is over. Returns what is still left to do, or nil when everything already ran.
    func finish(_ text: String, plan: (String) -> [PlannedAction] = EarlyStart.plan) -> String? {
        defer { reset() }
        waiting?.cancel()
        guard let started else { return text }
        let whole = plan(text)
        if whole == [started] { return nil }
        // Only the exact rest may run alone. Anything unclear runs as a whole.
        guard whole.count > 1, whole.first == started, let (_, rest) = Self.split(text), plan(rest) == Array(whole.dropFirst()) else { return text }
        return rest
    }

    func reset() {
        waiting?.cancel()
        (waiting, started, heard) = (nil, nil, "")
    }

    /// The single safe command in these words, if there is exactly one.
    nonisolated static func command(in text: String, apps: SpokenAppMatcher) -> PlannedAction? {
        guard !LiveEndpoint.isUnfinished(text) else { return nil }
        let actions = plan(text)
        guard actions.count == 1, let action = actions.first else { return nil }
        switch action {
        case .openApp(let name):
            // "Open visual" may become "open Visual Studio Code", and "open notes" is one of several.
            let key = name.lowercased(), known = apps.names.filter { $0.lowercased() == key }
            return known.count == 1 && !apps.names.contains { $0.lowercased().hasPrefix(key + " ") } ? action : nil
        case .desktop(let command):
            // "Scroll" alone usually goes on: "… down on the right side".
            guard text.split(separator: " ").count > 1 else { return nil }
            return [.scrollUp, .scrollDown, .scrollLeft, .scrollRight, .scrollStart, .scrollStop].contains(command.op) ? action : nil
        default: return nil
        }
    }

    nonisolated static func plan(_ text: String) -> [PlannedAction] { corePrepareCommandPlan(raw: text).actions.map(RustPipeline.map) ?? [] }

    nonisolated static func split(_ text: String) -> (head: String, rest: String)? {
        guard let gap = text.range(of: #",?\s+(and then|and|then)\s+"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let rest = text[gap.upperBound...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : (String(text[..<gap.lowerBound]), rest)
    }
}
