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

    /// A part of a window that scrolls by itself, such as a side list or the page beside it.
    struct Pane: @unchecked Sendable {
        let frame: CGRect
        /// Nil when only the window's own frame is known.
        var element: AXUIElement?
        var isWeb = false
        /// Where to turn the wheel, as shares of the width.
        var places = [0.5, 0.75]
    }

    enum Side: Equatable { case main, left, right, pointer }

    static func side(_ place: String) -> Side {
        let place = place.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "")
        return place == "pointer" ? .pointer : place.contains("right") ? .right : ["sidebar", "left", "threads", "threats", "threadsection", "threadlist", "listofthread"].contains(where: place.contains) ? .left : .main
    }

    /// The part of the window the user means. Never another part because that one can't move.
    static func pane(_ side: Side, in window: AXUIElement, _ frame: CGRect) async -> Pane {
        let mouse = NSEvent.mouseLocation
        let pointer = JarvisCursor.shared.aim ?? CGPoint(x: mouse.x, y: (NSScreen.screens.first?.frame.height ?? 0) - mouse.y)
        let pane = choose(side, from: await panes(window, frame), window: frame, pointer: pointer)
        // The page itself often says where its side column is.
        if pane.isWeb, side == .left || side == .right, let page = pane.element, let column = await column(side, in: page, pane.frame) { return Pane(frame: column, isWeb: true, places: [0.5]) }
        return pane
    }

    nonisolated static func choose(_ side: Side, from panes: [Pane], window: CGRect, pointer: CGPoint) -> Pane {
        func area(_ pane: Pane) -> CGFloat { pane.frame.width * pane.frame.height }
        let largest = panes.max { area($0) < area($1) } ?? Pane(frame: window)
        // A strip of filters is not what "the right side" means.
        let tall = panes.filter { $0.frame.height > window.height * 0.35 }
        let found: Pane = switch side {
        case .main: largest
        case .left: tall.min { $0.frame.minX < $1.frame.minX } ?? largest
        case .right: tall.max { $0.frame.maxX < $1.frame.maxX } ?? largest
        case .pointer: panes.filter { $0.frame.contains(pointer) }.min { area($0) < area($1) } ?? largest
        }
        // A page is one part here, whatever it shows side by side.
        guard found.isWeb || found.element == nil else { return found }
        var page = found
        switch side {
        case .main: break
        // One place only: further in is often the main part, which was not meant.
        case .left: page.places = [0.09]
        case .right: page.places = [0.91]
        case .pointer: if page.frame.contains(pointer) { page.places = [(pointer.x - page.frame.minX) / page.frame.width] }
        }
        return page
    }

    private static func column(_ side: Side, in page: AXUIElement, _ area: CGRect) async -> CGRect? {
        await Task.detached(priority: .userInitiated) {
            var queue = [page], next = 0, found: [CGRect] = []
            let deadline = ContinuousClock.now + .milliseconds(250)
            while next < queue.count, next < 1500, ContinuousClock.now < deadline {
                let element = queue[next]
                next += 1
                AXUIElementSetMessagingTimeout(element, 0.2)
                if ["AXLandmarkNavigation", "AXLandmarkComplementary"].contains(AX.string(element, kAXSubroleAttribute) ?? ""), let box = AX.frame(element)?.intersection(area),
                   box.width > 90, box.width < area.width * 0.45, box.height > area.height * 0.5 { found.append(box) }
                queue += AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            }
            let edge = found.filter { side == .left ? $0.minX < area.minX + area.width * 0.12 : $0.maxX > area.maxX - area.width * 0.12 }
            return edge.max { $0.width < $1.width }
        }.value
    }

    private static func panes(_ window: AXUIElement, _ frame: CGRect) async -> [Pane] {
        await Task.detached(priority: .userInitiated) {
            var queue = [window], next = 0, found: [Pane] = []
            let deadline = ContinuousClock.now + .milliseconds(400)
            while next < queue.count, next < 900, ContinuousClock.now < deadline {
                let element = queue[next]
                next += 1
                AXUIElementSetMessagingTimeout(element, 0.2)
                let role = AX.string(element, kAXRoleAttribute) ?? ""
                if ["AXScrollArea", "AXWebArea"].contains(role), let box = AX.frame(element)?.intersection(frame), box.width > 60, box.height > 60 {
                    if role == "AXWebArea" { found.removeAll { $0.frame.intersection(box) == $0.frame && $0.frame.height > box.height * 0.9 } }
                    found.append(Pane(frame: box, element: element, isWeb: role == "AXWebArea"))
                }
                // What is inside a page or a list never holds another part of the window.
                guard !["AXWebArea", "AXOutline", "AXTable", "AXList", "AXRow", "AXCell", "AXToolbar", "AXTextArea"].contains(role) else { continue }
                queue += AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            }
            return found
        }.value
    }

    /// Positive `down` and `right` move further into the page, in points.
    static func scroll(_ app: NSRunningApplication, frame: CGRect, pane: Pane, down: CGFloat, right: CGFloat) async -> Outcome {
        let pid = app.processIdentifier, activity = UserActivity()
        if let bar = Bar(pane, isVertical: right == 0) {
            if bar.isAtEnd(further: down + right > 0) { return .still }
            show(CGPoint(x: pane.frame.midX, y: pane.frame.midY))
            if let outcome = await bar.slide(by: down + right, pane: pane, pid, activity) { return outcome }
        }
        guard let window = number(pid, frame) else { return .unknown }
        // Until a browser describes its page, nothing in it can be seen to move.
        let blind = AX.wake(pid)
        var outcome = Outcome.unknown
        for x in pane.places {
            let point = CGPoint(x: pane.frame.minX + pane.frame.width * x, y: pane.frame.midY)
            let before = await marks(pid, around: point, in: pane.frame)
            guard !Task.isCancelled, !activity.happened else { return .stopped }
            show(point)
            guard await send(pid, window: window, at: point, in: frame, down: down, right: right, activity) else { return .stopped }
            guard !blind, !before.isEmpty else { return .unknown }
            // Check immediately, then back off adaptively instead of sleeping 40 ms upfront.
            let deadline = ContinuousClock.now + .milliseconds(x == pane.places.last ? 960 : 480)
            var poll = Duration.milliseconds(10)
            while !Task.isCancelled && !activity.happened {
                if await moved(before) { return .moved }
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { break }
                try? await Task.sleep(for: remaining < poll ? remaining : poll)
                poll = min(.milliseconds(35), poll * 2)
            }
            if activity.happened || Task.isCancelled { return .stopped }
            outcome = .still
        }
        return outcome
    }

    private static func show(_ point: CGPoint) {
        guard LiveControl.shared.isActive else { return }
        Task { if await JarvisCursor.shared.glide(to: point, activity: UserActivity()) { JarvisCursor.shared.fade(after: 0.9) } }
    }

    /// A scroll bar. System Settings, file pickers and Spotlight show parts that
    /// belong to other processes, which ignore a wheel but not their bar.
    @MainActor
    final class Bar {
        private let bar: AXUIElement, track: CGFloat, thumb: CGFloat, view: CGFloat, isVertical: Bool
        private var value: Double
        /// How far the bar goes for one point of the page.
        private var rate: Double

        init?(_ pane: Pane, isVertical: Bool = true) {
            guard !pane.isWeb, let area = pane.element else { return nil }
            AXUIElementSetMessagingTimeout(area, 0.3)
            var canSet = DarwinBoolean(false)
            guard let bar = AX.element(area, isVertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute) else { return nil }
            AXUIElementSetMessagingTimeout(bar, 0.3)
            guard AXUIElementIsAttributeSettable(bar, kAXValueAttribute as CFString, &canSet) == .success, canSet.boolValue,
                  let value = AX.value(bar, kAXValueAttribute) as? Double, let track = AX.frame(bar)?.size,
                  let thumb = (AX.value(bar, kAXChildrenAttribute) as? [AXUIElement] ?? []).first(where: { AX.string($0, kAXRoleAttribute) == kAXValueIndicatorRole }).flatMap(AX.frame)?.size
            else { return nil }
            (self.bar, self.value, self.isVertical) = (bar, value, isVertical)
            (self.track, self.thumb) = isVertical ? (track.height, thumb.height) : (track.width, thumb.width)
            view = isVertical ? pane.frame.height : pane.frame.width
            guard self.thumb > 1, self.track > self.thumb + 1 else { return nil }
            rate = Self.rate(track: self.track, thumb: self.thumb, view: view)
        }

        /// The thumb is as large a part of the track as the view is of the page.
        nonisolated static func rate(track: CGFloat, thumb: CGFloat, view: CGFloat) -> Double { 1 / max(1, view * (track / thumb - 1)) }

        func isAtEnd(further: Bool) -> Bool { further ? value > 0.9995 : value < 0.0005 }

        func jump(toEnd: Bool) -> Bool {
            value = toEnd ? 1 : 0
            return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, value as CFNumber) == .success
        }

        /// Moves by some points of the page. False when the bar no longer answers.
        func move(by points: Double) -> Bool {
            value = min(1, max(0, value + points * rate))
            return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, value as CFNumber) == .success
        }

        /// Long lists have a thumb larger than their share, so one small step shows the real distance.
        func measure(_ pane: Pane, _ pid: pid_t, further: Bool) async -> Bool {
            let start = AX.value(bar, kAXValueAttribute) as? Double ?? value
            let before = await PageScroller.marks(pid, around: CGPoint(x: pane.frame.midX, y: pane.frame.midY), in: pane.frame)
            guard move(by: further ? 8 : -8) else { return false }
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(12))
                guard let now = AX.value(bar, kAXValueAttribute) as? Double, abs(now - start) > 0.0000001 else { continue }
                value = now
                let steps = before.compactMap { mark in AX.frame(mark.element).map { isVertical ? mark.frame.minY - $0.minY : mark.frame.minX - $0.minX } }
                // Titles that stay in place do not count.
                if let far = steps.filter({ abs($0) > 1 && abs($0) < view * 2 && ($0 > 0) == (now > start) }).max(by: { abs($0) < abs($1) }) { rate = abs(now - start) / abs(far) }
                return true
            }
            return false
        }

        /// Nil when the bar did not move, so the wheel has to do it.
        func slide(by points: CGFloat, pane: Pane, _ pid: pid_t, _ activity: UserActivity) async -> Outcome? {
            guard await measure(pane, pid, further: points > 0) else { return nil }
            let from = value, length = 0.25 + min(0.3, abs(points) / 4000), start = ContinuousClock.now
            var time = 0.0
            while time < 1 {
                guard !Task.isCancelled, !activity.happened else { return .stopped }
                time = min(1, (ContinuousClock.now - start) / .seconds(length))
                let eased = 1 - pow(1 - time, 3)
                value = min(1, max(0, from + points * rate * eased))
                guard AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, value as CFNumber) == .success else { return .unknown }
                try? await Task.sleep(for: .milliseconds(12))
            }
            return .moved
        }
    }

    private static func send(_ pid: pid_t, window: Int, at point: CGPoint, in frame: CGRect, down: CGFloat, right: CGFloat, _ activity: UserActivity) async -> Bool {
        // Many small steps on an easing curve, tuned for crisp response without fixed bloat.
        let distance = max(abs(down), abs(right)), length = 0.16 + min(0.22, distance / 5000), start = ContinuousClock.now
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
        await mouseClick(app, at: point, in: frame, button: .left, clicks: 1)
    }

    /// Synthesizes left, right, or multi-click events targeted directly to `app`'s window
    /// without warping the user's real pointer or paying unnecessary post-up sleeps.
    static func mouseClick(
        _ app: NSRunningApplication,
        at point: CGPoint,
        in frame: CGRect,
        button: CursorButton = .left,
        clicks: Int = 1
    ) async -> Bool {
        guard frame.contains(point), let window = number(app.processIdentifier, frame, exact: true) else { return false }
        let downType: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
        let cgButton: CGMouseButton = button == .right ? .right : .left
        let count = max(1, min(3, clicks))
        let source = CGEventSource(stateID: .privateState)
        for tap in 1...count {
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton),
                  let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton) else { return false }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(tap))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(tap))
            aim(down, at: point, window: window, in: frame)
            aim(up, at: point, window: window, in: frame)
            down.postToPid(app.processIdentifier)
            // Brief non-cancellable hold so mouseUp is always delivered cleanly.
            await Task.detached { try? await Task.sleep(for: .milliseconds(6)) }.value
            up.postToPid(app.processIdentifier)
            if tap < count {
                await Task.detached { try? await Task.sleep(for: .milliseconds(12)) }.value
            }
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
        let all = list.filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid }, own = all.filter { $0[kCGWindowLayer as String] as? Int == 0 }
        // Spotlight floats above ordinary windows.
        let match = (own + all).first {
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
