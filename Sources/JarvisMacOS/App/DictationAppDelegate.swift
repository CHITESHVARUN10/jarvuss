import AppKit

/// App delegate — owns STT core lifecycle and the global dictation hotkey.
///
/// The main window + command pipeline keep running through MainApp/AppState;
/// this delegate only adds what a pure-SwiftUI App cannot do: Carbon hotkey
/// registration and one-time native startup.
final class DictationAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        setvbuf(stdout, nil, _IONBF, 0)
        CrashDiagnostics.shared.record("application_did_finish_launching")

        // Raise the window NOW, not in MainApp.init(). The init call happens
        // before any window exists, and only a bundled launch gets a
        // LaunchServices activation — so `swift run` produced a process with
        // a dock icon and a full-size window stranded UNDER the terminal
        // (looks exactly like "the app does not open"). did-finish-launching
        // is the first point where SwiftUI's scenes exist to be raised.
        NSApplication.shared.activate(ignoringOtherApps: true)

        // Two copies would both hear the shortcuts and type everything twice.
        let isTest = CommandLine.arguments.contains("--test-mode")
        if !isTest, let other = Self.otherCopy() {
            NSLog("[Jarvis] Another copy is already running, so this one closes.")
            other.activate()
            NSApp.terminate(nil)
            return
        }

        DictationController.shared.launch()
        // Service startup must not depend on a WindowGroup appearing (a
        // second instance or restored windowless launch can have no scene).
        Task { @MainActor in
            await AppState.shared?.bootstrap()
            SpeechModels.shared.prepare(ShortcutSpeechModel.selected.rawValue)
        }
        guard !isTest else { return }
        registerDictationHotkey()
        NSLog("[Jarvis] Dictation ready (⌘⇧D dictate · ⌘⇧A action)")
    }

    private static func otherCopy() -> NSRunningApplication? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
            $0 != .current && !$0.isTerminated && !isTestCopy($0.processIdentifier)
        }
    }

    /// Test copies leave the shortcuts alone.
    private static func isTestCopy(_ pid: pid_t) -> Bool {
        var name = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0 else { return false }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0 else { return false }
        return String(decoding: bytes.prefix(size), as: UTF8.self).contains("--test-mode")
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppState.shared?.shutdown()
        CrashDiagnostics.shared.markExit()
        unregisterDictationHotkey()
    }

    // WindowGroup keeps the process alive after the last window closes
    // (regular policy → dock icon stays). Without this, dock-click does
    // nothing and the app looks "vanished". Reopen: activate + front any
    // existing window, or open a fresh main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        CrashDiagnostics.shared.record("application_reopen", fields: ["visible_windows": String(flag)])
        NSLog("[Jarvis] Reopen — visible windows: \(flag)")
        NSApp.activate(ignoringOtherApps: true)
        if !flag {
            for window in NSApp.windows where window.canBecomeMain {
                window.makeKeyAndOrderFront(nil)
                return true
            }
            // No window left at all — ask SwiftUI to recreate the main one.
            if let url = URL(string: "jarvis://main") {
                NSWorkspace.shared.open(url)
            }
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
