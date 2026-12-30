import AppKit

/// Asks before anything that loses work, sends something or costs money.
/// No answer means no. Clicks, Return/Escape and "Jarvis, yes" all work.
@MainActor
final class ActionConfirmation {
    static let shared = ActionConfirmation()
    /// Tests answer here instead of showing a panel.
    var override: ((String) -> Bool)?
    private var panel: NSPanel?
    private var surface: DesktopPanelSurface?
    private var pending: CheckedContinuation<Bool, Never>?
    /// A late click or timeout from an older question must not answer this one.
    private var current = UUID()
    private var timeout: Task<Void, Never>?
    private var keys: Any?
    static let seconds = 20.0

    var isWaiting: Bool { pending != nil }

    func ask(_ title: String, detail: String = "", action: String) async -> Bool {
        if let override { return override(title) }
        guard !Task.isCancelled else { return false }
        finish(false)
        let id = UUID()
        current = id
        show(["id": id.uuidString, "title": title, "text": detail, "action": action, "duration": Self.seconds * 1000])
        let approved = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending = continuation
                timeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(Self.seconds))
                    if !Task.isCancelled { self?.finish(false, for: id) }
                }
                if Task.isCancelled { finish(false, for: id) }
            }
        } onCancel: {
            Task { @MainActor in self.finish(false, for: id) }
        }
        return approved && !Task.isCancelled
    }

    /// Takes a spoken or typed answer. `named` is false for open-microphone
    /// speech without "Jarvis", where only a refusal counts.
    func answer(_ raw: String, named: Bool = true) -> Bool {
        guard isWaiting, let reply = Self.reply(raw), named || !reply else { return false }
        finish(reply)
        return true
    }

    static func reply(_ raw: String) -> Bool? {
        let words = raw.lowercased().split { !$0.isLetter && $0 != "'" && $0 != "’" }.map(String.init)
            .filter { !["hey", "jarvis", "ok", "okay", "please"].contains($0) }.joined(separator: " ")
        if ["yes", "yeah", "yep", "confirm", "do it", "yes do it", "go ahead", "yes go ahead", "approve", "yes confirm"].contains(words) { return true }
        if ["no", "nope", "cancel", "stop", "don't", "don’t", "do not", "no don't", "no cancel", "cancel that", "never mind", "nevermind"].contains(words) { return false }
        return nil
    }

    private func finish(_ approved: Bool, for id: UUID? = nil) {
        guard id == nil || id == current else { return }
        timeout?.cancel(); timeout = nil
        if let keys { NSEvent.removeMonitor(keys) }
        keys = nil
        panel?.orderOut(nil)
        let waiting = pending
        pending = nil
        waiting?.resume(returning: approved)
    }

    private func show(_ values: [String: Any]) {
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 130),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            let surface = DesktopPanelSurface(frame: .zero)
            window.isFloatingPanel = true
            window.level = .statusBar + 2
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .stationary]
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            window.hidesOnDeactivate = false
            window.becomesKeyOnlyIfNeeded = true
            window.contentView = surface
            surface.onResize = { [weak self] height in
                guard let window = self?.panel, window.isVisible else { return }
                window.setContentSize(NSSize(width: 380, height: min(320, max(100, height))))
                self?.position()
            }
            surface.onAction = { [weak self] action in
                let parts = action.split(separator: ":").map(String.init)
                if parts.count == 2, let id = UUID(uuidString: parts[1]) { self?.finish(parts[0] == "approve", for: id) }
                return nil
            }
            self.surface = surface
            panel = window
        }
        surface?.present("confirm", state: values)
        position()
        panel?.orderFrontRegardless()
        // Escape works from any app. Return does not, because it may belong to that app.
        let id = current
        keys = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { Task { @MainActor in self?.finish(false, for: id) } }
        }
        NSSound(named: "Tink")?.play()
    }

    private func position() {
        guard let panel, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let area = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.maxY - panel.frame.height - 24))
    }
}
