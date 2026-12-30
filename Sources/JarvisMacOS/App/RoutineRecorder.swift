import Foundation

@MainActor
final class RoutineRecorder {
    private struct Request {
        let words: String
        let contextual: Bool
        let assisted: Bool
    }
    private var recent: [Request] = []
    private var recording: [Request]?
    /// The rest of a sentence whose first part started early. Both are one request.
    private var rest = ""

    func expect(rest words: String) { rest = words }

    func remember(_ words: String, results: [ActionResult]) {
        guard !results.isEmpty, results.allSatisfy(\.success),
              !Logger.givesSecret(words), !ControlTools.sensitive(words) else { return }
        var contextual = words.range(of: #"(?i)\b(?:it|this|that|those|them|there|again|the (?:first|second|third|fourth|fifth|last|next|other|\d+(?:st|nd|rd|th)) one|number (?:\d+|one|two|three|four|five|six|seven|eight|nine|ten))\b"#, options: .regularExpression) != nil
        var assisted = false
        for result in results {
            if let acted = result.assistantActed {
                guard acted else { return }
                assisted = true
            }
            switch result.action {
            case .aiQuery where !assisted, .systemInfo, .fileQuery, .installPreview: return
            case .fileResult: contextual = true
            case .fileTask(let task): contextual = contextual || task.usesSelection
            case .app(let app):
                if ["reminders.list", "reminders.overdue", "calendar.list", "calendar.free", "calendar.week", "docker.list"].contains(app.op) { return }
            case .desktop(let command):
                if ["info.", "agent.", "control.", "routine.", "notes.", "watch."].contains(where: command.op.rawValue.hasPrefix)
                    || [.undo, .redo, .scrollStop, .cancelTimer, .startTyping].contains(command.op) { return }
                if [.openEntry, .clickPointer, .scrollAgain].contains(command.op) { contextual = true }
            default: break
            }
        }
        var request = Request(words: words, contextual: contextual, assisted: assisted)
        if !rest.isEmpty, words.caseInsensitiveCompare(rest) == .orderedSame, let first = recent.popLast() {
            rest = ""
            // "It" in the second part means the app opened by the first.
            request = Request(words: "\(first.words) and \(words)", contextual: first.contextual || contextual, assisted: first.assisted || assisted)
            if recording?.isEmpty == false { recording?.removeLast() }
        }
        recent.append(request)
        if recent.count > 100 { recent.removeFirst() }
        if let count = recording?.count, count <= 100 { recording?.append(request) }
    }

    func perform(_ command: DesktopCommand, in app: AppState) async -> ControllerResult {
        func reply(_ message: String, _ success: Bool = false) -> ControllerResult {
            ControllerResult(message: message, success: success, verification: .verified)
        }
        switch command.op {
        case .routineRecord:
            guard recording == nil else { return reply("I’m already recording commands.") }
            recording = []
            return reply("Recording successful requests to Jarvis. Say “save that as” and a name.", true)
        case .routineStop:
            guard recording != nil else { return reply("I’m not recording commands.") }
            recording = nil
            return reply("Stopped recording without saving.", true)
        default: break
        }
        let name = command.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.filter(\.isLetter).count >= 2, name.count <= 256, !ControlTools.sensitive(name), !Logger.givesSecret(name) else {
            return reply("Use a name with at least two letters and no private details.")
        }
        guard !Self.builtIn(name) else { return reply("“\(name)” is already a command. Choose another name.") }
        let count = max(1, command.value)
        let requests: [Request]
        if command.value == 0, let recording {
            guard recording.count <= 100 else { return reply("That recording has more than 100 commands. Start a shorter recording.") }
            requests = recording
        } else {
            guard count <= recent.count else { return reply("I don’t have enough successful commands to save.") }
            requests = Array(recent.suffix(count))
        }
        guard !requests.isEmpty else { return reply("No successful commands to save yet.") }
        if let request = requests.first(where: \.contextual) {
            return reply("“\(request.words)” depends on what was on screen. Use an exact name instead.")
        }
        guard !requests.contains(where: { $0.words.caseInsensitiveCompare(name) == .orderedSame }) else {
            return reply("A routine can’t call itself. Choose another name.")
        }
        let actions = requests.enumerated().map { index, request in
            var step = AutomationAction(type: .command, value: request.words, requiresPreviousSuccess: index > 0)
            if request.assisted { step.requiresAssistant = true }
            return step
        }
        var updated = app.automations
        if let index = updated.firstIndex(where: { $0.keyword.caseInsensitiveCompare(name) == .orderedSame }) {
            guard await ActionConfirmation.shared.ask("Replace “\(name)”?", detail: "This replaces the saved steps.", action: "Replace"),
                  !Task.isCancelled, updated == app.automations else { return reply("Kept the existing routine.") }
            updated[index].actions = actions
            updated[index].isDisabled = false
        } else {
            updated.append(VoiceAutomation(keyword: name, actions: actions))
        }
        do { try app.replaceAutomations(updated) }
        catch { return reply("Couldn’t save that routine.") }
        recording = nil
        return reply("Saved “\(name)” with \(actions.count) \(actions.count == 1 ? "step" : "steps").", true)
    }

    static func builtIn(_ name: String) -> Bool {
        if ["stop", "cancel", "abort", "cancel that", "stop that"].contains(name.lowercased())
            || QuickInfoMatcher.match(name.lowercased()) != nil || AppAliasResolver.knownAppName(name.lowercased()) != nil { return true }
        return corePrepareCommandPlan(raw: name).actions?.isEmpty == false
    }

    static func needsAssistant(_ plan: [PlannedAction]) -> Bool {
        plan.contains { if case .aiQuery = $0 { return true }; return false }
    }
}
