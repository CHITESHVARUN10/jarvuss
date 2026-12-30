import AppKit
import ApplicationServices

/// Scrolls a page smoothly until it is told to stop, while Jarvis keeps
/// listening. A click, a key, the scroll wheel or another app ends it.
@MainActor
final class AutoScroller: ObservableObject {
    static let shared = AutoScroller()
    struct State: Equatable { var isDown: Bool, speed: Double }
    enum Order: Equatable { case stop, faster, slower, up, down }
    @Published private(set) var state: State?
    static let started = "Scrolling. Say “faster”, “slower” or “stop”."
    /// Points a second for slowly, normal and fast.
    private static let speeds = [40.0, 120, 350]
    private var app: NSRunningApplication?
    private var window: AXUIElement?
    private var frame = CGRect.zero, number = 0, share = 0.5
    private var places: [Double] = []
    private var travelled: CGFloat = 0
    private var still = 0, hasMoved = false
    private var work: [Task<Void, Never>] = []
    private var stoppedAt = Date.distantPast, heardStop = false
    private var awake: NSObjectProtocol?

    /// Short words that only mean this while something is scrolling.
    nonisolated static func order(_ text: String) -> Order? {
        let words = LiveEndpoint.words(text).filter { !["jarvis", "please", "okay", "ok", "hey", "now"].contains($0) }.joined(separator: " ")
        func fits(_ pattern: String) -> Bool { words.range(of: "^(?:\(pattern))$", options: .regularExpression) != nil }
        let little = "(?:(?:just )?(?:a )?(?:little|bit|little bit|lot|much|even) )?"
        if fits("stop(?: stop)*(?: it| that| there| here| scrolling| the scrolling)?|pause(?: scrolling| it)?|wait|hold on|enough|that's enough|freeze") { return .stop }
        if fits("(?:go |scroll |move |make it )?\(little)(?:faster|quicker)|speed up|speed it up|(?:that's |it's )?too slow") { return .faster }
        if fits("(?:go |scroll |move |make it )?\(little)slower|slow down|slow it down|(?:that's |it's )?too fast") { return .slower }
        if fits("(?:(?:now )?(?:go|scroll|move) )?(?:back )?up(?:wards?)?") { return .up }
        if fits("(?:(?:now )?(?:go|scroll|move) )?(?:back )?down(?:wards?)?") { return .down }
        return nil
    }

    /// Takes a finished phrase. False when it means something else.
    func obey(_ text: String) -> Bool {
        guard let order = Self.order(text) else { return false }
        guard state != nil else {
            // The end of the "stop" that was already obeyed, and nothing else.
            defer { heardStop = false }
            return order == .stop && heardStop && !LiveAgent.shared.isBusy && Date().timeIntervalSince(stoppedAt) < 4
        }
        switch order {
        case .stop: stop()
        case .faster: state!.speed = min(3000, state!.speed * 1.7)
        case .slower: state!.speed = max(12, state!.speed / 1.7)
        case .up, .down: state!.isDown = order == .down; still = 0
        }
        return true
    }

    /// "Stop" works while it is still being spoken.
    func hear(_ words: String) { if state != nil, Self.order(words) == .stop { stop(); heardStop = true } }

    func start(_ app: NSRunningApplication, window: AXUIElement, frame: CGRect, places: [Double], isDown: Bool, level: Int) -> ControllerResult {
        stop()
        heardStop = false
        guard let number = PageScroller.number(app.processIdentifier, frame) else {
            return ControllerResult(message: "\(app.localizedName ?? "This app") has no window to scroll.", success: false)
        }
        (self.app, self.window, self.frame, self.number) = (app, window, frame, number)
        (self.places, share) = (Array(places.dropFirst()), places.first ?? 0.5)
        (travelled, still, hasMoved) = (0, 0, false)
        state = State(isDown: isDown, speed: Self.speeds[min(max(level, 1), 3) - 1])
        awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Scrolling a page")
        work = [Task { [weak self] in await self?.move() }, Task { [weak self] in await self?.watch(app, window) }]
        return ControllerResult(message: Self.started, success: true, verification: .submitted)
    }

    func stop(_ note: String? = nil) {
        guard state != nil else { return }
        work.forEach { $0.cancel() }
        work = []
        state = nil
        stoppedAt = Date()
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil
        if let app, abs(travelled) > 1 {
            let back = -travelled, frame = frame, share = share
            if !LiveAgent.shared.isBusy { UndoJournal.shared.begin() }
            UndoJournal.shared.record("scrolling", minor: true) {
                let outcome = await PageScroller.scroll(app, frame: frame, down: back, right: 0, places: [share])
                return outcome == .moved || outcome == .unknown
            }
        }
        (app, window) = (nil, nil)
        if let note, LiveAgent.shared.isReady { AgentBadge.shared.say(note) }
    }

    private func move() async {
        let activity = UserActivity()
        var last = ContinuousClock.now, rest = 0.0, tick = 0
        while !Task.isCancelled, let state, let app {
            if tick % 4 == 0, activity.happened { return stop() }
            tick += 1
            let now = ContinuousClock.now
            rest += min(0.05, (now - last) / .seconds(1)) * state.speed * (state.isDown ? 1 : -1)
            last = now
            // Whole points only; what is left over counts next time.
            let step = rest.rounded(.towardZero)
            if step != 0 {
                rest -= step
                let point = CGPoint(x: frame.minX + frame.width * share, y: frame.midY)
                guard PageScroller.wheel(app.processIdentifier, window: number, at: point, in: frame, down: Int32(step), right: 0) else { return stop() }
                travelled += step
            }
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    /// Follows the window and notices the end of the page.
    private func watch(_ app: NSRunningApplication, _ window: AXUIElement) async {
        AX.wake(app.processIdentifier)
        AXUIElementSetMessagingTimeout(window, 0.3)
        let root = AXUIElementCreateApplication(app.processIdentifier), limit = ContinuousClock.now + .seconds(1800)
        AXUIElementSetMessagingTimeout(root, 0.3)
        while !Task.isCancelled {
            let before = await PageScroller.marks(app.processIdentifier, around: CGPoint(x: frame.minX + frame.width * share, y: frame.midY), in: frame)
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            guard FrontApp.shared.target == app, !app.isTerminated, ContinuousClock.now < limit else { return stop() }
            if let now = AX.element(root, kAXFocusedWindowAttribute), !CFEqual(now, window) { return stop() }
            if let now = AX.frame(window), now != frame {
                frame = now
                number = PageScroller.number(app.processIdentifier, now) ?? number
                continue
            }
            // A page that describes nothing cannot be seen to move.
            guard !before.isEmpty else { continue }
            let moved = await PageScroller.moved(before)
            // Another scroll may have started meanwhile.
            guard !Task.isCancelled else { return }
            if moved { still = 0; hasMoved = true; continue }
            still += 1
            if !hasMoved, !places.isEmpty { share = places.removeFirst(); still = 0; continue }
            // More of the page may still be loading.
            if still >= 3 { return stop(hasMoved ? "That’s the end of the page." : "\(app.localizedName ?? "This app") didn’t scroll.") }
        }
    }
}
