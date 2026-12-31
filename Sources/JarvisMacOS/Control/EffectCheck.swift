import AppKit
import ApplicationServices

/// Tells whether something Jarvis did can be seen on screen, so that "done"
/// is only said when it is true.
struct EffectCheck {
    private let pid: pid_t, target: ScreenElement?, before: [String]

    /// Looks at the app just before the step.
    init(_ app: NSRunningApplication, _ element: AXUIElement? = nil) async {
        pid = app.processIdentifier
        target = element.map { ScreenElement(element: $0, label: "", role: "", frame: .zero) }
        before = await Self.look(pid, target)
    }

    /// Single immediate check without sleeping, used by event-driven waiters.
    func hasChangedNow() async -> Bool {
        Self.differs(before, await Self.look(pid, target))
    }

    /// True as soon as something is different. Checks immediately at t=0, then backs off
    /// adaptively instead of paying a fixed 50 ms sleep before the first observation.
    func changed(within limit: Duration = .milliseconds(600)) async -> Bool {
        let deadline = ContinuousClock.now + limit
        var poll = Duration.milliseconds(8)
        while !Task.isCancelled {
            if Self.differs(before, await Self.look(pid, target)) { return true }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            let nap = remaining < poll ? remaining : poll
            try? await Task.sleep(for: nap)
            poll = min(.milliseconds(32), poll * 2)
        }
        return false
    }

    static func differs(_ before: [String], _ now: [String]) -> Bool { !before.isEmpty && !now.isEmpty && before != now }

    /// A cheap fingerprint of what a click or shortcut normally changes.
    private static func look(_ pid: pid_t, _ target: ScreenElement?) async -> [String] {
        // Off the main thread: a busy app may take a while to answer.
        await Task.detached(priority: .userInitiated) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.2)
            guard let windows = AX.value(app, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
            let window = AX.element(app, kAXFocusedWindowAttribute), focus = AX.element(app, kAXFocusedUIElementAttribute)
            if let window { AXUIElementSetMessagingTimeout(window, 0.2) }
            if let focus { AXUIElementSetMessagingTimeout(focus, 0.2) }
            var marks = ["\(windows.count)", window.map { "\(CFHash($0))" } ?? "", window.flatMap { AX.string($0, kAXTitleAttribute) } ?? "",
                         window.flatMap(AX.frame).map { "\($0)" } ?? "", focus.map { "\(CFHash($0))" } ?? ""]
            // Only the length: what is in the field is nobody's business.
            marks.append(focus.flatMap { AX.value($0, kAXNumberOfCharactersAttribute) }.map { "\($0)" } ?? "")
            marks.append(focus.flatMap { AX.value($0, kAXSelectedTextRangeAttribute) }.map { "\($0)" } ?? "")
            // A small app, such as Calculator, answers only with the words it shows.
            if let window {
                var queue = [window], next = 0, texts: [String] = []
                while next < queue.count, queue.count <= 150 {
                    let item = queue[next]
                    next += 1
                    if AX.string(item, kAXRoleAttribute) == kAXStaticTextRole { texts.append(AX.string(item, kAXValueAttribute) ?? "") }
                    queue += AX.value(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
                }
                marks.append(queue.count <= 150 ? "\(texts.joined(separator: "|").hashValue)" : "")
            }
            if let element = target?.element {
                AXUIElementSetMessagingTimeout(element, 0.2)
                marks += [AX.value(element, kAXValueAttribute).map { "\($0)" } ?? "", AX.string(element, kAXTitleAttribute) ?? "",
                          AX.value(element, kAXExpandedAttribute).map { "\($0)" } ?? "", AX.frame(element).map { "\($0)" } ?? "gone"]
            }
            return marks
        }.value
    }
}
