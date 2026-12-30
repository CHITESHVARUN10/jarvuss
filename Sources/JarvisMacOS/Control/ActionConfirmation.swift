import AppKit
import Carbon.HIToolbox

/// Asks before anything that loses work, sends something or costs money.
/// No answer means no. Tab, Escape, clicks and "Jarvis, yes" all work.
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
    /// Tab and Escape belong to the question while it is open; the app in front never sees them.
    private var hotKeys: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private var shown: ContinuousClock.Instant?
    /// For the log.
    private var answeredBy = ""
    static let signature = OSType(0x4A565359)
    static let seconds = 20.0

    var isWaiting: Bool { pending != nil }

    func ask(_ title: String, detail: String = "", action: String) async -> Bool {
        if let override { return override(title) }
        guard !Task.isCancelled else { return false }
        finish(false)
        answeredBy = "timeout or cancel"
        let id = UUID()
        current = id
        show(["id": id.uuidString, "title": title, "text": detail, "action": action, "duration": Self.seconds * 1000])
        // The page says when it is drawn, but may stay silent while the display is busy.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            if let self, current == id, isWaiting, shown == nil, panel?.isVisible == true { shown = .now }
        }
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
        AppState.shared?.appendLog("[Confirm] \(title.replacingOccurrences(of: "‘[^’]*’", with: "‘…’", options: .regularExpression)) \(approved ? "allowed" : "not allowed") by \(answeredBy)")
        return approved && !Task.isCancelled
    }

    /// Takes a spoken or typed answer. `named` is false for open-microphone
    /// speech without "Jarvis", where only a refusal counts.
    func answer(_ raw: String, named: Bool = true) -> Bool {
        guard isWaiting, let reply = Self.reply(raw), !reply || (named && shown != nil) else { return false }
        answeredBy = "voice"
        finish(reply)
        return true
    }

    static func reply(_ raw: String) -> Bool? {
        let words = raw.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }.map(String.init)
            .filter { !["hey", "jarvis", "ok", "okay", "please"].contains($0) }.joined(separator: " ")
        if ["yes", "yeah", "yep", "confirm", "do it", "yes do it", "go ahead", "yes go ahead", "approve", "yes confirm"].contains(words) { return true }
        if ["no", "nope", "cancel", "stop", "don't", "don’t", "do not", "no don't", "no cancel", "cancel that", "never mind", "nevermind"].contains(words) { return false }
        return nil
    }

    private func finish(_ approved: Bool, for id: UUID? = nil) {
        guard id == nil || id == current else { return }
        shown = nil
        timeout?.cancel(); timeout = nil
        hotKeys.forEach { UnregisterEventHotKey($0) }
        hotKeys = []
        if let handler { RemoveEventHandler(handler) }
        handler = nil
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
                guard let self, parts.count == 2, UUID(uuidString: parts[1]) == current, isWaiting else { return nil }
                if parts[0] == "shown" { shown = .now; return nil }
                guard parts[0] == "close" || (parts[0] == "approve" && shown != nil) else { return nil }
                answeredBy = "mouse"
                finish(parts[0] == "approve")
                return nil
            }
            self.surface = surface
            panel = window
        }
        surface?.present("confirm", state: values)
        position()
        panel?.orderFrontRegardless()
        listenForKeys()
        NSSound(named: "Tink")?.play()
    }

    private func listenForKeys() {
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        // The dispatcher asks the newest handler first, ahead of the dictation shortcuts.
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ in
            var key = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            // Other shortcuts go on to their own handler.
            guard key.signature == ActionConfirmation.signature else { return OSStatus(eventNotHandledErr) }
            let accepts = key.id == 1
            MainActor.assumeIsolated { ActionConfirmation.shared.keyPressed(accepts: accepts) }
            return noErr
        }, 1, &pressed, nil, &handler)
        for (id, code) in [(1, kVK_Tab), (2, kVK_Escape)] {
            var key: EventHotKeyRef?
            if RegisterEventHotKey(UInt32(code), 0, EventHotKeyID(signature: Self.signature, id: UInt32(id)), GetEventDispatcherTarget(), 0, &key) == noErr, let key { hotKeys.append(key) }
        }
    }

    /// A Tab typed just as the question appears was meant for something else.
    func keyPressed(accepts: Bool) {
        guard isWaiting else { return }
        if accepts { guard let shown, ContinuousClock.now - shown > .milliseconds(500) else { return } }
        answeredBy = accepts ? "Tab" : "Escape"
        finish(accepts)
    }

    private func position() {
        guard let panel, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let area = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.maxY - panel.frame.height - 24))
    }
}
