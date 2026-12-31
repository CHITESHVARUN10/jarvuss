import AppKit
import ApplicationServices

/// Holds a window or an item with Jarvis's own cursor and moves it. The user's
/// pointer stays where it is, and everything stops when they step in.
@MainActor
enum Dragger {
    private static let stopped = ControllerResult(message: "Stopped, because you took over.", success: false)
    private static func failed(_ message: String) -> ControllerResult { ControllerResult(message: message, success: false) }

    // MARK: - Windows

    static func window(_ name: String, to place: String, little: Bool) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = name.isEmpty ? FrontApp.shared.target : FrontApp.running(named: name) else { return failed(name.isEmpty ? "No app window is open." : "\(name) isn’t open.") }
        let label = app.localizedName ?? "The app", element = AXUIElementCreateApplication(app.processIdentifier), mouse = NSEvent.mouseLocation
        AXUIElementSetMessagingTimeout(element, 0.5)
        if !app.isActive {
            app.activate()
            for _ in 0..<30 where !app.isActive { try? await Task.sleep(for: .milliseconds(20)) }
        }
        guard let window = AX.element(element, kAXFocusedWindowAttribute) ?? AX.element(element, kAXMainWindowAttribute), let start = AX.frame(window) else { return failed("\(label) has no open window.") }
        AXUIElementSetMessagingTimeout(window, 0.3)
        guard AX.bool(window, "AXFullScreen") != true else { return failed("\(label) is in full screen. Say “exit full screen” first.") }
        guard let screen = WindowController.screen(for: start) else { return failed("I couldn’t read the \(label) window.") }
        let area = WindowController.flipped(screen.visibleFrame), pointer = CGPoint(x: mouse.x, y: (NSScreen.screens.first?.frame.height ?? 0) - mouse.y)
        var stops: [CGPoint]
        if place == "next" {
            guard NSScreen.screens.count > 1 else { return failed("Only one display is connected.") }
            let home = NSScreen.screens[((NSScreen.screens.firstIndex(of: screen) ?? 0) + 1) % NSScreen.screens.count]
            stops = [WindowController.layout(.nextDisplay, window: start, from: area, to: WindowController.flipped(home.visibleFrame)).origin]
        } else { stops = Self.stops(place, window: start, area: area, little: little, pointer: pointer) }
        if place == "around" { stops.append(start.origin) }
        // Like letting go at the edge of the screen: the window takes that half or corner.
        let snap: DesktopOp? = little ? nil : DesktopOp(rawValue: "window.\(place.replacingOccurrences(of: " ", with: "_"))").flatMap { [.left, .right, .top, .bottom, .topLeft, .topRight, .bottomLeft, .bottomRight].contains($0) ? $0 : nil }
        guard snap != nil || stops.contains(where: { hypot($0.x - start.minX, $0.y - start.minY) > 4 }) else { return ControllerResult(message: "\(label) is already there.", success: true, verification: .verified) }

