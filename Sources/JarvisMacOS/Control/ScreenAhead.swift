import AppKit
import ApplicationServices

/// Reads the window in front while the user is still speaking, so a click or
/// the assistant has the list at once. Nothing leaves this Mac here.
@MainActor
final class ScreenAhead {
    static let shared = ScreenAhead()
    enum Kind { case controls, everything }
    private struct Reading {
        let kind: Kind, pid: pid_t, window: AXUIElement?, title: String
        let at = ContinuousClock.now, items: Task<[ScreenElement], Never>
    }
    private var reading: Reading?

    /// A click looks through everything on screen; the assistant gets the controls.
    nonisolated static func kind(for words: String) -> Kind {
        words.range(of: #"(?i)^(?:(?:please|now|and|then|okay|can you|could you|jarvis)[, ]+)*(?:click|tap|press|point|circle|where)\b"#, options: .regularExpression) != nil ? .everything : .controls
    }

    /// Called while words arrive. A long request gets a newer list.
    func hear(_ words: String) {
        // One look at a time: a busy page may need a second.
        if let reading, reading.at.duration(to: .now) < .seconds(1) { return }
        let kind = Self.kind(for: words)
        guard AXIsProcessTrusted(), let app = FrontApp.shared.target, !DesktopController.isTerminal(app) else { return reading = nil }
        let pid = app.processIdentifier
        if let reading, reading.pid == pid, reading.kind == kind, reading.at.duration(to: .now) < .seconds(3) { return }
        let (window, title) = Self.front(pid)
        AX.wake(pid)
        reading = Reading(kind: kind, pid: pid, window: window, title: title, items: Task {
            kind == .controls ? await ControlTools.controls(pid, limit: 600) : await ScreenReader.elements(pid: pid)
        })
    }

    /// A speculative pointer can borrow a pending read. It never consumes the
    /// list or makes the final command wait on its own work.
    func preview(_ pid: pid_t) async -> [ScreenElement]? {
        guard let last = reading, last.pid == pid else { return nil }
        let items = await last.items.value
        guard !Task.isCancelled, reading?.at == last.at,
              last.at.duration(to: .now) < .seconds(3) else { return nil }
        return items
    }

    /// The list, if it still belongs to what is in front. Each one is used once, unless it was only looked at.
    func take(_ kind: Kind, _ pid: pid_t, keeps: Bool = false) async -> [ScreenElement]? {
        guard let last = reading else { return nil }
        if !keeps { reading = nil }
        guard last.kind == kind, last.pid == pid, last.at.duration(to: .now) < .seconds(5) else { return nil }
        let (window, title) = Self.front(pid)
        guard title == last.title, window == last.window || window.flatMap({ now in last.window.map { CFEqual(now, $0) } }) == true else { return nil }
        let items = await last.items.value
        return items.isEmpty ? nil : items
    }

    /// Something was done, so the list may be old.
    func forget() { reading = nil }

    private static func front(_ pid: pid_t) -> (AXUIElement?, String) {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.2)
        let window = AX.element(root, kAXFocusedWindowAttribute)
        return (window, window.flatMap { AX.string($0, kAXTitleAttribute) } ?? "")
    }
}
