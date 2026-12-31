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
    /// A menu that a click just opened needs a moment to appear.
    private var pressed = ContinuousClock.now - .seconds(60)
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
        // The Dock is never the app in front.
        if spoken.lowercased().hasSuffix("dock"), let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
           let bar = (AX.value(AXUIElementCreateApplication(dock.processIdentifier), kAXChildrenAttribute) as? [AXUIElement])?.first, let frame = AX.frame(bar) {
            guard isActive else { return Self.disabled }
            guard await JarvisCursor.shared.glide(to: CGPoint(x: frame.midX, y: frame.midY), activity: UserActivity()) else { return Self.interrupted }
            JarvisCursor.shared.highlight([frame], seconds: 4)
            return ControllerResult(message: "The Dock is here.", success: true, verification: .verified)
        }
        return await withTarget(spoken, noun: noun, app: app) { _, item, activity in
            let arrived = await JarvisCursor.shared.glide(to: CGPoint(x: item.frame.midX, y: item.frame.midY), activity: activity)
            guard arrived else { return Self.interrupted }
            JarvisCursor.shared.highlight([item.frame], seconds: 4)
            if let front = app ?? FrontApp.shared.target { ScreenMemory.shared.remember(item, in: front, request: "\(spoken) \(noun)", pointed: true) }
            return ControllerResult(message: "‘\(item.label.prefix(60))’ is here.", success: true, verification: .verified)
        }
    }

    /// "Move the cursor to the top right", "a little up": Jarvis's own cursor, never the person's.
    func move(_ target: String, in place: String, by pixels: Int) async -> ControllerResult {
        let cursor = JarvisCursor.shared, height = NSScreen.screens.first?.frame.height ?? 0
        func flipped(_ frame: CGRect) -> CGRect { CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height) }
        let window = FrontApp.shared.target.flatMap { app -> CGRect? in
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.3)
            return (AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)).flatMap(AX.frame)
        }
        let screens = NSScreen.screens.map { flipped($0.frame) }
        func screen(_ point: CGPoint) -> CGRect? { screens.first { $0.contains(point) } }
        // The display it is on, or the one with the window in front.
        guard let area = cursor.placed.flatMap(screen) ?? window.flatMap({ screen(CGPoint(x: $0.midX, y: $0.midY)) }) ?? screens.first else { return Self.interrupted }
        let goal: CGPoint
        if pixels > 0 {
            goal = JarvisCursor.step(target, pixels, from: cursor.placed ?? CGPoint(x: area.midX, y: area.midY), in: area)
        } else {
            if place == "window", window == nil { return ControllerResult(message: "I can’t find a window in front.", success: false) }
            guard let point = JarvisCursor.point(target, in: place == "window" ? window?.intersection(area) ?? area : area) else { return ControllerResult(message: "I don’t know that place.", success: false) }
            goal = point
        }
        guard await cursor.glide(to: goal, activity: UserActivity()) else { return Self.interrupted }
        cursor.stay()
        return ControllerResult(message: pixels > 0 ? "Moved the cursor \(target)." : "The cursor is at the \(target). Say “click” to click there.", success: true, verification: .verified)
    }

    /// "Click that": what Jarvis's cursor was sent to, or whatever the person's own pointer rests on.
    func clickPointer() async -> ControllerResult {
        guard isActive else { return Self.disabled }
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        let activity = UserActivity()
        let mouse = NSEvent.mouseLocation, aim = JarvisCursor.shared.aim
        let height = NSScreen.screens.first?.frame.height ?? 0
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 1)
        guard let hit = await ScreenReader.hit(system, at: aim ?? CGPoint(x: mouse.x, y: height - mouse.y)),
              let target = ScreenReader.pressable(hit), let frame = AX.frame(target) else {
            return ControllerResult(message: "I can’t find a button under \(aim == nil ? "your pointer. Point at it" : "my cursor. Move it a little"), or say its name.", success: false)
        }
        var pid: pid_t = 0
        AXUIElementGetPid(target, &pid)
        guard pid != ProcessInfo.processInfo.processIdentifier, let app = NSRunningApplication(processIdentifier: pid) else {
            return ControllerResult(message: "Point at a button in another app first.", success: false)
        }
        let name = ScreenReader.name(target)
        let label = name.isEmpty ? ScreenReader.name(hit) : name
        let result = await press(ScreenElement(element: target, label: label, role: AX.string(target, kAXRoleAttribute) ?? "", frame: frame), in: app, activity: activity)
        if aim != nil, result.success { JarvisCursor.shared.stay() }
        return result
    }

    // MARK: - Steps

    private static let terminal = ControllerResult(message: "Jarvis does not control terminals.", success: false)
    private static let disabled = ControllerResult(
        message: "Live control is off. Say “turn on Live control”, or turn it on in Settings.", success: false)

    /// "The button in the top right" is a kind of control and a corner.
    nonisolated static func corner(_ spoken: String) -> (name: String, corner: String)? {
        guard let match = spoken.lowercased().firstMatch(of: #/^(?:the )?(.*?) ?(?:(?:that|which) is |there )?(?:in|at|on) (?:the |my )?(top|bottom|upper|lower)[ -]?(left|right)(?:[ -]hand)?(?: (?:side|corner|edge))?(?: of (?:the |my |this )?(?:screen|page|window|app|site|website))?$/#) else { return nil }
        let row = match.2 == "top" || match.2 == "upper" ? "top" : "bottom"
        return (String(match.1), "\(row) \(match.3)")
    }

    /// Controls of that name near the corner, or the ones that lie there when no name was given.
    nonisolated static func near(_ corner: String, of window: CGRect, _ name: String, in elements: [ScreenElement]) -> [ScreenElement] {
        let tip = CGPoint(x: corner.hasSuffix("left") ? window.minX : window.maxX, y: corner.hasPrefix("top") ? window.minY : window.maxY)
        func reach(_ item: ScreenElement) -> CGFloat { max(abs(item.frame.midX - tip.x) / max(1, window.width), abs(item.frame.midY - tip.y) / max(1, window.height)) }
        let pool = elements.filter { ScreenReader.interactive.contains($0.role) && $0.role != "AXMenuBarItem" && window.intersects($0.frame) }
        let bare = name.replacingOccurrences(of: #"^(?:(?:the|a|an|my|that|this) )+"#, with: "", options: .regularExpression)
        if !bare.isEmpty, bare.range(of: #"^(?:button|icon|control|thing|one|option|corner|small button|little button)$"#, options: .regularExpression) == nil {
            return ScreenReader.match(bare, noun: "", in: pool.filter { reach($0) < 0.5 })
        }
        return pool.filter { reach($0) < 0.16 }.sorted { reach($0) < reach($1) }
    }

    private func withTarget(_ spoken: String, noun: String, app chosen: NSRunningApplication?,
                            _ body: (NSRunningApplication, ScreenElement, UserActivity) async -> ControllerResult) async -> ControllerResult {
        guard isActive else { return Self.disabled }
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = chosen ?? FrontApp.shared.target else { return ControllerResult(message: "Open the app you want me to use first.", success: false) }
        guard !DesktopController.isTerminal(app) else { return Self.terminal }
        let activity = UserActivity(), started = session
        if let known = ScreenMemory.shared.recall(spoken, noun: noun, in: app) { return await body(app, known, activity) }
        let ahead = await ScreenAhead.shared.take(.everything, app.processIdentifier)
        let elements = if let ahead { ahead } else { await ScreenReader.elements(pid: app.processIdentifier) }
        if let (name, corner) = Self.corner(spoken + (noun.isEmpty ? "" : " " + noun)),
           let window = AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute).flatMap(AX.frame) {
            let found = Self.near(corner, of: window, name, in: elements)
            guard !Task.isCancelled, !activity.happened, session == started else { return Self.interrupted }
            if found.count == 1 { return await body(app, found[0], activity) }
            if found.count > 1 {
                PageEntries.show(found.prefix(9).map { ($0, $0.frame) }, numbered: true, small: true, in: app)
                return ControllerResult(message: "There are \(found.count) at the \(corner). Say “click 1” or another number.", success: false)
            }
        }
        var matches = ScreenReader.matchOnPage(spoken, noun: noun, in: elements)
        if matches.isEmpty {
            // A page that was only just woken needs time to appear.
            // Retry once quickly, retaining the old time budget for slow pages.
            let attempts = AX.wake(app.processIdentifier) ? 8 : pressed.duration(to: .now) < .seconds(4) ? 5 : 1
            for index in 0...attempts where matches.isEmpty {
                guard !Task.isCancelled, !activity.happened, session == started else { return Self.interrupted }
                try? await Task.sleep(for: .milliseconds(index == 0 ? 100 : index == 1 ? 300 : 400))
                matches = ScreenReader.matchOnPage(spoken, noun: noun, in: await ScreenReader.elements(pid: app.processIdentifier))
            }
        }
        guard !Task.isCancelled, !activity.happened, session == started else { return Self.interrupted }
        let name = app.localizedName ?? "this app"
        guard let item = matches.first else {
            return ControllerResult(message: "I can’t find ‘\(spoken)’ in \(name).", success: false)
        }
        // Of several with that name, the one in the menu that just opened is meant.
        if matches.count > 1 {
            let new = await JustOpened.shared.current(in: app), here = matches.filter { match in new.contains { CFEqual($0.element, match.element) || $0.frame == match.frame } }
            if here.count == 1 { matches = here }
        }
        guard matches.count == 1, let item = matches.first else {
            PageEntries.show(matches.map { ($0, $0.frame) }, numbered: true, small: true, in: app)
            return ControllerResult(message: "\(name) has \(matches.count) controls named ‘\(item.label.prefix(60))’. Say “click 1” or another number.", success: false)
        }
        ScreenMemory.shared.begin()
        ScreenMemory.shared.remember(item, in: app, request: "\(spoken) \(noun)")
        return await body(app, item, activity)
    }

    /// Clicks an element found earlier, after checking it is still the same one.
    func press(_ item: ScreenElement, in app: NSRunningApplication, activity first: UserActivity = UserActivity()) async -> ControllerResult {
        guard isActive else { return Self.disabled }
        guard !DesktopController.isTerminal(app) else { return Self.terminal }
        var pid: pid_t = 0
        guard AXUIElementGetPid(item.element, &pid) == .success,
              pid == app.processIdentifier || item.role == "AXMenuBarItem" else { return Self.interrupted }
        let cursor = JarvisCursor.shared, started = session
        let label = String(item.label.prefix(60))
        var activity = first, confirmed = false
        // The label may sit inside the control that really receives the click.
        let button = ScreenReader.pressable(item.element)
        let row = button == nil ? ScreenReader.row(item.element) : nil
        guard let target = row ?? button else {
            return ControllerResult(message: "‘\(label)’ can’t be clicked this way yet.", success: false)
        }
        // Snapshot the window fingerprint while the cursor travels instead of waiting after arrival.
        let preCheck = Task { await EffectCheck(app, target) }
        defer { preCheck.cancel() }
        let identity = ScreenReader.identity(target), inner = ScreenReader.name(item.element)
        async let seen = JustOpened.before(app)
        guard await cursor.glide(to: CGPoint(x: item.frame.midX, y: item.frame.midY), activity: activity) else { return Self.interrupted }
        defer { cursor.fade() }
        let before = await seen
        // An unlabelled control gives no way to know what it does.
        if label.isEmpty || identity.isRisky || coreIsRiskyControl(label: item.label) || coreIsRiskyControl(label: inner) {
            confirmed = true
            cursor.highlight([item.frame], seconds: ActionConfirmation.seconds)
            let shown = identity.name.isEmpty ? label : String(identity.name.prefix(60))
            guard await ActionConfirmation.shared.ask(shown.isEmpty ? "Click this unnamed button?" : "Click ‘\(shown)’?",
                                                      detail: "In \(app.localizedName ?? "this app")", action: "Click") else {
                return ControllerResult(message: "Didn’t click\(label.isEmpty ? "" : " ‘\(label)’").", success: false)
            }
            // Answering the question used the mouse, so watching starts again.
            activity = UserActivity()
        }
        let check = confirmed ? await EffectCheck(app, target) : await preCheck.value
        let state = UndoJournal.switchState(target)
        // The screen may have changed while the cursor moved or the question was open.
        guard let now = AX.frame(item.element), now.distance(to: item.frame) < 6,
              ScreenReader.identity(target) == identity, ScreenReader.name(item.element) == inner else {
            return ControllerResult(message: "‘\(label)’ changed, so I didn’t click. Try again.", success: false)
        }
        guard isActive, !activity.happened, !Task.isCancelled, session == started, !app.isTerminated else { return Self.interrupted }
        cursor.press()
        let error: AXError
        if ScreenReader.isField(identity.role) {
            app.activate()
            error = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        } else if row != nil {
            error = AXUIElementSetAttributeValue(target, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        } else {
            error = AXUIElementPerformAction(target, kAXPressAction as CFString)
        }
        // A timeout is normal when the click opens a dialog, so it is not retried.
        guard error == .success || error == .cannotComplete else {
            return ControllerResult(message: "\(app.localizedName ?? "The app") didn’t accept the click on ‘\(label)’.", success: false)
        }
        pressed = .now
        ScreenAhead.shared.forget()
        JustOpened.shared.watch(app, before: before)
        if state != nil { UndoJournal.shared.pressed(target, label: label, before: state) }
        else if confirmed { UndoJournal.shared.cannotUndo(label.isEmpty ? "that click" : "clicking ‘\(label)’") }
        return await check.changed(within: .milliseconds(700)) ? ControllerResult(message: "Clicked ‘\(label)’.", success: true, verification: .verified)
            : .unchecked("Clicked ‘\(label)’, but nothing visibly changed.")
    }
}
