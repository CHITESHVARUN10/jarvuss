import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreWLAN

/// Carries out direct Mac actions. Each one reads the result back where macOS allows it.
@MainActor
final class DesktopController {
    static let shared = DesktopController()
    var speaks = false
    private var lastScroll = DesktopOp.scrollDown
    private var timers: [UUID: Task<Void, Never>] = [:]

    func perform(_ command: DesktopCommand) async -> ControllerResult {
        let op = command.op
        switch op {
        case .minimize, .maximize, .center, .nextDisplay, .fullscreen, .exitFullscreen, .left, .right, .top, .bottom, .closeWindow, .restoreWindow:
            return await WindowController.perform(op, app: command.target)
        case .scrollUp, .scrollDown, .scrollLeft, .scrollRight, .scrollAgain:
            if op != .scrollAgain { lastScroll = op }
            return scroll(lastScroll, lines: command.value)
        case .back, .forward:
            // In a music app "go back" has always meant the previous song.
            if FrontApp.shared.target?.bundleIdentifier == "com.spotify.client" {
                let result = await NativeSpotifyController().execute(op == .back ? .previousTrack : .nextTrack)
                return ControllerResult(message: result.message, success: result.success, verification: result.verification)
            }
            return await keys(op.shortcut!, done: op.title)
        case .mediaSeek, .mediaSpeed, .mediaPlay, .mediaPause, .mediaMute, .mediaUnmute, .mediaRestart, .skipAd, .mediaNext, .mediaPrevious, .mediaFullscreen, .captions:
            return await player(command)
        case .openChat, .searchChats:
            let front = FrontApp.shared.target?.localizedName?.filter { $0.isLetter } ?? ""
            let app = !command.place.isEmpty ? command.place : ChatOpener.supports(front) ? front : "WhatsApp"
            guard ChatOpener.supports(app) else { return failed("Jarvis can’t open chats in \(app.capitalized) yet.") }
            return await op == .openChat ? ChatOpener.open(command.target, app: app) : ChatOpener.search(command.target, app: app)
        case .pressKey: return await press(command.target)
        case .typeText: return await type(command.target)
        case .click: return await LiveControl.shared.click(command.target, noun: command.place)
        case .point: return await LiveControl.shared.point(command.target, noun: command.place)
        case .clickPointer: return await LiveControl.shared.clickPointer()
        case .controlOn: return LiveControl.shared.setEnabled(true)
        case .controlOff:
            AppState.shared?.endAssistantMode()
            return LiveControl.shared.setEnabled(false)
        case .clearMarks:
            let empty = ScreenMarks.shared.isEmpty
            ScreenMarks.shared.clear()
            return ControllerResult(message: empty ? "Nothing is drawn on screen." : "Cleared.", success: true, verification: .verified)
        case .assistantOn: return await AppState.shared?.startAssistantMode() ?? failed("Open Jarvis first.")
        case .assistantOff:
            let on = LiveAgent.shared.isEnabled
            AppState.shared?.endAssistantMode()
            return ControllerResult(message: on ? "Assistant mode is off." : "Assistant mode is not on.", success: true, verification: .verified)
        case .newConversation:
            LiveAgent.shared.startOver()
            return ControllerResult(message: "New conversation.", success: true, verification: .verified)
        case .useAgent:
            guard let kind = AgentKind(spoken: command.target) else { return failed("Choose Codex, Claude Code, Antigravity or OpenCode.") }
            return LiveAgent.shared.choose(kind)
        case .hide, .hideOthers, .forceQuit, .quitAll, .runningApps: return await apps(command)
        case .storage, .memory, .ipAddress: return info(op)
        case .calculate: return ControllerResult(message: "\(command.target) = \(command.place)", success: true, verification: .verified)
        case .screenshot, .screenshotWindow, .screenshotSelection: return await screenshot(op)
        case .setTimer: return setTimer(command.value)
        case .cancelTimer:
            let count = timers.count
            timers.values.forEach { $0.cancel() }
            timers = [:]
            return ControllerResult(message: count == 0 ? "No timer is running." : "Timer cancelled.", success: count > 0, verification: .verified)
        case .rename: return await FinderFiles.rename(to: command.target)
        case .createFile, .createFolder:
            let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(command.place.capitalized)
            let files = JarvisFileManager(creationDirectory: folder)
            let result = op == .createFile ? files.createFileResult(named: command.target) : files.createFolderResult(named: command.target)
            return ControllerResult(message: result.message, success: result.success, verification: .verified)
        default:
            if let shortcut = op.shortcut { return await keys(shortcut, done: op.title) }
            return await system(op)
        }
    }

