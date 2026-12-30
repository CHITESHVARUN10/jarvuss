import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Clicks named controls in the app in front, with Jarvis's own cursor.
/// Everything here runs on this Mac without a model.
@MainActor
final class LiveControl: ObservableObject {
    static let shared = LiveControl()
    private static let key = "jarvis.liveControl.enabled"
    @Published var isEnabled = UserDefaults.standard.bool(forKey: key) {
        didSet { session += 1; UserDefaults.standard.set(isEnabled, forKey: Self.key); if !isEnabled { JarvisCursor.shared.stop() } }
    }
    /// Assistant mode brings the cursor with it.
    var isActive: Bool { isEnabled || LiveAgent.shared.isEnabled }
    /// Turning the mode off ends whatever is running.
    private var session = 0
    private static let interrupted = ControllerResult(message: "Stopped, because you took over.", success: false)

    func setEnabled(_ enabled: Bool) -> ControllerResult {
        if enabled, !AXIsProcessTrusted() { return .needsAccessibility }
        isEnabled = enabled
        return ControllerResult(message: enabled ? "Live control is on. Try “click”, then the name of a button." : "Live control is off.",
                                success: true, verification: .verified)
    }

    func click(_ spoken: String, noun: String, in app: NSRunningApplication? = nil) async -> ControllerResult {
        await withTarget(spoken, noun: noun, app: app) { app, item, activity in
            await self.press(item, in: app, activity: activity)
        }
    }

    func point(_ spoken: String, noun: String, in app: NSRunningApplication? = nil) async -> ControllerResult {
        await withTarget(spoken, noun: noun, app: app) { _, item, activity in
            let arrived = await JarvisCursor.shared.glide(to: CGPoint(x: item.frame.midX, y: item.frame.midY), activity: activity)
            guard arrived else { return Self.interrupted }
            JarvisCursor.shared.highlight([item.frame], seconds: 4)
            if let front = app ?? FrontApp.shared.target { ScreenMemory.shared.remember(item, in: front, request: "\(spoken) \(noun)", pointed: true) }
            return ControllerResult(message: "‘\(item.label.prefix(60))’ is here.", success: true, verification: .verified)
        }
    }

