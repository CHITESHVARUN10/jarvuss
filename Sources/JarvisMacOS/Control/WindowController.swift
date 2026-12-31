import AppKit
import ApplicationServices
import os

/// Moves and resizes other apps' windows through Accessibility.
@MainActor
enum WindowController {
    static func perform(_ op: DesktopOp, app name: String) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        let app: NSRunningApplication
        if name.isEmpty {
            guard let front = FrontApp.shared.window else { return ControllerResult(message: "No app window is open.", success: false) }
            app = front
        } else {
            guard let named = FrontApp.running(named: name) else { return ControllerResult(message: "\(name) isn’t open.", success: false) }
            app = named
        }
        let label = app.localizedName ?? "The app"
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 1)
        if op == .restoreWindow {
            let hidden = (AX.value(element, kAXWindowsAttribute) as? [AXUIElement] ?? []).first { AX.bool($0, kAXMinimizedAttribute) == true }
            guard let hidden else { return ControllerResult(message: "\(label) has no minimized window.", success: false) }
            AXUIElementSetAttributeValue(hidden, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            app.activate()
            UndoJournal.shared.record("bringing back \(label)") { AXUIElementSetAttributeValue(hidden, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success }
            return await confirm("Brought back \(label).") { AX.bool(hidden, kAXMinimizedAttribute) == false }
        }
        guard let window = AX.element(element, kAXFocusedWindowAttribute) ?? AX.element(element, kAXMainWindowAttribute)
                ?? (AX.value(element, kAXWindowsAttribute) as? [AXUIElement])?.first else {
            return ControllerResult(message: "\(label) has no open window.", success: false)
        }
        AXUIElementSetMessagingTimeout(window, 0.4)
        if !name.isEmpty, op != .minimize { app.activate() }
        switch op {
        case .minimize:
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            UndoJournal.shared.record("minimizing \(label)") {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                app.activate()
                return await UndoJournal.wait(1.6) { AX.bool(window, kAXMinimizedAttribute) == false }
            }
            let result = await confirm("Minimized \(label).") { AX.bool(window, kAXMinimizedAttribute) == true }
            if result.success { await showNext(after: app, element) }
            return result
        case .closeWindow:
            guard let button = AX.element(window, kAXCloseButtonAttribute) else {
                return ControllerResult(message: "This window has no close button.", success: false)
            }
            AXUIElementPerformAction(button, kAXPressAction as CFString)
            UndoJournal.shared.cannotUndo("closing the \(label) window")
            return await confirm("Closed the \(label) window.", otherwise: "\(label) may be waiting for you to save something.") {
                !(AX.value(element, kAXWindowsAttribute) as? [AXUIElement] ?? []).contains { CFEqual($0, window) }
            }
        case .fullscreen, .exitFullscreen:
            let wanted = op == .fullscreen
            if AX.bool(window, "AXFullScreen") == !wanted {
                UndoJournal.shared.record(wanted ? "going full screen" : "leaving full screen") {
                    AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, wanted ? kCFBooleanFalse : kCFBooleanTrue)
                    return await UndoJournal.wait(2) { AX.bool(window, "AXFullScreen") == !wanted }
                }
            }
            AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, wanted ? kCFBooleanTrue : kCFBooleanFalse)
            return await confirm(wanted ? "\(label) is full screen." : "\(label) left full screen.") { AX.bool(window, "AXFullScreen") == wanted }
        default: break
        }
        if AX.bool(window, "AXFullScreen") == true {
            return ControllerResult(message: "\(label) is in full screen. Say “exit full screen” first.", success: false)
        }
        guard let current = AX.frame(window), let screen = screen(for: current) else {
            return ControllerResult(message: "I couldn’t read the \(label) window.", success: false)
        }
        var home = screen
        if op == .nextDisplay {
            let screens = NSScreen.screens
            guard screens.count > 1, let index = screens.firstIndex(of: screen) else {
                return ControllerResult(message: "Only one display is connected.", success: false)
            }
            home = screens[(index + 1) % screens.count]
        }
        let frame = layout(op, window: current, from: flipped(screen.visibleFrame), to: flipped(home.visibleFrame))
        if name.isEmpty, !app.isActive { app.activate() }
        // The user's own window tool first, and only then Jarvis itself.
        var placed = false
        if op != .nextDisplay, frame.distance(to: current) > 4, await WindowSnapper.place(op, app) {
            for _ in 0..<12 where AX.frame(window) == current { try? await Task.sleep(for: .milliseconds(30)) }
            placed = await stopped(window).map { $0.distance(to: frame) <= 24 } ?? false
        }
        if !placed { await put(window, at: frame) }
        // An app that refuses to be this small would hang over the edge of the screen.
        if let now = AX.frame(window), op != .nextDisplay {
            let area = flipped(home.visibleFrame)
            let inside = CGPoint(x: max(area.minX, min(now.minX, area.maxX - now.width)), y: max(area.minY, min(now.minY, area.maxY - now.height)))
            if hypot(inside.x - now.minX, inside.y - now.minY) > 2 { AX.set(window, position: inside); _ = await stopped(window) }
        }
        guard let result = AX.frame(window) else { return ControllerResult(message: "Moved \(label).", success: true) }
        // The place this window can reach, when it refuses to be that small.
        let area = flipped(home.visibleFrame)
        let reach = CGPoint(x: max(area.minX, min(frame.minX, area.maxX - result.width)), y: max(area.minY, min(frame.minY, area.maxY - result.height)))
        if result == current, hypot(result.minX - reach.x, result.minY - reach.y) > 4 {
            return ControllerResult(message: "\(label) doesn’t allow its window to be moved.", success: false)
        }
        if result != current {
            UndoJournal.shared.record("moving \(label)") {
                await put(window, at: current)
                return await UndoJournal.wait { AX.frame(window).map { $0.distance(to: current) <= 12 } ?? false }
            }
        }
        let fits = frame.distance(to: result) <= 12
        return ControllerResult(message: fits || result.distance(to: frame) <= 24 ? "\(label) is \(spot(op))." : "\(label) is \(spot(op)), at the smallest size it allows.",
                                success: true, verification: fits ? .verified : .submitted)
    }

    private static func spot(_ op: DesktopOp) -> String {
        switch op {
        case .left: "on the left half"
        case .right: "on the right half"
        case .top: "on the top half"
        case .bottom: "on the bottom half"
        case .topLeft: "at the top left"
        case .topRight: "at the top right"
        case .bottomLeft: "at the bottom left"
        case .bottomRight: "at the bottom right"
        case .maximize: "filling the screen"
        case .nextDisplay: "on the other display"
        default: "in the center"
        }
    }

    /// Chromium animates moves while it describes its page, and a second change
    /// cancels the first. Switching that off would hide the page for seconds.
    private static func put(_ window: AXUIElement, at frame: CGRect) async {
        // Some apps limit size by position, so the position is set on both sides.
        AX.set(window, position: frame.origin); AX.set(window, size: frame.size); AX.set(window, position: frame.origin)
        var last = await stopped(window)
        for _ in 0..<5 {
            guard let now = last, now.distance(to: frame) > 2 else { return }
            if hypot(now.minX - frame.minX, now.minY - frame.minY) > 2 { AX.set(window, position: frame.origin) } else { AX.set(window, size: frame.size) }
            last = await stopped(window)
            // As close as this app allows.
            if last == now { return }
        }
    }

    /// The window's frame once it no longer moves.
    private static func stopped(_ window: AXUIElement) async -> CGRect? {
        var last = AX.frame(window), still = 0
        for _ in 0..<30 where still < 3 {
            try? await Task.sleep(for: .milliseconds(35))
            let now = AX.frame(window)
            still = now == last ? still + 1 : 0
            last = now
        }
        return last
    }

    /// All rectangles use Accessibility coordinates: the origin is the top left of the main display.
    static func layout(_ op: DesktopOp, window: CGRect, from: CGRect, to: CGRect) -> CGRect {
        let halfWidth = (to.width / 2).rounded(.down), halfHeight = (to.height / 2).rounded(.down)
        switch op {
        case .left: return CGRect(x: to.minX, y: to.minY, width: halfWidth, height: to.height)
        case .right: return CGRect(x: to.minX + halfWidth, y: to.minY, width: to.width - halfWidth, height: to.height)
        case .top: return CGRect(x: to.minX, y: to.minY, width: to.width, height: halfHeight)
        case .bottom: return CGRect(x: to.minX, y: to.minY + halfHeight, width: to.width, height: to.height - halfHeight)
        case .topLeft: return CGRect(x: to.minX, y: to.minY, width: halfWidth, height: halfHeight)
        case .topRight: return CGRect(x: to.minX + halfWidth, y: to.minY, width: to.width - halfWidth, height: halfHeight)
        case .bottomLeft: return CGRect(x: to.minX, y: to.minY + halfHeight, width: halfWidth, height: to.height - halfHeight)
        case .bottomRight: return CGRect(x: to.minX + halfWidth, y: to.minY + halfHeight, width: to.width - halfWidth, height: to.height - halfHeight)
        case .maximize: return to
        case .nextDisplay:
            let size = CGSize(width: min(window.width, to.width), height: min(window.height, to.height))
            let x = to.minX + (window.minX - from.minX) / max(1, from.width) * to.width
            let y = to.minY + (window.minY - from.minY) / max(1, from.height) * to.height
            return CGRect(origin: CGPoint(x: min(max(x, to.minX), to.maxX - size.width), y: min(max(y, to.minY), to.maxY - size.height)), size: size)
        default:
            let size = CGSize(width: min(window.width, to.width), height: min(window.height, to.height))
            return CGRect(x: to.midX - size.width / 2, y: to.midY - size.height / 2, width: size.width, height: size.height)
        }
    }

    /// Converts between AppKit's bottom-left and Accessibility's top-left origin.
    static func flipped(_ rect: CGRect) -> CGRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
    }

    static func screen(for frame: CGRect) -> NSScreen? {
        let area = flipped(frame)
        return NSScreen.screens.max { $0.frame.intersection(area).area < $1.frame.intersection(area).area }
    }

    /// An app without windows stays in front, so the next words would go to nothing.
    private static func showNext(after app: NSRunningApplication, _ element: AXUIElement) async {
        let left = (AX.value(element, kAXWindowsAttribute) as? [AXUIElement] ?? []).contains {
            AX.string($0, kAXSubroleAttribute) == kAXStandardWindowSubrole && AX.bool($0, kAXMinimizedAttribute) != true
        }
        guard !left, FrontApp.shared.window == app else { return }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let next = list.lazy.filter { $0[kCGWindowLayer as String] as? Int == 0 }.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t }
            .compactMap(NSRunningApplication.init(processIdentifier:)).first { $0 != app && $0 != .current && $0.activationPolicy == .regular }
        next?.activate()
        for _ in 0..<15 where next != nil && FrontApp.shared.window != next { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private static func confirm(_ done: String, otherwise: String = "macOS didn’t confirm the change.",
                                check: () -> Bool) async -> ControllerResult {
        let deadline = ContinuousClock.now + .milliseconds(1600)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if check() { return ControllerResult(message: done, success: true, verification: .verified) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return ControllerResult(message: otherwise, success: false)
    }
}

extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
    func distance(to other: CGRect) -> CGFloat {
        max(abs(minX - other.minX), abs(minY - other.minY), abs(width - other.width), abs(height - other.height))
    }
}

