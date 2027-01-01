import Foundation
import AppKit

// MARK: - Action result

struct ActionResult {
    let action: PlannedAction
    let success: Bool
    let message: String
    let verification: EffectVerification
    let assistantActed: Bool?
    init(action: PlannedAction, success: Bool, message: String, verification: EffectVerification? = nil, assistantActed: Bool? = nil) {
        self.assistantActed = assistantActed
        self.action = action; self.success = success; self.message = message
        self.verification = success ? (verification ?? .submitted) : .failed
    }
}

enum CommandOutcome: String {
    case success, partialFailure, failure, cancelled

    static func evaluate(_ results: [ActionResult], expectedCount: Int,
                         cancelled: Bool) -> CommandOutcome {
        if cancelled { return .cancelled }
        guard expectedCount > 0, results.count == expectedCount else { return .failure }
        if results.allSatisfy(\.success) { return .success }
        return results.contains(where: \.success) ? .partialFailure : .failure
    }
}

// MARK: - ActionExecutor

/// Executes a plan (array of PlannedActions) sequentially.
/// Each action is safety-checked immediately before execution.
final class ActionExecutor {

    private let appController    = AppController()
    private let fileManager      = JarvisFileManager()
    private let actionRunner: ((PlannedAction) async -> ActionResult)?
    private let volumeController: VolumeController
    private let fileSearchController: FileSearchController?
    private let displayController = DisplayController()

    var onLog: ((String) -> Void)? {
        didSet {
            volumeController.onLog = onLog
            displayController.onLog = onLog
        }
    }

    init(volumeController: VolumeController = .shared,
         fileSearchController: FileSearchController? = nil,
         actionRunner: ((PlannedAction) async -> ActionResult)? = nil) {
        self.volumeController = volumeController
        self.fileSearchController = fileSearchController
        self.actionRunner = actionRunner
    }

    /// The words this task is carrying out, so a hand-over never uses another request.
    @TaskLocal static var spoken = ""

    // MARK: - Public entry point

    /// Execute the plan and return per-step results.
    @discardableResult func execute(
        plan: [PlannedAction],
        onStepStart: @escaping @MainActor (PlannedAction) -> Void,
        onStepComplete: @escaping @MainActor (ActionResult) -> Void
    ) async -> [ActionResult] {
        var results: [ActionResult] = []
        var failed = false, stopped = false
        var takenOver: ActionResult?
        for action in plan {
            guard !Task.isCancelled else { break }
            // The assistant got the whole request, so it also did or tried what follows.
            if let takenOver {
                let result = ActionResult(action: action, success: takenOver.success, message: "The assistant handled “\(action.description)”.", verification: takenOver.verification == .verified ? .submitted : takenOver.verification)
                results.append(result)
                await onStepComplete(result)
                continue
            }
            // Typing or clicking after a failed or refused step could hit the wrong place.
            if stopped || (failed && action.actsOnScreen) {
                let result = ActionResult(action: action, success: false, message: "Skipped “\(action.description)”, because the step before it didn’t finish.")
                results.append(result)
                await onStepComplete(result)
                continue
            }
            var verdict = SafetyGuard.validate(action: action)
            if case .aiQuery(let request) = action, !request.hasPrefix("blocked:"), await LiveAgent.shared.isReady { verdict = SafetyGuard.validate(request: request) }
            switch verdict {
            case .blocked(let reason):
                let result = ActionResult(action: action, success: false,
                                          message: "⛔ Blocked — \(reason)")
                results.append(result)
                await onStepComplete(result)
                continue

            case .installPreview(let cmd, let source):
                let result = ActionResult(
                    action: action, success: false,
                    message: "🔒 Install Preview: '\(cmd)'. Source: \(source). " +
                             "Requires face auth + confirmation (not yet active)."
                )
                results.append(result)
                await onStepComplete(result)
                continue

            case .allowed:
                break
            }

            await onStepStart(action)
            let stepStarted = DispatchTime.now().uptimeNanoseconds
            PipelineTrace.current?.event("step_started")
            guard !Task.isCancelled else { break }
            let result: ActionResult
            if let actionRunner {
                result = await actionRunner(action)
            } else if case .aiQuery(let rest) = action, !results.isEmpty, await LiveAgent.shared.isReady {
                // A page needs a moment before there is anything to see.
                try? await Task.sleep(for: .milliseconds(results.last.map { Self.loads($0.action) } == true ? 700 : 200))
                let reply = await LiveAgent.shared.run(rest, of: Self.spoken, done: results.filter(\.success).map(\.action.description), failed: results.filter { !$0.success }.map(\.action.description))
                result = ActionResult(action: action, success: reply.success, message: reply.message, verification: reply.verification, assistantActed: reply.assistantActed)
            } else {
                let own = await runSingleAction(action)
                // Later steps may depend on one that was refused, so only a clean start is handed over.
                let reply = failed ? nil : await handedOver(action, own, done: results.map(\.action.description))
                if reply != nil { takenOver = reply }
                result = reply ?? own
            }
            guard !Task.isCancelled else { break }
            results.append(result)
            if !result.success { failed = true; stopped = stopped || action.actsOnScreen }
            PipelineTrace.current?.event("step_finished", fields: [
                "success": String(result.success), "verification": result.verification.rawValue,
                "duration_ms": String((DispatchTime.now().uptimeNanoseconds - stepStarted) / 1_000_000)
            ])
            await onStepComplete(result)
        }
        return results
    }