    private func done(_ message: String, verified: Bool = false) -> ControllerResult {
        ControllerResult(message: message, success: true, verification: verified ? .verified : .submitted)
    }
    private func failed(_ message: String) -> ControllerResult { ControllerResult(message: message, success: false) }

    // MARK: - Players

    /// A video in the browser first; Spotify when there is none.
    private func player(_ command: DesktopCommand) async -> ControllerResult {
        let page: PageMediaCommand, song: MediaAction?
        switch command.op {
        case .mediaSeek: (page, song) = (.seek(command.value), nil)
        case .mediaSpeed: (page, song) = (.speed(Double(command.value) / 100), nil)
        case .mediaPlay: (page, song) = (.play, .play)
        case .mediaPause: (page, song) = (.pause, .pause)
        case .mediaMute: (page, song) = (.mute, nil)
        case .mediaUnmute: (page, song) = (.unmute, nil)
        case .mediaRestart: (page, song) = (.restart, nil)
        case .skipAd: (page, song) = (.skipAd, nil)
        case .mediaNext: (page, song) = (.next, .nextTrack)
        case .mediaPrevious: (page, song) = (.previous, .previousTrack)
        case .mediaFullscreen: (page, song) = (.fullscreen, nil)
        default: (page, song) = (.captions, nil)
        }
        let spotify = NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").first
        if spotify?.isActive != true, let result = await PageMedia.perform(page) { return result }
        guard !Task.isCancelled, spotify != nil else { return failed("I can’t find a video playing.") }
        if command.op == .mediaSeek {
            do {
                // Only a number reaches the script.
                try await MacScript.run("tell application \"Spotify\"\nset target to player position + (\(command.value))\nif target < 0 then set target to 0\nset player position to target\nend tell")
                return done("\(command.description) in Spotify.", verified: true)
            } catch { return failed(error.localizedDescription) }
        }
        guard let song else { return failed("I can’t find a video playing.") }
        let result = await NativeSpotifyController().execute(song)
        return ControllerResult(message: result.message, success: result.success, verification: result.verification)
    }

    // MARK: - Keyboard and scrolling

