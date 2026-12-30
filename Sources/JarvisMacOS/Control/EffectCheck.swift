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

    /// True as soon as something is different. An app that does not answer proves nothing.
    func changed(within limit: Duration = .milliseconds(600)) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
            if Self.differs(before, await Self.look(pid, target)) { return true }
            guard ContinuousClock.now < deadline else { return false }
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
            if let element = target?.element {
                AXUIElementSetMessagingTimeout(element, 0.2)
                marks += [AX.value(element, kAXValueAttribute).map { "\($0)" } ?? "", AX.string(element, kAXTitleAttribute) ?? "",
                          AX.value(element, kAXExpandedAttribute).map { "\($0)" } ?? "", AX.frame(element).map { "\($0)" } ?? "gone"]
            }
            return marks
        }.value
    }
}