extension ControllerResult {
    static let needsAccessibility = ControllerResult(
        message: "Allow Jarvis in System Settings → Privacy & Security → Accessibility to control other apps.", success: false)
}

/// Short helpers over the Accessibility C API.
enum AX {
    static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
    static func bool(_ element: AXUIElement, _ name: String) -> Bool? { value(element, name) as? Bool }
    static func string(_ element: AXUIElement, _ name: String) -> String? { value(element, name) as? String }
    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = value(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    static func point(_ value: CFTypeRef?) -> CGPoint? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }
    static func size(_ value: CFTypeRef?) -> CGSize? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }
    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let origin = point(value(element, kAXPositionAttribute)), let size = size(value(element, kAXSizeAttribute)) else { return nil }
        return CGRect(origin: origin, size: size)
    }
    static func set(_ element: AXUIElement, position: CGPoint) {
        var point = position
        if let value = AXValueCreate(.cgPoint, &point) { AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) }
    }
    static func set(_ element: AXUIElement, size: CGSize) {
        var size = size
        if let value = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) }
    }
    /// Asks Electron apps and browsers to describe their pages. Chrome needs
    /// about two seconds the first time, so it stays on afterwards. Returns
    /// true when the app was not already describing them.
    @discardableResult
    static func wake(_ pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid), chromium = "AXEnhancedUserInterface", electron = "AXManualAccessibility"
        AXUIElementSetMessagingTimeout(app, 0.3)
        if bool(app, chromium) == true || bool(app, electron) == true { return false }
        // Some Electron apps never report the setting back.
        guard woken.withLock({ $0.insert(pid).inserted }) else { return false }
        if AXUIElementSetAttributeValue(app, electron as CFString, kCFBooleanTrue) != .success {
            AXUIElementSetAttributeValue(app, chromium as CFString, kCFBooleanTrue)
        }
        return true
    }

    private static let woken = OSAllocatedUnfairLock(initialState: Set<pid_t>())

    static func names(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyAttributeNames(element, &names) == .success ? names as? [String] ?? [] : []
    }

    static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success ? names as? [String] ?? [] : []
    }
}
