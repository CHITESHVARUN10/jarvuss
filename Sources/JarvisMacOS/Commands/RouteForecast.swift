import AppKit

/// Scout's answer for one final utterance: steps Jarvis knows, then what is left for the assistant.
/// It works beside the exact rules. Only a request on its way to the assistant waits for it, and only briefly.
final class RouteForecast: @unchecked Sendable {
    static let enabled = ProcessInfo.processInfo.environment["JARVIS_ROUTE_MODEL"] != "0"

    /// The first answer would take a fifth of a second and come too late.
    static func warm() {
        guard enabled else { return }
        DispatchQueue.global(qos: .utility).async { _ = coreScoutPlan(raw: "open notes and tell me what is new", frontKind: "other", frontApp: "") }
    }

    private let process: pid_t?
    private let lock = NSLock()
    private var prediction: [PlannedAction]?
    private var isDone = false

    init(process: pid_t?, predict: @escaping @Sendable () -> [PlannedAction]?) {
        self.process = process
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard self != nil else { return }
            let actions = predict()
            guard let self else { return }
            self.lock.withLock { self.prediction = actions; self.isDone = true }
        }
    }

    /// Reuse the planner's existing front-app lookup. Never pass screen
    /// contents or a partial transcript to the classifier.
    @MainActor static func start(_ raw: String, live: Bool) -> (String, RouteForecast?) {
        let front = FrontApp.shared.target
        let browser = front?.bundleIdentifier.flatMap(PageMediaBrowser.init(rawValue:)) != nil
        let text = browser ? ActionPlanner.tabWords(raw) : raw
        guard live, enabled, !LiveAgent.shared.asksBack else { return (text, nil) }

        let kind: String
        let name = front?.localizedName ?? ""
        if let front {
            let id = front.bundleIdentifier ?? ""
            if id == "com.apple.finder" { kind = "finder" }
            else if DesktopController.browsers.contains(id) { kind = "browser" }
            else if DesktopController.isTerminal(front) { kind = "terminal" }
            else if ["com.spotify.client", "com.apple.Music"].contains(id) { kind = "music" }
            else if ChatOpener.supports(name) || ["Slack", "Messages", "Discord", "Telegram"].contains(name) { kind = "chat" }
            else { kind = "other" }
        } else { kind = "unknown" }
        let forecast = RouteForecast(process: front?.processIdentifier) {
            guard !ControlTools.sensitive(raw), let plan = coreScoutPlan(raw: raw, frontKind: kind, frontApp: name) else { return nil }
            let mapped = RustPipeline.map(plan.actions)
            guard mapped.count == plan.actions.count else { return nil }
            return plan.rest.isEmpty ? mapped : mapped + [.aiQuery(plan.rest)]
        }
        return (text, forecast)
    }

    /// The assistant needs seconds to start, so a few milliseconds here are never noticed.
    func settle(within limit: Duration = .milliseconds(60)) async {
        let end = ContinuousClock.now + limit
        while !lock.withLock({ isDone }), ContinuousClock.now < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(3)) }
    }

    /// Steps of Jarvis's own, and then a task for the assistant.
    static func isCombined(_ actions: [PlannedAction]?) -> Bool {
        guard let actions, actions.count > 1, case .aiQuery = actions.last else { return false }
        return true
    }

    func ready(current: @autoclosure () -> pid_t?) -> [PlannedAction]? {
        guard lock.try() else { return nil }
        let actions = prediction
        prediction = nil
        lock.unlock()
        guard let actions, current() == process else { return nil }
        return actions
    }

    @MainActor func take() -> [PlannedAction]? {
        guard let actions = ready(current: FrontApp.shared.target?.processIdentifier),
              !Task.isCancelled, !LiveAgent.shared.asksBack else { return nil }
        ScreenAhead.shared.forget()
        return actions
    }
}
