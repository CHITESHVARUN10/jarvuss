import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// The app a command is about. Typing into Jarvis makes Jarvis frontmost, so
/// the last other app is remembered.
@MainActor
final class FrontApp {
    static let shared = FrontApp()
    private var last: NSRunningApplication?
    private var observer: NSObjectProtocol?

    private init() {
        remember(NSWorkspace.shared.frontmostApplication)
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { FrontApp.shared.remember(app) }
        }
    }

    private func remember(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy == .regular else { return }
        // A browser needs a moment before it describes its page, so it starts as soon as it is in front.
        if last != app, LiveAgent.shared.isEnabled { let pid = app.processIdentifier; Task.detached { AX.wake(pid) } }
        last = app
    }

    var target: NSRunningApplication? { overlay ?? window }

    /// The app in front, without a panel that floats above it.
    var window: NSRunningApplication? {
        remember(NSWorkspace.shared.frontmostApplication)
        return last?.isTerminated == false ? last : nil
    }

    /// Spotlight and launchers take the keyboard but never become the app in front.
    /// Spotlight belongs to Siri since macOS 27.
    private static let panels = ["com.apple.campo", "com.apple.Spotlight", "com.raycast.macos", "com.runningwithcrayons.Alfred"]

    var overlay: NSRunningApplication? {
        let apps = Self.panels.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        guard !apps.isEmpty else { return nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        // Their menu bar icon is a small window of its own.
        let open = list.first { window in
            let box = (window[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
            return box.width > 300 && box.height > 40 && window[kCGWindowLayer as String] as? Int ?? 0 > 0
                && apps.contains { $0.processIdentifier == window[kCGWindowOwnerPID as String] as? pid_t }
        }
        return open.flatMap { found in apps.first { $0.processIdentifier == found[kCGWindowOwnerPID as String] as? pid_t } }
    }

    /// Whether keys go to this app now.
    func hasKeys(_ app: NSRunningApplication) -> Bool { overlay.map { $0 == app } ?? app.isActive }

    /// Keyboard shortcuts only reach the active app.
    func activateTarget() async -> NSRunningApplication? {
        guard let app = target else { return nil }
        if hasKeys(app) { return app }
        app.activate()
        for _ in 0..<30 {
            if app.isActive { return app }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    static func running(named name: String) -> NSRunningApplication? {
        let wanted = AppAliasResolver.resolveSpoken(name)
        return NSWorkspace.shared.runningApplications.first {
            $0.activationPolicy == .regular
                && AppController.matchesApp(wanted, name: $0.localizedName, bundleURL: $0.bundleURL, identifier: $0.bundleIdentifier)
        }
    }
}

extension NSRunningApplication {
    /// The name people use. Spotlight belongs to Siri since macOS 27.
    var spokenName: String? { bundleIdentifier == "com.apple.campo" ? "Spotlight" : localizedName }
}

/// Sends keys as the user's keyboard would. The mouse is never touched.
enum KeySender {
    private static let codes: [String: Int] = {
        var codes = ["return": kVK_Return, "escape": kVK_Escape, "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete,
                     "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
                     "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
                     "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "`": kVK_ANSI_Grave, "=": kVK_ANSI_Equal, "-": kVK_ANSI_Minus,
                     ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash]
        let letters = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I,
                       kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
                       kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z]
        for (letter, code) in zip("abcdefghijklmnopqrstuvwxyz", letters) { codes[String(letter)] = code }
        let digits = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        for (digit, code) in digits.enumerated() { codes[String(digit)] = code }
        let functions = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                         kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19]
        for (index, code) in functions.enumerated() { codes["f\(index + 1)"] = code }
        return codes
    }()

    static func parse(_ combo: String) -> (code: CGKeyCode, flags: CGEventFlags)? {
        var parts = combo.split(separator: "+").map(String.init)
        guard let key = parts.popLast(), let code = codes[key] else { return nil }
        var flags: CGEventFlags = []
        for part in parts {
            switch part {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            default: return nil
            }
        }
        return (CGKeyCode(code), flags)
    }

    /// Types characters without the clipboard, whatever the keyboard layout.
    static func write(_ text: String) -> Bool {
        let units = Array(text.utf16)
        guard let source = CGEventSource(stateID: .privateState) else { return false }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { return false }
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event.post(tap: .cgSessionEventTap)
        }
        return true
    }

    static func press(_ combo: String) async -> Bool {
        guard let (code, flags) = parse(combo), let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cgSessionEventTap)
        // Always release the key, even when the command was cancelled.
        await Task.detached { try? await Task.sleep(for: .milliseconds(12)) }.value
        up.post(tap: .cgSessionEventTap)
        return true
    }
}

/// Whether the person has stepped in since a moment. Reads hardware input
/// only, so Jarvis's own events never count.
struct UserActivity {
    private let started = ProcessInfo.processInfo.systemUptime
    private let pointer = CGEvent(source: nil)?.location ?? .zero
    /// Jarvis has its own cursor, so moving the mouse alone gets in nobody's way.
    var countsPointer = false

    init(countsPointer: Bool = false) { self.countsPointer = countsPointer }

    var happened: Bool {
        if countsPointer, let now = CGEvent(source: nil)?.location, hypot(now.x - pointer.x, now.y - pointer.y) > 6 { return true }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel, .keyDown]
        return types.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < elapsed }
    }
}
