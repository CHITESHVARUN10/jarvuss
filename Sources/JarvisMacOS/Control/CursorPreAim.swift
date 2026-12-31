import AppKit
import ApplicationServices

/// A partial transcript can move the drawn pointer. It cannot set the target of
/// a later "click here", send input, or consume the final planner's screen read.
@MainActor
final class CursorPreAim {
    static let shared = CursorPreAim()
    private var pending: Task<Void, Never>?

    enum Intent: Equatable {
        case control(spoken: String, noun: String)
        case screenPlace(place: String, inWindow: Bool)
    }

    nonisolated static func parse(_ partial: String) -> Intent? {
        guard let hint = coreCursorHint(raw: partial) else { return nil }
        switch hint.op {
        case "ui.point": return .control(spoken: hint.target, noun: hint.place)
        case "cursor.move": return .screenPlace(place: hint.target, inWindow: hint.place == "window")
        default: return nil
        }
    }

    func hear(_ partial: String) {
        pending?.cancel()
        guard let app = FrontApp.shared.target, !DesktopController.isTerminal(app),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              JarvisCursor.shared.placed == nil else { return }
        let activity = UserActivity(), pid = app.processIdentifier
        pending = Task {
            guard !Task.isCancelled, let intent = Self.parse(partial),
                  let target = await Self.resolve(intent, pid: pid),
                  !Task.isCancelled, !activity.happened, LiveControl.shared.isActive,
                  !LiveAgent.shared.isBusy, !ActionConfirmation.shared.isWaiting,
                  AppState.shared?.commandQueue.isExecuting != true,
                  FrontApp.shared.target?.processIdentifier == pid else { return }
            JarvisCursor.shared.preAim(to: target, activity: activity)
        }
    }

    func finish() {
        guard pending != nil else { return }
        pending?.cancel()
        pending = nil
        JarvisCursor.shared.finishPreview()
    }

    private static func resolve(_ intent: Intent, pid: pid_t) async -> CGPoint? {
        switch intent {
        case .screenPlace(let place, let inWindow):
            let window = await Task.detached { () -> CGRect? in
                let root = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(root, 0.08)
                return (AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)).flatMap(AX.frame)
            }.value
            let screens = NSScreen.screens.map { WindowController.flipped($0.frame) }
            let screen = window.flatMap { w in screens.first { $0.contains(CGPoint(x: w.midX, y: w.midY)) } } ?? screens.first
            guard let screen, !inWindow || window != nil else { return nil }
            let area = inWindow ? screen.intersection(window ?? .null) : screen
            guard !area.isNull, area.width > 88, area.height > 62 else { return nil }
            return JarvisCursor.point(place, in: area)
        case .control(let spoken, let noun):
            guard let items = await ScreenAhead.shared.preview(pid) else { return nil }
            return await Task.detached { () -> CGPoint? in
                let matches = ScreenReader.match(spoken, noun: noun, in: items)
                guard matches.count == 1, let only = matches.first, !only.frame.isEmpty else { return nil }
                return CGPoint(x: only.frame.midX, y: only.frame.midY)
            }.value
        }
    }
}
