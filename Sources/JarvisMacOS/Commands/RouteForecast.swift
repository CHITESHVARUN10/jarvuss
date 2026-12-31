import AppKit

/// One speculative result for one final utterance. Nothing waits for the worker,
/// even on the first request while Rust is loading the embedded weights.
final class RouteForecast: @unchecked Sendable {
    static let enabled = ProcessInfo.processInfo.environment["JARVIS_ROUTE_MODEL"] == "1"

    private let process: pid_t?
    private let lock = NSLock()
    private var prediction: [PlannedAction]?

    init(process: pid_t?, predict: @escaping @Sendable () -> [PlannedAction]?) {
        self.process = process
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard self != nil, let actions = predict(), let self else { return }
            self.lock.withLock { self.prediction = actions }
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
            guard !ControlTools.sensitive(raw), let actions = coreRouteFallback(raw: raw, frontKind: kind, frontApp: name) else { return nil }
            let mapped = RustPipeline.map(actions)
            return mapped.count == actions.count ? mapped : nil
        }
        return (text, forecast)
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
