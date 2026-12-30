import AppKit
import ApplicationServices

/// Scrolls a window without the user's pointer, then checks that something moved.
@MainActor
enum PageScroller {
    enum Outcome { case moved, still, unknown, stopped }

    /// Browsers drop events that do not name the window they are for.
    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    private static let setWindowLocation = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation")
        .map { unsafeBitCast($0, to: SetWindowLocation.self) }

    /// Positive `down` and `right` move further into the page, in points.
    static func scroll(_ app: NSRunningApplication, frame: CGRect, down: CGFloat, right: CGFloat, places: [Double] = [0.5, 0.75, 0.25]) async -> Outcome {
        let pid = app.processIdentifier, activity = UserActivity()
        guard let window = number(pid, frame) else { return .unknown }
        // Until a browser describes its page, nothing in it can be seen to move.
        let blind = AX.wake(pid)
        var outcome = Outcome.unknown
        // The middle first, then the panes on either side of it.
        for x in places {
            let point = CGPoint(x: frame.minX + frame.width * x, y: frame.midY)
            let before = await marks(pid, around: point, in: frame)
            guard !Task.isCancelled, !activity.happened else { return .stopped }
            if LiveControl.shared.isActive {
                Task { if await JarvisCursor.shared.glide(to: point, activity: UserActivity()) { JarvisCursor.shared.fade(after: 0.9) } }
            }
            guard await send(pid, window: window, at: point, in: frame, down: down, right: right, activity) else { return .stopped }
            guard !blind, !before.isEmpty else { return .unknown }
            for _ in 0..<12 {
                if await moved(before) { return .moved }
                try? await Task.sleep(for: .milliseconds(40))
            }
            outcome = .still
        }
        return outcome
    }

    private static func send(_ pid: pid_t, window: Int, at point: CGPoint, in frame: CGRect, down: CGFloat, right: CGFloat, _ activity: UserActivity) async -> Bool {
        // Many small steps on an easing curve, as a finger on a trackpad would do.
        let distance = max(abs(down), abs(right)), length = 0.3 + min(0.35, distance / 4000), start = ContinuousClock.now
        var sent = 0.0
        while sent < 1 {
            guard !Task.isCancelled, !activity.happened else { return false }
            let time = min(1, (ContinuousClock.now - start) / .seconds(length)), left = 1 - time
            let eased = time < 1 ? 1 - left * left * left : 1
            // Whole pixels only, so rounding never adds up.
            let y = (down * eased).rounded() - (down * sent).rounded(), x = (right * eased).rounded() - (right * sent).rounded()
            sent = eased
            if x != 0 || y != 0 {
                guard wheel(pid, window: window, at: point, in: frame, down: Int32(y), right: Int32(x)) else { return false }
            }
            try? await Task.sleep(for: .milliseconds(8))
        }
        return true
    }

    /// One turn of the wheel over a window, without the user's pointer.
    static func wheel(_ pid: pid_t, window: Int, at point: CGPoint, in frame: CGRect, down: Int32, right: Int32) -> Bool {
        guard let event = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .pixel, wheelCount: 2,
                                  wheel1: -down, wheel2: -right, wheel3: 0) else { return false }
        aim(event, at: point, window: window, in: frame)
        event.postToPid(pid)
        return true
    }

    /// 51 is the event's window; the others are the window under the pointer.
    private static func aim(_ event: CGEvent, at point: CGPoint, window: Int, in frame: CGRect) {
        event.location = point
        for field in [51, 91, 92] as [UInt32] { CGEventField(rawValue: field).map { event.setIntegerValueField($0, value: Int64(window)) } }
        setWindowLocation?(event, CGPoint(x: point.x - frame.minX, y: point.y - frame.minY))
    }

    /// Clicks a place in a window for controls that have no name. The user's pointer stays put.
    static func click(_ app: NSRunningApplication, at point: CGPoint, in frame: CGRect) async -> Bool {
        guard frame.contains(point), let window = number(app.processIdentifier, frame, exact: true) else { return false }
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: CGEventSource(stateID: .privateState), mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return false }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            aim(event, at: point, window: window, in: frame)
            event.postToPid(app.processIdentifier)
            // The button is always released, even when the request was cancelled.
            await Task.detached { try? await Task.sleep(for: .milliseconds(35)) }.value
        }
        return true
    }

    /// A mouse button of its own, for dragging inside one window.
    @MainActor
    struct Mouse {
        private let pid: pid_t, window: Int, frame: CGRect, source = CGEventSource(stateID: .privateState)

        init?(_ app: NSRunningApplication, in frame: CGRect) {
            guard let window = PageScroller.number(app.processIdentifier, frame, exact: true) else { return nil }
            (pid, self.window, self.frame) = (app.processIdentifier, window, frame)
        }

        func send(_ type: CGEventType, _ point: CGPoint) -> Bool {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return false }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            PageScroller.aim(event, at: point, window: window, in: frame)
            event.postToPid(pid)
            return true
        }
    }

    static func number(_ pid: pid_t, _ frame: CGRect, exact: Bool = false) -> Int? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let own = list.filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }
        let match = own.first {
            guard let bounds = $0[kCGWindowBounds as String] as? NSDictionary, let box = CGRect(dictionaryRepresentation: bounds) else { return false }
            return abs(box.minX - frame.minX) < 4 && abs(box.minY - frame.minY) < 4 && abs(box.width - frame.width) < 4 && abs(box.height - frame.height) < 4
        } ?? (exact ? nil : own.first)
        return match?[kCGWindowNumber as String] as? Int
    }

    struct Mark: @unchecked Sendable { let element: AXUIElement, frame: CGRect }

    /// A few things on the page and where they are now.
    static func marks(_ pid: pid_t, around point: CGPoint, in frame: CGRect) async -> [Mark] {
        await Task.detached {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            var found: [Mark] = []
            for (dx, dy) in [(0, 0), (0, -0.25), (0, 0.25), (-0.08, -0.12), (0.08, 0.12)] {
                var hit: AXUIElement?
                let spot = CGPoint(x: point.x + frame.width * dx, y: point.y + frame.height * dy)
                guard AXUIElementCopyElementAtPosition(app, Float(spot.x), Float(spot.y), &hit) == .success, let hit else { continue }
                AXUIElementSetMessagingTimeout(hit, 0.3)
                if let box = AX.frame(hit), !found.contains(where: { CFEqual($0.element, hit) }) { found.append(Mark(element: hit, frame: box)) }
            }
            return found
        }.value
    }

    static func moved(_ marks: [Mark]) async -> Bool {
        await Task.detached {
            marks.contains { mark in
                guard let now = AX.frame(mark.element) else { return true }
                return abs(now.minY - mark.frame.minY) > 1 || abs(now.minX - mark.frame.minX) > 1
            }
        }.value
    }
}