        let activity = UserActivity(), cursor = JarvisCursor.shared
        // The free part of the title bar, beside the window's own buttons.
        let grip = CGSize(width: start.width / 2, height: 12)
        guard await cursor.glide(to: CGPoint(x: start.minX + grip.width, y: start.minY + grip.height), activity: activity) else { return stopped }
        cursor.press()
        cursor.hold(true)
        defer { cursor.hold(false); cursor.fade() }
        UndoJournal.shared.record("moving \(label)") {
            AX.set(window, size: start.size); AX.set(window, position: start.origin)
            return await UndoJournal.wait { AX.frame(window).map { $0.distance(to: start) <= 12 } ?? false }
        }
        var from = start.origin
        for stop in stops {
            let finished = await follow(from: from, to: stop, activity) { point in
                AX.set(window, position: point)
                cursor.carry(to: CGPoint(x: point.x + grip.width, y: point.y + grip.height))
            }
            guard finished else { return stopped }
            from = stop
        }
        if let snap { return await WindowController.perform(snap, app: name) }
        // Check immediately first, then settle with adaptive backoff instead of a fixed 60 ms wait.
        _ = await CursorSettler.waitUntil(
            deadline: .milliseconds(480),
            interrupted: { activity.happened },
            initialPoll: .milliseconds(10),
            maxPoll: .milliseconds(45)
        ) {
            guard let now = AX.frame(window) else { return true }
            if hypot(now.minX - from.x, now.minY - from.y) <= 2 { return true }
            AX.set(window, position: from)
            return false
        }
        if activity.happened || Task.isCancelled { return stopped }
        guard let end = AX.frame(window) else { return .unchecked("Moved \(label).") }
        if place != "around", end.origin == start.origin { return failed("\(label) doesn’t allow its window to be moved.") }
        let arrived = hypot(end.minX - from.x, end.minY - from.y) <= 12
        return ControllerResult(message: arrived ? "Moved \(label)." : "Moved \(label), but not all the way.", success: true, verification: .verified)
    }

    /// Where the window's top left corner goes. The size never changes.
    static func stops(_ place: String, window: CGRect, area: CGRect, little: Bool, pointer: CGPoint = .zero) -> [CGPoint] {
        // A window larger than the screen keeps its title bar in reach.
        let right = max(area.minX, area.maxX - window.width), bottom = max(area.minY, area.maxY - window.height)
        func inside(_ point: CGPoint) -> CGPoint { CGPoint(x: min(max(point.x, area.minX), right), y: min(max(point.y, area.minY), bottom)) }
        var end = window.origin
        if place == "around" {
            return [CGPoint(x: area.minX, y: area.minY), CGPoint(x: right, y: area.minY), CGPoint(x: right, y: bottom), CGPoint(x: area.minX, y: bottom)]
        }
        if place == "here" { return [inside(CGPoint(x: pointer.x - window.width / 2, y: pointer.y - 12))] }
        if place == "center" { return [inside(CGPoint(x: area.midX - window.width / 2, y: area.midY - window.height / 2))] }
        let step = little ? CGSize(width: area.width * 0.12, height: area.height * 0.12) : CGSize(width: CGFloat.infinity, height: .infinity)
        for word in place.split(separator: " ") {
            switch word {
            case "left": end.x -= step.width
            case "right": end.x += step.width
            case "top": end.y -= step.height
            case "bottom": end.y += step.height
            default: break
            }
        }
        return [inside(end)]
    }

    /// Smooth, brisk drag motion. False when the user stepped in.
    private static func follow(from: CGPoint, to: CGPoint, _ activity: UserActivity, _ move: (CGPoint) -> Void) async -> Bool {
        let length = CursorMotion.dragDuration(distance: hypot(to.x - from.x, to.y - from.y), brisk: false), start = ContinuousClock.now
        guard length > 0 else { move(to); return true }
        while true {
            guard !activity.happened, !Task.isCancelled else { return false }
            let time = min(1, (ContinuousClock.now - start) / .seconds(length)), eased = time * time * (3 - 2 * time)
            move(CGPoint(x: (from.x + (to.x - from.x) * eased).rounded(), y: (from.y + (to.y - from.y) * eased).rounded()))
            if time >= 1 { return true }
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    // MARK: - Things inside a window

    static func item(_ name: String, to place: String) async -> ControllerResult {
        guard LiveControl.shared.isActive else { return failed("Live control is off. Say “turn on Live control”, or turn it on in Settings.") }
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = await FrontApp.shared.activateTarget(), !DesktopController.isTerminal(app) else { return failed("Open the app you want me to use first.") }
        let side = place.lowercased().replacingOccurrences(of: #"^(?:the )?(left|right|top|bottom)[ -]?(?:hand)?[ -]?(?:side|corner|edge)?(?: of (?:the |my )?screen)?$"#, with: "$1", options: .regularExpression)
        // "Drag the calculator to the right" is its window.
        if ["left", "right", "top", "bottom", "center"].contains(side), let named = FrontApp.running(named: name.replacingOccurrences(of: #"(?i)^(the|my) | (app|window)$"#, with: "", options: .regularExpression)) {
            return await window(named.localizedName ?? name, to: side, little: false)
        }
        let place = side, activity = UserActivity()
        let elements = await ScreenReader.elements(pid: app.processIdentifier)
        guard FrontApp.shared.hasKeys(app), !activity.happened, !Task.isCancelled else { return stopped }
        func find(_ spoken: String) -> [ScreenElement] {
            let bare = spoken.replacingOccurrences(of: #"(?i) (button|card|item|column|list|slider|folder|file|row)$"#, with: "", options: .regularExpression)
            let found = ScreenReader.match(spoken, noun: "", in: elements)
            return found.isEmpty ? ScreenReader.match(bare, noun: "", in: elements) : found
        }
        let from = find(name)
        guard let item = from.first, from.count == 1 else { return failed(from.isEmpty ? "I can’t find ‘\(name)’ to drag." : "I can’t find one ‘\(name)’. There are \(from.count).") }
        let start = CGPoint(x: item.frame.midX, y: item.frame.midY), ways = ["left": CGSize(width: -160, height: 0), "right": CGSize(width: 160, height: 0), "top": CGSize(width: 0, height: -160), "up": CGSize(width: 0, height: -160), "bottom": CGSize(width: 0, height: 160), "down": CGSize(width: 0, height: 160)]
        let end: CGPoint, label: String
        if let way = ways[place.lowercased()] {
            end = CGPoint(x: start.x + way.width, y: start.y + way.height)
            label = await ScreenReader.hit(AXUIElementCreateApplication(app.processIdentifier), at: end).map(ScreenReader.name) ?? ""
        }
        else {
            let found = find(place)
            guard let goal = found.first, found.count == 1 else { return failed("I can’t find \(found.isEmpty ? "" : "one ")‘\(place)’ to drag it to.") }
            (end, label) = (CGPoint(x: goal.frame.midX, y: goal.frame.midY), goal.label)
        }
        return await drag(app, from: start, to: end, activity: activity, names: (item.label, label))
    }

    /// Dropping something on the Trash deletes it.
    nonisolated static func risky(_ goal: String) -> Bool { coreIsRiskyControl(label: goal) || goal.range(of: #"(?i)\b(trash|bin|delete|send|share|publish)\b"#, options: .regularExpression) != nil }

    struct Hit: Equatable {
        let element: AXUIElement, name: String
    }

    /// Draws in the app itself: the button goes down at the start of each line and up at its end.
    static func stroke(_ app: NSRunningApplication, _ lines: [[CGPoint]], activity: UserActivity) async -> ControllerResult {
        let root = AXUIElementCreateApplication(app.processIdentifier), cursor = JarvisCursor.shared
        AXUIElementSetMessagingTimeout(root, 0.4)
        guard let frame = (AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)).flatMap(AX.frame), lines.allSatisfy({ $0.allSatisfy(frame.contains) }) else { return failed("That line leaves the window.") }
        // A line that starts or ends on a button would press it.
        for point in lines.flatMap({ [$0.first, $0.last].compactMap { $0 } }) {
            if let hit = await ScreenReader.hit(root, at: point), risky(ScreenReader.name(hit)) { return failed("That line touches ‘\(ScreenReader.name(hit).prefix(40))’.") }
        }
        guard let mouse = PageScroller.Mouse(app, in: frame), let first = lines.first?.first, await cursor.glide(to: first, activity: activity, isBrisk: true) else { return stopped }
        defer { cursor.hold(false); cursor.fade() }
        cursor.hold(true)
        for line in lines {
            guard let start = line.first, let end = line.last, FrontApp.shared.hasKeys(app), !activity.happened, !Task.isCancelled else { return stopped }
            _ = mouse.send(.mouseMoved, start)
            cursor.carry(to: start)
            guard mouse.send(.leftMouseDown, start) else { return failed("I couldn’t draw there.") }
            var at = start, held = true
            defer { if held { _ = mouse.send(.leftMouseUp, at) } }
            for next in line.dropFirst() {
                let steps = max(2, Int(hypot(next.x - at.x, next.y - at.y) / 24)), from = at
                for step in 1...steps {
                    guard !activity.happened, !Task.isCancelled else { return stopped }
                    let share = CGFloat(step) / CGFloat(steps)
                    at = CGPoint(x: from.x + (next.x - from.x) * share, y: from.y + (next.y - from.y) * share)
                    _ = mouse.send(.leftMouseDragged, at)
                    cursor.carry(to: at)
                    try? await Task.sleep(for: .milliseconds(4))
                }
            }
            held = false
            _ = mouse.send(.leftMouseUp, end)
            if lines.count > 1 { try? await Task.sleep(for: .milliseconds(6)) }
        }
        let count = lines.count
        UndoJournal.shared.record("drawing") {
            for _ in 0..<count { guard await UndoJournal.press("cmd+z", in: app) else { return false } }
            return true
        }
        return .unchecked("Drew it.")
    }

    static func drag(_ app: NSRunningApplication, from: CGPoint, to: CGPoint, activity: UserActivity,
                     names: (item: String, goal: String)? = nil) async -> ControllerResult {
        let root = AXUIElementCreateApplication(app.processIdentifier), cursor = JarvisCursor.shared
        AXUIElementSetMessagingTimeout(root, 0.4)
        guard let frame = (AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)).flatMap(AX.frame), frame.contains(from), frame.contains(to) else {
            return failed("I can only drag things inside one window.")
        }
        func hit(_ point: CGPoint) async -> Hit? {
            guard let item = await ScreenReader.hit(root, at: point) else { return nil }
            AXUIElementSetMessagingTimeout(item, 0.2)
            return Hit(element: item, name: ScreenReader.name(item))
        }
        var activity = activity
        guard let source = await hit(from), let goal = await hit(to), !DesktopController.isTerminal(app),
              FrontApp.shared.hasKeys(app), !activity.happened, !Task.isCancelled else { return stopped }
        // An unnamed button could be a Trash.
        let unclear = goal.name.isEmpty && AX.string(goal.element, kAXRoleAttribute) == "AXButton"
        if let names, risky(names.goal) || risky(goal.name) || unclear {
            let shown = goal.name.isEmpty ? names.goal : goal.name
            let destination = shown.isEmpty ? "this unnamed target" : "‘\(shown.prefix(40))’"
            guard await ActionConfirmation.shared.ask("Drag ‘\(names.item.prefix(40))’ to \(destination)?", detail: "In \(app.localizedName ?? "this app")", action: "Drag") else { return failed("Didn’t drag it.") }
            activity = UserActivity()
        }
        let preCheck = Task { await EffectCheck(app, source.element) }
        defer { preCheck.cancel() }
        guard await cursor.glide(to: from, activity: activity) else { return stopped }
        defer { cursor.hold(false); cursor.fade() }
        let check = await preCheck.value
        guard await hit(from) == source, await hit(to) == goal, FrontApp.shared.hasKeys(app), !activity.happened, !Task.isCancelled,
              let mouse = PageScroller.Mouse(app, in: frame) else { return stopped }
        cursor.press()
        cursor.hold(true)
        guard mouse.send(.leftMouseDown, from) else { return failed("I couldn’t hold it.") }
        // The button is always released, even when the request was cancelled.
        var held = true
        defer { if held { _ = mouse.send(.leftMouseUp, from) } }
        // Wait for the app to acknowledge drag lift or a brief 20 ms deadline instead of a fixed 160 ms sleep.
        _ = await CursorSettler.waitUntil(deadline: .milliseconds(20), interrupted: { activity.happened }) {
            await check.hasChangedNow()
        }
        let finished = await follow(from: from, to: to, activity) { point in
            _ = mouse.send(.leftMouseDragged, point)
            cursor.carry(to: point)
        }
        guard finished else { return stopped }
        // Wait for a list drop gap event with a 30 ms cap instead of a fixed 180 ms sleep.
        _ = await CursorSettler.waitUntil(deadline: .milliseconds(30), interrupted: { activity.happened }) {
            await check.hasChangedNow()
        }
        // A sorted list or the item itself may lie there now. Something that deletes or sends may not.
        let end = await hit(to)?.name ?? ""
        guard end == goal.name || end == source.name || !risky(end), FrontApp.shared.hasKeys(app), !activity.happened, !Task.isCancelled,
              mouse.send(.leftMouseUp, to) else { return stopped }
        held = false
        UndoJournal.shared.cannotUndo("dragging")
        return await check.changed(within: .milliseconds(900)) ? ControllerResult(message: "Dragged it.", success: true, verification: .verified) : .unchecked("Dragged it, but nothing visibly changed.")
    }
}