    /// "Click that": whatever the person's own pointer is resting on.
    func clickPointer() async -> ControllerResult {
        guard isActive else { return Self.disabled }
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        let activity = UserActivity()
        let mouse = NSEvent.mouseLocation
        let height = NSScreen.screens.first?.frame.height ?? 0
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 1)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(mouse.x), Float(height - mouse.y), &hit) == .success, let hit,
              let target = ScreenReader.pressable(hit), let frame = AX.frame(target) else {
            return ControllerResult(message: "I can’t find a button under your pointer. Point at it, or say its name.", success: false)
        }
        var pid: pid_t = 0
        AXUIElementGetPid(target, &pid)
        guard pid != ProcessInfo.processInfo.processIdentifier, let app = NSRunningApplication(processIdentifier: pid) else {
            return ControllerResult(message: "Point at a button in another app first.", success: false)
        }
        let label = ScreenReader.name(target).isEmpty ? ScreenReader.name(hit) : ScreenReader.name(target)
        return await press(ScreenElement(element: target, label: label, role: AX.string(target, kAXRoleAttribute) ?? "", frame: frame), in: app, activity: activity)
    }

    // MARK: - Steps

    private static let disabled = ControllerResult(
        message: "Live control is off. Say “turn on Live control”, or turn it on in Settings.", success: false)

    private func withTarget(_ spoken: String, noun: String, app chosen: NSRunningApplication?,
                            _ body: (NSRunningApplication, ScreenElement, UserActivity) async -> ControllerResult) async -> ControllerResult {
        guard isActive else { return Self.disabled }
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = chosen ?? FrontApp.shared.target else { return ControllerResult(message: "Open the app you want me to use first.", success: false) }
        let activity = UserActivity(), started = session
        if let known = ScreenMemory.shared.recall(spoken, noun: noun, in: app) { return await body(app, known, UserActivity()) }
        var matches = ScreenReader.match(spoken, noun: noun, in: await ScreenReader.elements(pid: app.processIdentifier))
        if matches.isEmpty {
            // A page that was only just woken needs time to appear.
            for _ in 0..<(AX.wake(app.processIdentifier) ? 8 : 1) where matches.isEmpty {
                guard !Task.isCancelled, !activity.happened, session == started else { return Self.interrupted }
                try? await Task.sleep(for: .milliseconds(400))
                matches = ScreenReader.match(spoken, noun: noun, in: await ScreenReader.elements(pid: app.processIdentifier))
            }
        }
        guard !Task.isCancelled, !activity.happened, session == started else { return Self.interrupted }
        let name = app.localizedName ?? "this app"
        guard let item = matches.first else {
            return ControllerResult(message: "I can’t find ‘\(spoken)’ in \(name).", success: false)
        }
        guard matches.count == 1 else {
            JarvisCursor.shared.highlight(matches.map(\.frame), seconds: 6)
            return ControllerResult(message: "\(name) has \(matches.count) controls named ‘\(item.label.prefix(60))’. Point at the one you want and say “click that”.", success: false)
        }
        ScreenMemory.shared.begin()
        ScreenMemory.shared.remember(item, in: app, request: "\(spoken) \(noun)")
        return await body(app, item, UserActivity())
    }

    /// Clicks an element found earlier, after checking it is still the same one.
    func press(_ item: ScreenElement, in app: NSRunningApplication, activity first: UserActivity = UserActivity()) async -> ControllerResult {
        guard isActive else { return Self.disabled }
        let cursor = JarvisCursor.shared, started = session
        let label = String(item.label.prefix(60))
        var activity = first, asked = false
        // The label may sit inside the control that really receives the click.
        guard let target = ScreenReader.pressable(item.element) else {
            return ControllerResult(message: "‘\(label)’ can’t be clicked this way yet.", success: false)
        }
        let identity = ScreenReader.identity(target), inner = ScreenReader.name(item.element)
        guard await cursor.glide(to: CGPoint(x: item.frame.midX, y: item.frame.midY), activity: activity) else { return Self.interrupted }
        defer { cursor.fade() }
        // An unlabelled control gives no way to know what it does.
        if label.isEmpty || identity.isRisky || coreIsRiskyControl(label: item.label) {
            cursor.highlight([item.frame], seconds: ActionConfirmation.seconds)
            let shown = identity.name.isEmpty ? label : String(identity.name.prefix(60))
            guard await ActionConfirmation.shared.ask(shown.isEmpty ? "Click this unnamed button?" : "Click ‘\(shown)’?",
                                                      detail: "In \(app.localizedName ?? "this app")", action: "Click") else {
                return ControllerResult(message: "Didn’t click\(label.isEmpty ? "" : " ‘\(label)’").", success: false)
            }
            // Answering the question used the mouse, so watching starts again.
            activity = UserActivity()
            asked = true
        }
        // The screen may have changed while the cursor moved or the question was open.
        guard let now = AX.frame(item.element), now.distance(to: item.frame) < 6,
              ScreenReader.identity(target) == identity, ScreenReader.name(item.element) == inner else {
            return ControllerResult(message: "‘\(label)’ changed, so I didn’t click. Try again.", success: false)
        }
        cursor.press()
        let before = await signature(app, target)
        guard !activity.happened, !Task.isCancelled, session == started, !app.isTerminated else { return Self.interrupted }
        let error: AXError, state = UndoJournal.switchState(target)
        if ScreenReader.isField(identity.role) {
            app.activate()
            error = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        } else {
            error = AXUIElementPerformAction(target, kAXPressAction as CFString)
        }
        // A timeout is normal when the click opens a dialog, so it is not retried.
        guard error == .success || error == .cannotComplete else {
            return ControllerResult(message: "\(app.localizedName ?? "The app") didn’t accept the click on ‘\(label)’.", success: false)
        }
        if state != nil { UndoJournal.shared.pressed(target, label: label, before: state) }
        else if asked { UndoJournal.shared.cannotUndo(label.isEmpty ? "that click" : "clicking ‘\(label)’") }
        let deadline = ContinuousClock.now + .milliseconds(700)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
            if await signature(app, target) != before {
                return ControllerResult(message: "Clicked ‘\(label)’.", success: true, verification: .verified)
            }
        }
        return ControllerResult(message: "Clicked ‘\(label)’, but nothing visibly changed.", success: true)
    }

    /// A cheap fingerprint of what a click normally changes.
    private func signature(_ app: NSRunningApplication, _ target: AXUIElement) async -> [String] {
        let pid = app.processIdentifier, item = ScreenElement(element: target, label: "", role: "", frame: .zero)
        // Off the main thread: a busy app may take a while to answer.
        return await Task.detached {
            let element = AXUIElementCreateApplication(pid), target = item.element
            AXUIElementSetMessagingTimeout(element, 0.2)
            AXUIElementSetMessagingTimeout(target, 0.2)
            let window = AX.element(element, kAXFocusedWindowAttribute)
            if let window { AXUIElementSetMessagingTimeout(window, 0.2) }
            let focus = AX.element(element, kAXFocusedUIElementAttribute)
            return [window.flatMap { AX.string($0, kAXTitleAttribute) } ?? "", window.map { "\(CFHash($0))" } ?? "", focus.map { "\(CFHash($0))" } ?? "",
                    String((AX.value(element, kAXWindowsAttribute) as? [AXUIElement])?.count ?? 0),
                    AX.value(target, kAXValueAttribute).map { "\($0)" } ?? "", AX.string(target, kAXTitleAttribute) ?? "",
                    AX.frame(target).map { "\($0)" } ?? "gone"]
        }.value
    }
}