    /// In assistant mode, a direct command that found nothing goes to the assistant.
    private func handedOver(_ action: PlannedAction, _ result: ActionResult, done: [String]) async -> ActionResult? {
        let spoken = Self.spoken
        guard !spoken.isEmpty, !result.success, !Task.isCancelled, Self.foundNothing(action, result.message) else { return nil }
        let reply: ControllerResult? = await MainActor.run { LiveAgent.shared.isReady && !LiveAgent.shared.isBusy }
            ? LiveAgent.shared.run(spoken, afterFailed: action.description, because: result.message, done: done) : nil
        return reply.map { ActionResult(action: action, success: $0.success, message: $0.message, verification: $0.verification, assistantActed: $0.assistantActed) }
    }

    private static func loads(_ action: PlannedAction) -> Bool {
        switch action {
        case .openApp, .openURL, .openURLInBrowser, .searchWeb: true
        case .desktop(let command): command.op == .reload || command.op == .back || command.op == .forward
        default: false
        }
    }

    /// Refused, cancelled and half-done actions are never tried again.
    static func foundNothing(_ action: PlannedAction, _ message: String) -> Bool {
        switch action {
        case .openApp: message.hasPrefix("I couldn’t find an app")
        case .app(let command): command.op == "tabs.find" && (message.hasPrefix("I couldn’t find a match") || message.hasPrefix("Open Safari"))
        case .desktop(let command) where command.op == .openChat: message == "I couldn’t confirm the chat search." || message.hasPrefix("No matching chat")
        case .desktop(let command) where command.op.rawValue.hasPrefix("media."): message.hasPrefix("The player has no") || message.hasPrefix("I can’t find a video")
        case .mediaControl: message.hasPrefix("The player has no")
        case .desktop(let command): [.click, .point, .clickPointer, .typeText, .fillForm, .clearMarks, .markNumber, .markOutline, .openEntry, .openItems, .selectItems, .openLink, .closePanel, .closeNamedTab, .panelFolder, .threadOpen, .agentOpen, .threadNew, .threadWrite, .t3Git, .playMessage].contains(command.op) && message.hasPrefix("I can’t find ")
        default: false
        }
    }

    // MARK: - Single action runner