    private func keys(_ combo: String, done title: String, in expected: NSRunningApplication? = nil) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = await FrontApp.shared.activateTarget() else { return failed("Click the app you want to use first.") }
        guard expected == nil || expected == app else { return failed("A different app came to the front, so I stopped.") }
        if combo == "cmd+v" {
            if Self.passwordFieldFocused(app) { return failed("This is a password field, so I didn’t paste. Enter passwords yourself.") }
            if expected == nil, Self.isTerminal(app) {
                guard await ActionConfirmation.shared.ask("Paste into \(app.localizedName ?? "the terminal")?", detail: "Pasted text can run commands.", action: "Paste") else { return failed("Didn’t paste.") }
                return await keys(combo, done: title, in: app)
            }
        }
        guard !Task.isCancelled, await KeySender.press(combo) else { return failed("I couldn’t send that key.") }
        return done("\(title) in \(app.localizedName ?? "the front app").")
    }

    /// In these apps Return sends what is in the message box.
    private static let messaging: Set<String> = ["net.whatsapp.WhatsApp", "com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
        "ru.keepcoder.Telegram", "org.telegram.desktop", "com.microsoft.teams2", "com.apple.mail", "org.whispersystems.signal-desktop"]
    private static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm"]
    static func isTerminal(_ app: NSRunningApplication) -> Bool { terminals.contains(app.bundleIdentifier ?? "") }

    /// Shortcuts that only move, select, format or can be undone. Anything else asks.
    static func isHarmless(_ combo: String) -> Bool {
        var parts = combo.split(separator: "+").map(String.init)
        guard let key = parts.popLast() else { return false }
        if ["up", "down", "left", "right", "home", "end", "pageup", "pagedown", "escape", "tab"].contains(key) {
            return key != "escape" || parts.isEmpty
        }
        if Set(parts) == ["cmd"] { return "abcfghijklmnoprstuvxyz0123456789[]=-`".contains(key) && key.count == 1 }
        if Set(parts) == ["cmd", "shift"] { return ["z", "t", "n", "f", "g", "k", "v", "[", "]"].contains(key) }
        if parts == ["shift"] { return key.count == 1 }
        return key.hasPrefix("f") && key.count > 1 && parts.isEmpty
    }

    /// Return is fine in a search or address field. Elsewhere it may send, run or accept something.
    private static func returnOnlySearches(_ app: NSRunningApplication) -> Bool {
        guard !messaging.contains(app.bundleIdentifier ?? ""), !isTerminal(app) else { return false }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.4)
        guard let focus = AX.element(element, kAXFocusedUIElementAttribute), let role = AX.string(focus, kAXRoleAttribute),
              ScreenReader.isField(role) else { return false }
        if role == "AXSearchField" || AX.string(focus, kAXSubroleAttribute) == "AXSearchField" { return true }
        let names = [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"].compactMap { AX.string(focus, $0)?.lowercased() }
        return names.contains { $0.contains("search") || $0.contains("address") }
    }

    private func press(_ combo: String) async -> ControllerResult {
        let spoken = combo.replacingOccurrences(of: "+", with: " ").capitalized
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = await FrontApp.shared.activateTarget() else { return failed("Click the app you want to use first.") }
        let name = app.localizedName ?? "this app"
        if !(Self.isHarmless(combo) || (combo == "return" && Self.returnOnlySearches(app))) {
            let sends = combo.hasSuffix("return") && Self.messaging.contains(app.bundleIdentifier ?? "")
            guard await ActionConfirmation.shared.ask(sends ? "Send this message?" : "Press \(spoken)?",
                                                      detail: sends ? "Return sends it in \(name)." : "In \(name). This may send, delete or close something.",
                                                      action: sends ? "Send" : "Press") else {
                return failed(sends ? "Didn’t send it." : "Didn’t press \(spoken).")
            }
        }
        return await keys(combo, done: "Pressed \(spoken)", in: combo == "cmd+v" ? nil : app)
    }

    private func type(_ text: String) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = await FrontApp.shared.activateTarget() else { return failed("Click where you want the text first.") }
        if Self.passwordFieldFocused(app) {
            return failed("This is a password field, so I didn’t type. Enter passwords yourself.")
        }
        if Self.isTerminal(app) || text.contains(where: \.isNewline) {
            guard await ActionConfirmation.shared.ask("Type this into \(app.localizedName ?? "the app")?", detail: String(text.prefix(200)), action: "Type"),
                  await FrontApp.shared.activateTarget() == app else { return failed("Didn’t type it.") }
        }
        let outcome = await DictationInsertion.insert(text)
        return outcome == .confirmed ? done("Typed it in \(app.localizedName ?? "the front app").", verified: true) : failed(outcome.notice)
    }

    static func passwordFieldFocused(_ app: NSRunningApplication) -> Bool {
        if IsSecureEventInputEnabled() { return true }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        return AX.element(element, kAXFocusedUIElementAttribute).flatMap { AX.string($0, kAXSubroleAttribute) } == "AXSecureTextField"
    }

    private func scroll(_ op: DesktopOp, lines: Int) -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = FrontApp.shared.target else { return failed("Open something to scroll first.") }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        guard let window = AX.element(element, kAXFocusedWindowAttribute) ?? AX.element(element, kAXMainWindowAttribute),
              let frame = AX.frame(window) else { return failed("\(app.localizedName ?? "This app") has no window to scroll.") }
        let amount = Int32(max(1, lines) * 120)
        let vertical = op == .scrollUp ? amount : op == .scrollDown ? -amount : 0
        let horizontal = op == .scrollLeft ? amount : op == .scrollRight ? -amount : 0
        // Small steps, because apps drop very large single scrolls.
        let steps: Int32 = 6
        for _ in 0..<steps {
            guard let event = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .pixel, wheelCount: 2,
                                      wheel1: vertical / steps, wheel2: horizontal / steps, wheel3: 0) else { return failed("I couldn’t scroll.") }
            // Aimed at the window directly, so the pointer stays put.
            event.location = CGPoint(x: frame.midX, y: frame.midY)
            event.postToPid(app.processIdentifier)
        }
        return done("\(op.title) in \(app.localizedName ?? "the front app").")
    }

    // MARK: - Apps

    private func apps(_ command: DesktopCommand) async -> ControllerResult {
        let own = ProcessInfo.processInfo.processIdentifier
        let open = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != own }
        switch command.op {
        case .runningApps:
            let names = open.compactMap(\.localizedName).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            return done(names.isEmpty ? "No other apps are open." : "\(names.count) open: \(names.joined(separator: ", ")).", verified: true)
        case .hideOthers:
            guard let front = FrontApp.shared.target else { return failed("No app is in front.") }
            for app in open where app.processIdentifier != front.processIdentifier { app.hide() }
            return done("Hid everything except \(front.localizedName ?? "the front app").")
        case .hide:
            guard let app = command.target.isEmpty ? FrontApp.shared.target : FrontApp.running(named: command.target) else {
                return failed("\(command.target) isn’t open.")
            }
            app.hide()
            for _ in 0..<20 {
                if app.isHidden { return done("Hid \(app.localizedName ?? command.target).", verified: true) }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return failed("\(app.localizedName ?? command.target) didn’t hide.")
        case .forceQuit:
            guard let app = FrontApp.running(named: command.target) else { return failed("\(command.target) isn’t open.") }
            let name = app.localizedName ?? command.target
            guard await ActionConfirmation.shared.ask("Force quit \(name)?", detail: "Unsaved changes will be lost.", action: "Force Quit") else {
                return failed("Left \(name) open.")
            }
            app.forceTerminate()
            for _ in 0..<40 {
                if app.isTerminated { return done("Force quit \(name).", verified: true) }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return failed("\(name) didn’t quit.")
        default:
            let closing = open.filter { $0.bundleIdentifier != "com.apple.finder" }
            guard !closing.isEmpty else { return done("No apps to quit.", verified: true) }
            guard await ActionConfirmation.shared.ask("Quit \(closing.count) apps?", detail: closing.compactMap(\.localizedName).joined(separator: ", "), action: "Quit All") else {
                return failed("Left your apps open.")
            }
            closing.forEach { $0.terminate() }
            return done("Asked \(closing.count) apps to quit. Any with unsaved work will ask you first.")
        }
    }

    // MARK: - System

    private func system(_ op: DesktopOp) async -> ControllerResult {
        do {
            switch op {
            case .showDesktop: return try await run("/System/Applications/Mission Control.app/Contents/MacOS/Mission Control", ["1"], "Showing the desktop.")
            case .missionControl: return try await run("/System/Applications/Mission Control.app/Contents/MacOS/Mission Control", [], "Opened Mission Control.")
            case .lock:
                typealias Lock = @convention(c) () -> Int32
                if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
                   let symbol = dlsym(handle, "SACLockScreenImmediate"), unsafeBitCast(symbol, to: Lock.self)() == 0 { return done("Locked.") }
                return await keys("cmd+ctrl+q", done: "Locked the screen")
            case .sleep: return try await run("/usr/bin/pmset", ["sleepnow"], "Going to sleep.")
            case .displaySleep: return try await run("/usr/bin/pmset", ["displaysleepnow"], "Turned off the display.")
            case .darkOn, .darkOff, .darkToggle:
                let value = op == .darkOn ? "true" : op == .darkOff ? "false" : "not dark mode"
                let dark = try await MacScript.run("tell application \"System Events\" to tell appearance preferences\nset dark mode to \(value)\nreturn dark mode\nend tell")
                return done(dark == "true" ? "Dark mode is on." : "Dark mode is off.", verified: true)
            case .wifiOn, .wifiOff:
                guard let wifi = CWWiFiClient.shared().interface() else { return failed("This Mac has no Wi-Fi.") }
                let on = op == .wifiOn
                if wifi.powerOn() != on { try wifi.setPower(on) }
                for _ in 0..<20 where wifi.powerOn() != on { try? await Task.sleep(for: .milliseconds(100)) }
                return wifi.powerOn() == on ? done("Wi-Fi is \(on ? "on" : "off").", verified: true) : failed("macOS didn’t change Wi-Fi.")
            case .bluetoothOn, .bluetoothOff: return await bluetooth(op == .bluetoothOn)
            case .focus:
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Focus-Settings.extension")!)
                return failed("macOS doesn’t let apps switch Focus, so I opened its settings.")
            case .emptyTrash:
                let count = Int(try await MacScript.run("tell application \"Finder\" to return count items of trash")) ?? 0
                guard count > 0 else { return done("The Trash is already empty.", verified: true) }
                guard await ActionConfirmation.shared.ask("Empty the Trash?", detail: "\(count) item\(count == 1 ? "" : "s") will be deleted for good.", action: "Empty Trash") else {
                    return failed("Kept everything in the Trash.")
                }
                try await MacScript.run("with timeout of 60 seconds\ntell application \"Finder\" to empty trash without warns before emptying\nend timeout", timeout: 65)
                return done("Emptied the Trash.", verified: true)
            case .restart, .shutdown, .logout:
                guard await ActionConfirmation.shared.ask("\(op.title)?", detail: "Apps with unsaved work will ask you to save.", action: op == .restart ? "Restart" : op == .shutdown ? "Shut Down" : "Log Out") else {
                    return failed("Cancelled.")
                }
                let verb = op == .restart ? "restart" : op == .shutdown ? "shut down" : "log out"
                try await MacScript.run("tell application \"System Events\" to \(verb)")
                return done("\(op.title).")
            case .eject: return eject()
            case .screenRecording:
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.screenshot.launcher") else { return failed("The Screenshot app isn’t available.") }
                NSWorkspace.shared.open(url)
                return done("Opened the recording controls. Press Record when you’re ready.")
            default: return failed("Jarvis can’t do that yet.")
            }
        } catch { return failed(error.localizedDescription) }
    }

    private func run(_ path: String, _ arguments: [String], _ message: String) async throws -> ControllerResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = try await process.runCapturingOutputAsync(timeout: 10)
        return output.status == 0 ? done(message) : failed(output.stderr.isEmpty ? "macOS didn’t complete that." : output.stderr)
    }

    private func bluetooth(_ on: Bool) async -> ControllerResult {
        typealias Get = @convention(c) () -> Int32
        typealias Set = @convention(c) (Int32) -> Void
        guard let handle = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY),
              let get = dlsym(handle, "IOBluetoothPreferenceGetControllerPowerState"),
              let set = dlsym(handle, "IOBluetoothPreferenceSetControllerPowerState") else {
            _ = SystemSettingsPane.bluetooth.open()
            return failed("This macOS version doesn’t let apps switch Bluetooth, so I opened its settings.")
        }
        let state = unsafeBitCast(get, to: Get.self)
        if (state() == 1) == on { return done("Bluetooth is already \(on ? "on" : "off").", verified: true) }
        if !on {
            guard await ActionConfirmation.shared.ask("Turn off Bluetooth?", detail: "A wireless keyboard, mouse or headphones will disconnect.", action: "Turn Off") else {
                return failed("Left Bluetooth on.")
            }
        }
        unsafeBitCast(set, to: Set.self)(on ? 1 : 0)
        for _ in 0..<30 where (state() == 1) != on { try? await Task.sleep(for: .milliseconds(100)) }
        return (state() == 1) == on ? done("Bluetooth is \(on ? "on" : "off").", verified: true) : failed("macOS didn’t change Bluetooth.")
    }

    private func eject() -> ControllerResult {
        let keys: [URLResourceKey] = [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeNameKey]
        let drives = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []).filter {
            guard $0.path != "/", let value = try? $0.resourceValues(forKeys: Swift.Set(keys)), value.volumeIsLocal == true else { return false }
            return value.volumeIsInternal != true || value.volumeIsEjectable == true || value.volumeIsRemovable == true
        }
        guard !drives.isEmpty else { return failed("No external drive is connected.") }
        var problems: [String] = []
        for drive in drives {
            // A drive with several volumes leaves with the first one.
            guard FileManager.default.fileExists(atPath: drive.path) else { continue }
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: drive) }
            catch { problems.append("\(drive.lastPathComponent): \(error.localizedDescription)") }
        }
        return problems.isEmpty ? done("Ejected \(drives.map(\.lastPathComponent).joined(separator: ", ")). It’s safe to unplug.", verified: true)
            : failed(problems.joined(separator: "\n"))
    }

    private func screenshot(_ op: DesktopOp) async -> ControllerResult {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            return failed("Allow Jarvis in System Settings → Privacy & Security → Screen Recording, then try again.")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let chosen = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let folder = chosen.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? home.appendingPathComponent("Desktop")
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let file = folder.appendingPathComponent("Screenshot \(format.string(from: Date())).png")
        var arguments = ["-x"]
        if op == .screenshotSelection { arguments = ["-i"] }
        if op == .screenshotWindow {
            guard let app = FrontApp.shared.target, let id = Self.frontWindow(app.processIdentifier) else { return failed("No window is open to capture.") }
            arguments += ["-o", "-l\(id)"]
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments + [file.path]
        do {
            _ = try await process.runCapturingOutputAsync(timeout: op == .screenshotSelection ? 60 : 10)
            guard FileManager.default.fileExists(atPath: file.path) else { return failed("No screenshot was taken.") }
            return done("Saved ‘\(file.lastPathComponent)’ to \(folder.lastPathComponent).", verified: true)
        } catch { return failed(error.localizedDescription) }
    }

    private static func frontWindow(_ pid: pid_t) -> Int? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.first { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }?[kCGWindowNumber as String] as? Int
    }

    // MARK: - Facts

    private func info(_ op: DesktopOp) -> ControllerResult {
        switch op {
        case .storage:
            let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
            guard let free = values?.volumeAvailableCapacityForImportantUsage, let total = values?.volumeTotalCapacity else { return failed("I couldn’t read the disk.") }
            let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
            return done("\(format(free)) free of \(format(Int64(total))).", verified: true)
        case .memory:
            guard let (used, total) = Self.memory() else { return failed("I couldn’t read the memory.") }
            let format = { (bytes: UInt64) in ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory) }
            return done("\(format(total - min(used, total))) of memory free. \(format(used)) of \(format(total)) in use.", verified: true)
        default:
            guard let address = Self.ipAddress() else { return failed("This Mac isn’t connected to a network.") }
            return done("Your local IP address is \(address).", verified: true)
        }
    }

    /// App, wired and compressed memory, the same parts Activity Monitor counts as used.
    nonisolated static func memory() -> (used: UInt64, total: UInt64)? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard status == KERN_SUCCESS else { return nil }
        let app = UInt64(stats.internal_page_count) - min(UInt64(stats.purgeable_count), UInt64(stats.internal_page_count))
        let pages = app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        return (pages * UInt64(getpagesize()), ProcessInfo.processInfo.physicalMemory)
    }

    nonisolated static func ipAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var found: [(name: String, address: String)] = []
        for item in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap({ $0 }) {
            guard let address = item.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  item.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0, item.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                found.append((String(cString: item.pointee.ifa_name), String(cString: host)))
            }
        }
        // Prefer a real network port over a VPN or virtual machine.
        return (found.first { $0.name.hasPrefix("en") } ?? found.first)?.address
    }

    /// Name and state of Wi-Fi. macOS hides the network name without Location access.
    nonisolated static func wifiStatus() -> ControllerResult {
        guard let wifi = CWWiFiClient.shared().interface() else { return ControllerResult(message: "This Mac has no Wi-Fi.", success: false) }
        guard wifi.powerOn() else { return ControllerResult(message: "Wi-Fi is off.", success: true, verification: .verified) }
        if let name = wifi.ssid() { return ControllerResult(message: "Connected to \(name).", success: true, verification: .verified) }
        let connected = wifi.wlanChannel() != nil && wifi.transmitRate() > 0
        return ControllerResult(message: connected ? "Wi-Fi is on and connected." : "Wi-Fi is on, but not connected.", success: true, verification: .verified)
    }

    /// Reads `system_profiler SPBluetoothDataType -json`.
    nonisolated static func bluetoothStatus(_ json: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let report = (root["SPBluetoothDataType"] as? [[String: Any]])?.first else { return nil }
        let state = (report["controller_properties"] as? [String: Any])?["controller_state"] as? String
        if state == "attrib_off" { return "Bluetooth is off." }
        let names = (report["device_connected"] as? [[String: Any]] ?? []).flatMap(\.keys).sorted()
        return names.isEmpty ? "Bluetooth is on. Nothing is connected." : "Connected: \(names.joined(separator: ", "))."
    }

    /// Reads `pmset -g batt`.
    nonisolated static func batteryStatus(_ output: String) -> String {
        guard let percent = output.firstMatch(of: #/(\d{1,3})%/#) else { return "This Mac runs on power from the wall. It has no battery." }
        let remaining = output.firstMatch(of: #/(\d+:\d\d) remaining/#).map { $0.1 }
        let state = output.contains("discharging") ? "on battery" : output.contains("charged") ? "fully charged" : output.contains("charging") ? "charging" : "plugged in"
        let time = remaining.map { $0 == "0:00" ? "" : ", \($0) left" } ?? ""
        return "Battery is at \(percent.1)%, \(state)\(time)."
    }

    // MARK: - Timers

    private func setTimer(_ seconds: Int) -> ControllerResult {
        guard (1...86_400).contains(seconds) else { return failed("Choose a time of up to 24 hours.") }
        let id = UUID()
        let length = Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        timers[id] = Task { [weak self] in
            // A wall-clock deadline also counts time while the Mac sleeps.
            let end = Date().addingTimeInterval(Double(seconds))
            while Date() < end {
                do { try await Task.sleep(for: .seconds(min(1, max(0.01, end.timeIntervalSinceNow)))) } catch { return }
            }
            guard let self else { return }
            self.timers[id] = nil
            FloatPanel.show(text: "Time’s up", icon: "clock", duration: 20, title: "Timer", meta: length)
            if self.speaks { ResponseEngine.shared.respond(to: "Your \(length) timer is done.", speak: true) }
            for _ in 0..<4 {
                NSSound(named: "Glass")?.play()
                try? await Task.sleep(for: .seconds(1.2))
            }
        }
        return done("Timer set for \(length). Keep Jarvis open.", verified: true)
    }
}

extension PageMedia {
    static var browserIsInFront: Bool {
        FrontApp.shared.target?.bundleIdentifier.flatMap(PageMediaBrowser.init(rawValue:)) != nil
    }
}
