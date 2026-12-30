import AppKit
import ApplicationServices
import Carbon.HIToolbox
import UserNotifications

/// Keep only the evidence needed for the next poll. No window text leaves the reader.
struct WatchSnapshot {
    var readable = false, running = false, found = false
    var result: String?
    var fingerprint = 0

    init(text: String, progress: Bool = false, target: String = "") {
        readable = !text.isEmpty || (progress && target.isEmpty)
        fingerprint = text.hashValue
        func matches(_ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        if !target.isEmpty {
            found = matches(#"(?<![\p{L}\p{N}_])"# + NSRegularExpression.escapedPattern(for: target) + #"(?![\p{L}\p{N}_])"#)
            return
        }
        running = progress || matches(#"\b(building|running|compiling|working)\b"#)
        if matches(#"(?<!\b0 )(?<!\bno )\b(failed|failures?)\b(?![: ]+0\b)|(?<!\b0 )(?<!\bno )\berror\b(?![: ]+0\b)|\bexit code[: ]+(-?[1-9]\d*)\b"#) { result = "failed" }
        else if matches(#"\bsucceeded\b"#) { result = "succeeded" }
        else if matches(#"\bpassed\b"#) { result = "passed" }
        else if matches(#"\bfinished\b|\bexit code[: ]+0\b"#) { result = "finished" }
    }
}

struct WatchRule {
    let kind: String
    let target: String
    private var initial: WatchSnapshot?
    private var pending: String?

    init(_ kind: String, target: String = "") {
        self.kind = kind
        self.target = target
    }

    enum Decision: Equatable {
        case wait, report(String), refuse(String)
    }

    mutating func confirm(_ message: String?) -> Decision {
        defer { pending = message }
        if let message, pending == message { return .report(message) }
        return .wait
    }

    mutating func observe(_ sample: WatchSnapshot) -> Decision {
        guard sample.readable else { return .refuse("I can’t read enough of that window to watch it.") }
        let first = initial == nil
        if first { initial = sample }
        switch kind {
        case "appears":
            if first && sample.found { return .report("“\(target)” is already visible.") }
            return confirm(sample.found ? "“\(target)” appeared." : nil)
        case "gone":
            if first && !sample.found { return .refuse("I can’t see “\(target)” in that window.") }
            return confirm(sample.found ? nil : "“\(target)” disappeared.")
        case "page":
            return confirm(sample.fingerprint != initial?.fingerprint ? "The page changed." : nil)
        default:
            let subject = kind == "done" ? "The task" : "The build"
            if first && !sample.running && sample.result == nil {
                return .refuse("I can’t see a task running or a result in that window.")
            }
            if sample.running && sample.result == initial?.result { return confirm(nil) }
            if let result = sample.result, first || result != initial?.result {
                if kind == "failure" && result != "failed" {
                    return first ? .refuse("I can’t see a running build.") : confirm(nil)
                }
                let message = "\(subject) \(result)."
                return first ? .report(message) : confirm(message)
            }
            if kind == "failure" { return confirm(nil) }
            return confirm(sample.running ? nil : "\(subject) finished.")
        }
    }
}

struct DownloadWatch {
    struct File: Equatable {
        let id: UInt64
        let size: UInt64
    }
    typealias Files = [String: File]
    private let partials: Files
    private let original: Files

    static func partial(_ name: String) -> Bool {
        ["crdownload", "download", "part"].contains((name as NSString).pathExtension.lowercased())
    }

    init?(_ files: Files) {
        partials = files.filter { Self.partial($0.key) }
        guard !partials.isEmpty else { return nil }
        let names = Set(partials.keys.map { ($0 as NSString).deletingPathExtension })
        original = files.filter { names.contains($0.key) }
    }

    func outcome(_ files: Files) -> String? {
        for (name, part) in partials where files[name] == nil {
            let final = (name as NSString).deletingPathExtension
            if let file = files[final], file != original[final] { return "The download finished." }
            // Chrome can rename an unconfirmed download to a different name.
            if files.contains(where: { $0.value.id == part.id && !Self.partial($0.key) }) { return "The download finished." }
        }
        return partials.keys.allSatisfy { files[$0] == nil } ? "The download stopped without a finished file." : nil
    }

    // Poll only the original partials. List the directory again only after a rename.
    static func files(in directory: URL, watching: DownloadWatch? = nil) async -> Files? {
        func file(_ name: String) -> File? {
            var info = stat()
            guard lstat(directory.appendingPathComponent(name).path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG || (info.st_mode & S_IFMT) == S_IFDIR && partial(name) else { return nil }
            return File(id: info.st_ino, size: UInt64(info.st_size))
        }
        var files: Files = [:]
        if let watching {
            for name in watching.partials.keys { files[name] = file(name) }
            if files.count == watching.partials.count { return files }
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        let deadline = ContinuousClock.now + .seconds(1)
        for name in names where watching != nil || partial(name) {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            files[name] = file(name)
            if watching == nil {
                let final = (name as NSString).deletingPathExtension
                files[final] = file(final)
            }
        }
        return files
    }
}

private struct WatchedWindow {
    let app: AXUIElement
    let window: AXUIElement

    static func capture(_ pid: pid_t) async -> WatchedWindow? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let window = AX.element(app, kAXFocusedWindowAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.3)
        return WatchedWindow(app: app, window: window)
    }

    enum Reading { case closed, unavailable, protected, sample(WatchSnapshot) }

    func read(target: String) async -> Reading {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
        if status == .invalidUIElement { return .closed }
        guard status == .success, let windows = raw as? [AXUIElement] else { return .unavailable }
        guard windows.contains(where: { CFEqual($0, window) }) else { return .closed }
        if let field = AX.element(app, kAXFocusedUIElementAttribute),
           let owner = AX.element(field, kAXWindowAttribute), CFEqual(owner, window),
           AX.string(field, kAXSubroleAttribute) == "AXSecureTextField" || AX.bool(field, "AXProtectedContent") == true { return .protected }
        guard let bounds = AX.frame(window) else { return .unavailable }
        let deadline = ContinuousClock.now + .milliseconds(750)
        var queue = [window], index = 0, labels: [String] = [], progress = false
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent", kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute]
        while index < queue.count {
            guard index < 2000, ContinuousClock.now < deadline, !Task.isCancelled else { return .unavailable }
            let item = queue[index]
            index += 1
            AXUIElementSetMessagingTimeout(item, 0.18)
            var data: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(item, attributes as CFArray, [], &data) == .success,
                  let values = data as? [AnyObject], values.count == attributes.count, let role = values[0] as? String else { return .unavailable }
            if role == "AXSecureTextField" || values[1] as? String == "AXSecureTextField" || values[2] as? Bool == true { return .protected }
            if ScreenReader.isField(role) { continue }
            queue += values[5] as? [AXUIElement] ?? []
            guard let origin = AX.point(values[3]), let size = AX.size(values[4]), bounds.intersects(CGRect(origin: origin, size: size)) else { continue }
            if role == "AXProgressIndicator" || role == "AXBusyIndicator" { progress = true }
            guard role == "AXStaticText" || ScreenReader.interactive.contains(role) else { continue }
            let value = role == "AXStaticText" ? AX.string(item, kAXValueAttribute) : nil
            if let label = value ?? AX.string(item, kAXTitleAttribute) ?? AX.string(item, kAXDescriptionAttribute), !label.isEmpty {
                labels.append(label)
            }
        }
        return .sample(WatchSnapshot(text: labels.joined(separator: "\n"), progress: progress, target: target))
    }
}

@MainActor
final class ScreenWatcher {
    static let shared = ScreenWatcher()
    private var active: [UUID: (name: String, task: Task<Void, Never>)] = [:]

    func stop() {
        for entry in active.values { entry.task.cancel() }
        active.removeAll()
    }

    func perform(_ command: DesktopCommand) async -> ControllerResult {
        func reply(_ text: String, _ ok: Bool = true) -> ControllerResult {
            ControllerResult(message: text, success: ok, verification: .verified)
        }
        if command.op == .watchList { return reply(active.isEmpty ? "I’m not watching anything." : "Watching " + active.values.map(\.name).sorted().joined(separator: ", ") + ".") }
        if command.op == .watchStop { stop(); return reply("Stopped watching.") }
        guard active.count < 5 else { return reply("I’m already watching five things.", false) }
        var rule = WatchRule(command.place, target: command.target)
        var name: String
        var window: WatchedWindow?
        var download: (URL, DownloadWatch)?
        if command.place == "download" {
            guard let directory = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first,
                  let files = await DownloadWatch.files(in: directory) else { return reply("I can’t read Downloads.", false) }
            guard let current = DownloadWatch(files) else { return reply("Nothing is downloading.", false) }
            download = (directory, current)
            name = "the download"
        } else {
            guard let app = FrontApp.shared.target else { return reply("Open the window to watch first.", false) }
            let title = app.localizedName ?? "the app"
            guard !DesktopController.isTerminal(app) else { return reply("I can’t watch terminal apps.", false) }
            guard !ControlTools.sensitive(title), !ControlTools.sensitive(command.target), !IsSecureEventInputEnabled() else { return reply("I can’t watch private apps or password fields.", false) }
            guard AXIsProcessTrusted() else { return .needsAccessibility }
            guard let source = await WatchedWindow.capture(app.processIdentifier) else { return reply("I can’t find a window to watch.", false) }
            window = source
            switch await source.read(target: command.target) {
            case .protected: return reply("I can’t watch a window with password fields.", false)
            case .sample(let snapshot):
                switch rule.observe(snapshot) {
                case .refuse(let text): return reply(text, false)
                case .report(let text): return reply(text)
                case .wait: break
                }
            default: return reply("I can’t read that window reliably.", false)
            }
            let condition = switch command.place {
            case "page": "page changes"
            case "appears": "“\(command.target)” to appear"
            case "gone": "“\(command.target)” to disappear"
            case "failure": "a build failure"
            case "build": "the build"
            default: "the running task"
            }
            name = "\(condition) in \(title)"
        }
        guard !Task.isCancelled, active.count < 5 else { return reply("Couldn’t start another watch.", false) }
        let id = UUID(), expires = ContinuousClock.now + .seconds(7200)
        let task = Task {
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                if ContinuousClock.now >= expires { return finish(id, "Stopped watching \(name) after two hours.") }
                var decision: WatchRule.Decision?
                if let (folder, download) = download, let files = await DownloadWatch.files(in: folder, watching: download) {
                    decision = rule.confirm(download.outcome(files))
                } else if let window {
                    switch await window.read(target: rule.target) {
                    case .closed: decision = rule.confirm("The window closed. Stopped watching \(name).")
                    case .protected: decision = .refuse("Stopped watching \(name) because a password field appeared.")
                    case .unavailable: break
                    case .sample(let sample): if sample.readable { decision = rule.observe(sample) }
                    }
                }
                switch decision {
                case .report(let text), .refuse(let text): return finish(id, text)
                case .wait: misses = 0
                case nil:
                    _ = rule.confirm(nil)
                    misses += 1
                    if misses >= 3 { return finish(id, "I can no longer read enough to watch \(name).") }
                }
            }
        }
        active[id] = (name, task)
        return reply("Watching \(name).")
    }

    private func finish(_ id: UUID, _ message: String) {
        guard active.removeValue(forKey: id) != nil, let app = AppState.shared else { return }
        app.showFloatingResult(message, icon: "bell.fill")
        ResponseEngine.shared.respond(to: message, speak: app.voiceResponseEnabled)
        guard Bundle.main.bundleIdentifier != nil else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            if status == .notDetermined {
                guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            } else if status == .denied { return }
            let content = UNMutableNotificationContent()
            content.title = "Jarvis"
            content.body = message
            try? await center.add(UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil))
        }
    }
}