    private func runSingleAction(_ action: PlannedAction) async -> ActionResult {
        switch action {

        case .workspace(let command):
            let result = await ProjectWorkspaceController.shared.execute(command)
            return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)
        case .openApp(let name):
            let (running, front) = await MainActor.run { (FrontApp.running(named: name), FrontApp.shared.target) }
            let result = await appController.openAndWaitForLaunch(appName: name)
            if result.success { await Self.opened(name, was: running, front: front) }
            // "Open resume" may mean a file when no app has that name.
            if !result.success, !Task.isCancelled, AppController.applicationURL(AppAliasResolver.resolveSpoken(name)) == nil {
                if let shown = await ListPicker.openShown(name) {
                    return ActionResult(action: action, success: shown.success, message: shown.message, verification: shown.verification)
                }
                let files = await finderFiles()
                if let found = await files.open(named: name) {
                    return ActionResult(action: action, success: found.success, message: found.message, verification: found.verification)
                }
                let similar = AppController.similar(to: name)
                let missing = "I couldn’t find an app or file named ‘\(name)’." + (similar.isEmpty ? "" : " Did you mean \(similar.joined(separator: " or "))?")
                return ActionResult(action: action, success: false, message: missing)
            }
            return ActionResult(action: action, success: result.success,
                                message: result.message, verification: result.verification)

        case .closeApp(let name):
            let url = await MainActor.run { FrontApp.running(named: name)?.bundleURL }
            let result = await appController.close(appName: name)
            if result.success, let url {
                await MainActor.run {
                    UndoJournal.shared.record("closing \(url.deletingPathExtension().lastPathComponent)") {
                        (try? await NSWorkspace.shared.openApplication(at: url, configuration: .init())) != nil
                    }
                }
            }
            return ActionResult(action: action, success: result.success,
                                message: result.message, verification: result.verification)

        case .systemInfo(let infoAction):
            return await executeSystemInfo(infoAction)

        case .openURL(let url):
            return await shown(openURL(url), in: Self.browser(nil))

        case .openURLInBrowser(let url, let browser):
            return await shown(openURL(url, browser: browser), in: Self.browser(browser))

        case .searchWeb(let engine, let query):
            return await shown(executeSearchWeb(engine: engine, query: query, action: action), in: Self.browser(nil))

        case .openFolder(let path):
            let result = fileManager.openFolderResult(named: path)
            return await shown(ActionResult(action: action, success: result.success, message: result.message),
                               in: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))

        case .openLatestFile(let folder):
            return openLatestFile(inFolder: folder)

        case .mediaControl(let mediaAction):
            return await executeMediaAction(mediaAction)

