import AppKit

/// Lets the user's own window tool place windows, so its layouts and history
/// keep working. Without one, `WindowController` does it.
@MainActor
enum WindowSnapper {
    enum Tool: Equatable { case perch, rectangle }

    /// Perch steps aside while Rectangle runs, because both use the same keys.
    static func tool(running: (String) -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }) -> Tool? {
        running("com.knollsoft.Rectangle") ? .rectangle : running("io.github.chiteshvarun10.Perch") ? .perch : nil
    }

    /// Rectangle's name for each place, and the key that goes with control and option in Perch.
    nonisolated static let places: [DesktopOp: (name: String, key: String)] = [
        .left: ("left-half", "left"), .right: ("right-half", "right"), .top: ("top-half", "up"), .bottom: ("bottom-half", "down"),
        .topLeft: ("top-left", "u"), .topRight: ("top-right", "i"), .bottomLeft: ("bottom-left", "j"), .bottomRight: ("bottom-right", "k"),
        .maximize: ("maximize", "return"), .center: ("center", "c"),
    ]

    /// Asks the tool to place the window in front. False when there is no tool for it.
    static func place(_ op: DesktopOp, _ app: NSRunningApplication) async -> Bool {
        guard let place = places[op], let tool = tool() else { return false }
        if tool == .rectangle {
            guard let url = URL(string: "rectangle://execute-action?name=\(place.name)") else { return false }
            let quiet = NSWorkspace.OpenConfiguration()
            quiet.activates = false
            guard app.isActive else { return false }
            return (try? await NSWorkspace.shared.open(url, configuration: quiet)) != nil
        }
        for _ in 0..<30 where !app.isActive { try? await Task.sleep(for: .milliseconds(20)) }
        guard app.isActive, FrontApp.shared.overlay == nil, !Task.isCancelled else { return false }
        return await KeySender.press("ctrl+alt+\(place.key)")
    }
}