        case .volumeControl(let volumeAction):
            let before = await volumeController.snapshot()
            let result = await volumeController.perform(volumeAction)
            if result.success { await restoreVolume(before) }
            return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)

        case .createFile(let name):
            let result = fileManager.createFileResult(named: name)
            if result.success { await created(name) }
            return ActionResult(action: action, success: result.success,
                                message: result.message, verification: .verified)

        case .createFolder(let name):
            let existed = Foundation.FileManager.default.fileExists(atPath: createdURL(name).path)
            let result = fileManager.createFolderResult(named: name)
            if result.success, !existed { await created(name) }
            return ActionResult(action: action, success: result.success,
                                message: result.message, verification: .verified)

        case .aiQuery(let query):
            if query.hasPrefix("blocked:") {
                return ActionResult(action: action, success: false,
                                    message: "⛔ " + query)
            }
            if await LiveAgent.shared.isReady {
                let result = await LiveAgent.shared.run(query)
                return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification, assistantActed: result.assistantActed)
            }
            return ActionResult(action: action, success: false,
                                message: "I can’t do that on my own. Turn on assistant mode and ask again.")

        case .installPreview(let pkg, let source):
            return ActionResult(action: action, success: false,
                                message: "🔒 Install blocked: '\(pkg)'. Source: \(source).")

        case .displayControl(let displayAction):
            let back = undoing(displayAction)
            let result = displayController.executeResult(displayAction)
            if result.success, let back {
                await MainActor.run { [displayController] in
                    UndoJournal.shared.record(back.title) { displayController.executeResult(back.action).success }
                }
            }
            return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)

        case .fileQuery(let query):
            return executeFileQuery(query, action: action)
        case .searchFiles(let request):
            let result = await finderFiles().present(request)
            return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)
        case .fileTask(let task):
            // A file that is on screen is meant before one somewhere else on the disk.
            if task.operation == .open, !task.usesSelection, !task.newest, task.request.date == .any, task.request.scopes.isEmpty,
               let shown = await ListPicker.openShown(task.request.query, kind: task.request.kind == .any ? "" : task.request.kind.rawValue.lowercased()) {
                return ActionResult(action: action, success: shown.success, message: shown.message, verification: shown.verification)
            }
            let result = await finderFiles().perform(task)
            return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)
        case .app(let command):
            let result = await AppCommands.perform(command)
            return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)
        case .desktop(let command):
            let result = await DesktopController.shared.perform(command)
            return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)
        case .fileResult(let selection):
            let controller = await searchController()
            let result = await controller.act(selection)
            return ActionResult(action: action, success: result.success, message: result.message)
        case .openSettings(let pane):
            let result = await pane.open()
            return ActionResult(action: action, success: result.success, message: result.message)
        }
    }

    /// Opening something worked when its app is in front.
    private func shown(_ result: ActionResult, in app: URL?) async -> ActionResult {
        guard result.success, let app else { return result }
        for _ in 0..<40 {
            if await MainActor.run(body: { NSWorkspace.shared.frontmostApplication?.bundleURL?.standardizedFileURL == app.standardizedFileURL }) {
                return ActionResult(action: result.action, success: true, message: result.message, verification: .verified)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return result
    }

    private static func browser(_ name: String?) -> URL? {
        name.map { AppController.applicationURL(AppAliasResolver.resolveSpoken($0)) } ?? NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
    }

    // MARK: - Undo

    /// Quits an app that was not open before, or goes back to the one that was in front.
    @MainActor private static func opened(_ name: String, was running: NSRunningApplication?, front: NSRunningApplication?) {
        if running == nil, let app = FrontApp.running(named: name) {
            let opened = ProcessInfo.processInfo.systemUptime
            return UndoJournal.shared.record("opening \(app.localizedName ?? name)") {
                // Someone may have started writing in it.
                if CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < ProcessInfo.processInfo.systemUptime - opened {
                    guard await ActionConfirmation.shared.ask("Quit \(app.localizedName ?? name)?", detail: "You may have unsaved work in it.", action: "Quit") else { return false }
                }
                app.terminate()
                return await UndoJournal.wait(4) { app.isTerminated }
            }
        }
        guard let front, front != running else { return }
        UndoJournal.shared.record("switching to \(running?.localizedName ?? name)", minor: true) { await UndoJournal.bringForward(front) }
    }

    @MainActor private func restoreVolume(_ before: SystemVolumeSnapshot) {
        let volume = volumeController
        UndoJournal.shared.record("changing the volume") {
            guard let output = before.output else { return false }
            var worked = before.level != nil || before.isMuted != nil
            if let level = before.level, before.canSetVolume {
                worked = await volume.perform(.setLevel(Int((level * 100).rounded())), expectedOutput: output).success
            }
            if let muted = before.isMuted, await volume.snapshot().isMuted != muted {
                worked = await volume.perform(muted ? .mute : .unmute, expectedOutput: output).success && worked
            }
            return worked
        }
    }

    private func undoing(_ action: DisplayAction) -> (title: String, action: DisplayAction)? {
        switch action {
        case .setBrightness, .increaseBrightness, .decreaseBrightness:
            displayController.getCurrentBrightness().map { ("changing the brightness", .setBrightness($0)) }
        case .setContrast, .increaseContrast, .decreaseContrast:
            displayController.getCurrentContrast().map { ("changing the contrast", .setContrast($0)) }
        case .setResolution, .listResolutions: nil
        }
    }

    private func createdURL(_ name: String) -> URL {
        fileManager.creationDirectory.appendingPathComponent(name.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    private func created(_ name: String) async {
        let url = createdURL(name)
        await MainActor.run { UndoJournal.shared.created(url) }
    }

    @MainActor private func searchController() -> FileSearchController {
        fileSearchController ?? .shared
    }

    @MainActor private func finderFiles() -> FinderFiles { FinderFiles(search: searchController()) }

    /// File exploration — answered locally from FileManager, never via a
    /// shell string, so a transcript can never inject a command.
    private func executeFileQuery(_ query: FileQuery, action: PlannedAction) -> ActionResult {
        guard let folder = FileExplorer.resolveFolder(query.folder) else {
            let supported = "Downloads, Documents, Desktop, Pictures, Movies or Music"
            return ActionResult(action: action, success: false,
                                message: "I don't know the folder '\(query.folder)'. Try \(supported).")
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            return ActionResult(action: action, success: false,
                                message: "\(folder.lastPathComponent) doesn't exist on this Mac.")
        }

        let result = FileExplorer.answer(op: query.op, folder: folder, ext: query.ext)

        if let target = result.open {
            guard !FileSearchController.runsCode(target) else {
                return ActionResult(action: action, success: false,
                                    message: "That file is \(target.lastPathComponent), which runs code. Open it yourself if you trust it.")
            }
            // NSWorkspace picks the right app — Preview for PDFs and images,
            // Keynote/PowerPoint for decks, QuickTime for video.
            guard NSWorkspace.shared.open(target) else {
                return ActionResult(action: action, success: false,
                                    message: "\(result.message) I couldn't open it though — no app claimed that file type.")
            }
        }

        return ActionResult(action: action, success: true, message: result.message, verification: result.open == nil ? .verified : .submitted)
    }

    private func executeSystemInfo(_ action: SystemInfoAction) async -> ActionResult {
        switch action {
        case .currentTime:
            let formatter = DateFormatter()
            formatter.dateStyle = .none
            formatter.timeStyle = .medium
            return ActionResult(action: .systemInfo(action), success: true, message: "Current time: \(formatter.string(from: Date()))", verification: .verified)

        case .currentDate:
            let formatter = DateFormatter()
            formatter.dateStyle = .full
            formatter.timeStyle = .none
            return ActionResult(action: .systemInfo(action), success: true, message: "Today's date: \(formatter.string(from: Date()))", verification: .verified)

        case .currentDay:
            let weekday = Calendar.current.component(.weekday, from: Date())
            let day = DateFormatter().weekdaySymbols[weekday - 1]
            return ActionResult(action: .systemInfo(action), success: true, message: "Today is \(day)", verification: .verified)

        case .currentMonth:
            let monthIdx = Calendar.current.component(.month, from: Date())
            let month = DateFormatter().monthSymbols[monthIdx - 1]
            return ActionResult(action: .systemInfo(action), success: true, message: "Current month: \(month)", verification: .verified)

        case .currentYear:
            let year = Calendar.current.component(.year, from: Date())
            return ActionResult(action: .systemInfo(action), success: true, message: "Current year: \(year)", verification: .verified)

        case .wifiStatus:
            let result = DesktopController.wifiStatus()
            return ActionResult(action: .systemInfo(action), success: result.success, message: result.message, verification: result.verification)

        case .bluetoothDevices:
            guard let output = await capture("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json"]),
                  let status = DesktopController.bluetoothStatus(Data(output.utf8)) else {
                return ActionResult(action: .systemInfo(action), success: false, message: "Unable to read Bluetooth")
            }
            return ActionResult(action: .systemInfo(action), success: true, message: status, verification: .verified)

        case .batteryStatus:
            guard let output = await capture("/usr/bin/pmset", ["-g", "batt"]) else {
                return ActionResult(action: .systemInfo(action), success: false, message: "Unable to read battery status")
            }
            return ActionResult(action: .systemInfo(action), success: true, message: DesktopController.batteryStatus(output), verification: .verified)

        case .systemVolume:
            let result = await volumeController.perform(nil)
            return ActionResult(action: .systemInfo(action), success: result.success, message: result.message, verification: .verified)

        case .displayBrightness:
            if let pct = displayController.getCurrentBrightness() {
                return ActionResult(action: .systemInfo(action), success: true, message: "Brightness is \(pct)%", verification: .verified)
            }
            return ActionResult(action: .systemInfo(action), success: false, message: "Unable to read brightness")

        case .displayContrast:
            if let pct = displayController.getCurrentContrast() {
                return ActionResult(action: .systemInfo(action), success: true, message: "Contrast is \(pct)%", verification: .verified)
            }
            return ActionResult(action: .systemInfo(action), success: true, message: "Contrast control needs an external monitor — built-in display has no contrast readout", verification: .verified)
        }
    }

    private func capture(_ path: String, _ arguments: [String]) async -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        guard let result = try? await process.runCapturingOutputAsync(timeout: 30), result.status == 0 else { return nil }
        return result.stdout
    }

    // MARK: - URL opener

    /// "https://brave Browser" parses as a URL but leads nowhere.
    static func isAddress(_ url: URL) -> Bool {
        if url.isFileURL { return true }
        guard let host = url.host(), !host.contains("%"), !host.contains(" ") else { return false }
        return host == "localhost" || host.contains(".") || host.contains(":")
    }

    private func openURL(_ url: String, browser: String? = nil) -> ActionResult {
        let scheme = URL(string: url)?.scheme?.lowercased()
        let normalized = ["http", "https", "file"].contains(scheme ?? "") ? url : "https://\(url)"
        guard let urlObj = URL(string: normalized), Self.isAddress(urlObj) else {
            return ActionResult(
                action: .openURL(url), success: false,
                message: "Invalid URL: \(url)"
            )
        }

        guard !urlObj.isFileURL || !FileSearchController.runsCode(urlObj) else {
            return ActionResult(action: .openURL(url), success: false, message: "Jarvis doesn’t open scripts or apps from a link.")
        }

        let resolvedBrowser = browser.map { AppAliasResolver.resolveSpoken($0) }
        let action: PlannedAction = resolvedBrowser.map {
            .openURLInBrowser(url: normalized, browser: $0)
        } ?? .openURL(url)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let resolvedBrowser {
            process.arguments = ["-a", resolvedBrowser, urlObj.absoluteString]
        } else {
            process.arguments = [urlObj.absoluteString]
        }

        do {
            guard try process.runWithTimeout(10) else {
                return ActionResult(action: action, success: false,
                                    message: "Failed to open URL: \(url) — timed out.")
            }
            let ok = process.terminationStatus == 0
            let target = resolvedBrowser.map { "\(normalized) in \($0)" } ?? normalized
            return ActionResult(action: action, success: ok,
                                message: ok ? "Opened: \(target)" : "Failed to open URL: \(url)")
        } catch {
            return ActionResult(action: action, success: false,
                                message: "URL open error: \(error.localizedDescription)")
        }
    }

    // MARK: - Search URL builder + opener

    static func searchURL(base: String, query: String) -> URL? {
        guard var parts = URLComponents(string: base), let key = parts.queryItems?.first?.name else { return nil }
        parts.queryItems = [URLQueryItem(name: key, value: query)]
        // Search servers decode query values as form data, where '+' is a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }

    /// The shop of the user's own country, with its prices.
    static func amazon(_ region: String?) -> String {
        let own = ["IN": "in", "GB": "co.uk", "DE": "de", "FR": "fr", "IT": "it", "ES": "es", "CA": "ca", "AU": "com.au", "JP": "co.jp", "NL": "nl", "BR": "com.br", "MX": "com.mx", "AE": "ae", "SG": "sg"]
        return "amazon." + (region.flatMap { own[$0] } ?? "com")
    }

    private func executeSearchWeb(engine: String, query: String, action: PlannedAction) -> ActionResult {
        // Map engine name → base search URL
        let engineURLs: [String: String] = [
            "google":      "https://www.google.com/search?q=",
            "youtube":     "https://www.youtube.com/results?search_query=",
            "reddit":      "https://www.reddit.com/search/?q=",
            "twitter":     "https://twitter.com/search?q=",
            "x":           "https://twitter.com/search?q=",
            "bing":        "https://www.bing.com/search?q=",
            "duckduckgo":  "https://duckduckgo.com/?q=",
            "amazon":      "https://www.\(Self.amazon(Locale.current.region?.identifier))/s?k=",
            "wikipedia":   "https://en.wikipedia.org/w/index.php?search=",
            "github":      "https://github.com/search?q=",
            "maps":        "https://www.google.com/maps/search/?query=",
            "google maps": "https://www.google.com/maps/search/?query=",
        ]

        let key = engine.lowercased()
        let baseURL = engineURLs[key] ?? "https://www.google.com/search?q="
        let engineLabel = engineURLs[key] != nil ? engine : "Google (fallback)"

        guard let url = Self.searchURL(base: baseURL, query: query) else {
            return ActionResult(action: action, success: false, message: "Could not build search URL.")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.absoluteString]

        do {
            guard try process.runWithTimeout(10) else {
                return ActionResult(
                    action: action,
                    success: false,
                    message: "Failed to open search URL — timed out"
                )
            }
            let ok = process.terminationStatus == 0
            return ActionResult(
                action: action,
                success: ok,
                message: ok
                    ? "Searching \(engineLabel) for '\(query)'"
                    : "Failed to open search URL"
            )
        } catch {
            return ActionResult(action: action, success: false,
                                message: "Search open error: \(error.localizedDescription)")
        }
    }

    // MARK: - Latest file opener

    private func openLatestFile(inFolder folderName: String) -> ActionResult {
        let fm   = Foundation.FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let folderAliases: [String: URL] = [
            "downloads": home.appendingPathComponent("Downloads"),
            "documents": home.appendingPathComponent("Documents"),
            "desktop":   home.appendingPathComponent("Desktop"),
        ]
        let folderURL = folderAliases[folderName.lowercased()]
            ?? home.appendingPathComponent(folderName)

        guard fm.fileExists(atPath: folderURL.path),
              let contents = try? fm.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: .skipsHiddenFiles
              ),
              let latest = contents.sorted(by: { a, b in
                  let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                  let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                  return da > db
              }).first
        else {
            return ActionResult(action: .openLatestFile(inFolder: folderName), success: false,
                                message: "No files found in '\(folderName)'.")
        }

        // The newest download may be a script or an app nobody meant to start.
        guard !FileSearchController.runsCode(latest) else {
            return ActionResult(action: .openLatestFile(inFolder: folderName), success: false,
                                message: "The latest file is \(latest.lastPathComponent), which runs code. Open it yourself if you trust it.")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [latest.path]
        do {
            guard try process.runWithTimeout(10) else {
                return ActionResult(action: .openLatestFile(inFolder: folderName), success: false,
                                    message: "Failed to open \(latest.lastPathComponent) — timed out.")
            }
            let ok = process.terminationStatus == 0
            return ActionResult(action: .openLatestFile(inFolder: folderName), success: ok,
                                message: ok ? "Opened latest file: \(latest.lastPathComponent)" : "Failed to open \(latest.lastPathComponent)")
        } catch {
            return ActionResult(action: .openLatestFile(inFolder: folderName), success: false,
                                message: "Open error: \(error.localizedDescription)")
        }
    }

    // MARK: - Native Spotify control

    private func executeMediaAction(_ action: MediaAction) async -> ActionResult {
        // "Pause" with a browser in front means the video there, if it has one.
        let page: PageMediaCommand? = switch action {
        case .play: .play
        case .pause: .pause
        case .nextTrack: .next
        case .previousTrack: .previous
        default: nil
        }
        if let page, await PageMedia.browserIsInFront, let result = await PageMedia.perform(page) {
            return ActionResult(action: .mediaControl(action), success: result.success, message: result.message, verification: result.verification)
        }
        emitSpotify("[Spotify][Native] \(action.description)")
        let result = await NativeSpotifyController().execute(action)
        emitSpotify("[Spotify][Native] \(result.message)")
        return ActionResult(action: .mediaControl(action), success: result.success, message: result.message, verification: result.verification)
    }

    private func emitSpotify(_ message: String) {
        onLog?(message)
        logWords("%@", message)
    }
}
