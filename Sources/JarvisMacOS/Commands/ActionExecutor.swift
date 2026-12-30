import Foundation
import AppKit

// MARK: - Action result

struct ActionResult {
    let action: PlannedAction
    let success: Bool
    let message: String
    let verification: EffectVerification
    init(action: PlannedAction, success: Bool, message: String, verification: EffectVerification? = nil) {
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
    private let ollamaClient: LLMGenerating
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

    init(ollamaClient: LLMGenerating = OllamaClient(),
         volumeController: VolumeController = .shared,
         fileSearchController: FileSearchController? = nil,
         actionRunner: ((PlannedAction) async -> ActionResult)? = nil) {
        self.ollamaClient = ollamaClient
        self.volumeController = volumeController
        self.fileSearchController = fileSearchController
        self.actionRunner = actionRunner
    }

    // MARK: - Public entry point

    /// Execute the plan and return per-step results.
    @discardableResult func execute(
        plan: [PlannedAction],
        onStepStart: @escaping @MainActor (PlannedAction) -> Void,
        onStepComplete: @escaping @MainActor (ActionResult) -> Void
    ) async -> [ActionResult] {
        var results: [ActionResult] = []
        var failed = false, stopped = false
        for action in plan {
            guard !Task.isCancelled else { break }
            // Typing or clicking after a failed or refused step could hit the wrong place.
            if stopped || (failed && action.actsOnScreen) {
                let result = ActionResult(action: action, success: false, message: "Skipped “\(action.description)”, because the step before it didn’t finish.")
                results.append(result)
                await onStepComplete(result)
                continue
            }
            switch SafetyGuard.validate(action: action) {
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
            } else {
                result = await runSingleAction(action)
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

    // MARK: - Single action runner

    private func runSingleAction(_ action: PlannedAction) async -> ActionResult {
        switch action {

        case .workspace(let command):
            let result = await ProjectWorkspaceController.shared.execute(command)
            return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)
        case .openApp(let name):
            let result = await appController.openAndWaitForLaunch(appName: name)
            // "Open resume" may mean a file when no app has that name.
            if !result.success, !Task.isCancelled, AppController.applicationURL(AppAliasResolver.resolveSpoken(name)) == nil {
                let files = await finderFiles()
                let found = await files.perform(FileTask(operation: .open, request: LocalSearchRequest(query: name)))
                let missing = "I couldn’t find an app or file named ‘\(name)’."
                return ActionResult(action: action, success: found.success, message: found.success ? found.message : missing, verification: found.verification)
            }
            return ActionResult(action: action, success: result.success,
                                message: result.message, verification: result.verification)

        case .closeApp(let name):
            let result = await appController.close(appName: name)
            return ActionResult(action: action, success: result.success,
                                message: result.message, verification: result.verification)

        case .systemInfo(let infoAction):
            return await executeSystemInfo(infoAction)

        case .openURL(let url):
            return openURL(url)

        case .openURLInBrowser(let url, let browser):
            return openURL(url, browser: browser)

        case .searchWeb(let engine, let query):
            return executeSearchWeb(engine: engine, query: query, action: action)

        case .openFolder(let path):
            let result = fileManager.openFolderResult(named: path)
            return ActionResult(action: action, success: result.success,
                                message: result.message)

        case .openLatestFile(let folder):
            return openLatestFile(inFolder: folder)

        case .mediaControl(let mediaAction):
            return await executeMediaAction(mediaAction)

        case .volumeControl(let volumeAction):
            let result = await volumeController.perform(volumeAction)
            return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)

        case .createFile(let name):
            let result = fileManager.createFileResult(named: name)
            return ActionResult(action: action, success: result.success,
                                message: result.message)

        case .createFolder(let name):
            let result = fileManager.createFolderResult(named: name)
            return ActionResult(action: action, success: result.success,
                                message: result.message)

        case .aiQuery(let query):
            if query.hasPrefix("blocked:") {
                return ActionResult(action: action, success: false,
                                    message: "⛔ " + query)
            }
            if await LiveAgent.shared.isReady {
                let result = await LiveAgent.shared.run(query)
                return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)
            }
            let response: String
            if let client = ollamaClient as? OllamaClient {
                response = await client.generateConversation(prompt: query)
            } else {
                response = await ollamaClient.generate(prompt: query)
            }
            guard !OllamaClient.isFailure(response) else {
                // The transport diagnostic stays in the log; the card gets a
                // sentence a person can act on (and never speaks reqwest text).
                NSLog("[AI] Local model unavailable — %@", response)
                return ActionResult(action: action, success: false,
                                    message: OllamaClient.userMessage(for: response))
            }
            return ActionResult(action: action, success: true, message: response)

        case .installPreview(let pkg, let source):
            return ActionResult(action: action, success: false,
                                message: "🔒 Install blocked: '\(pkg)'. Source: \(source).")

        case .displayControl(let displayAction):
            let result = displayController.executeResult(displayAction)
            return ActionResult(action: action, success: result.success, message: result.message)

        case .fileQuery(let query):
            return executeFileQuery(query, action: action)
        case .searchFiles(let request):
            let result = await finderFiles().present(request)
            return ActionResult(action: action, success: result.success, message: result.message, verification: result.verification)
        case .fileTask(let task):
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
            // NSWorkspace picks the right app — Preview for PDFs and images,
            // Keynote/PowerPoint for decks, QuickTime for video.
            guard NSWorkspace.shared.open(target) else {
                return ActionResult(action: action, success: false,
                                    message: "\(result.message) I couldn't open it though — no app claimed that file type.")
            }
        }

        return ActionResult(action: action, success: true, message: result.message)
    }

    private func executeSystemInfo(_ action: SystemInfoAction) async -> ActionResult {
        switch action {
        case .currentTime:
            let formatter = DateFormatter()
            formatter.dateStyle = .none
            formatter.timeStyle = .medium
            return ActionResult(action: .systemInfo(action), success: true, message: "Current time: \(formatter.string(from: Date()))")

        case .currentDate:
            let formatter = DateFormatter()
            formatter.dateStyle = .full
            formatter.timeStyle = .none
            return ActionResult(action: .systemInfo(action), success: true, message: "Today's date: \(formatter.string(from: Date()))")

        case .currentDay:
            let weekday = Calendar.current.component(.weekday, from: Date())
            let day = DateFormatter().weekdaySymbols[weekday - 1]
            return ActionResult(action: .systemInfo(action), success: true, message: "Today is \(day)")

        case .currentMonth:
            let monthIdx = Calendar.current.component(.month, from: Date())
            let month = DateFormatter().monthSymbols[monthIdx - 1]
            return ActionResult(action: .systemInfo(action), success: true, message: "Current month: \(month)")

        case .currentYear:
            let year = Calendar.current.component(.year, from: Date())
            return ActionResult(action: .systemInfo(action), success: true, message: "Current year: \(year)")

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
            return ActionResult(action: .systemInfo(action), success: result.success, message: result.message)

        case .displayBrightness:
            if let pct = displayController.getCurrentBrightness() {
                return ActionResult(action: .systemInfo(action), success: true, message: "Brightness is \(pct)%")
            }
            return ActionResult(action: .systemInfo(action), success: false, message: "Unable to read brightness")

        case .displayContrast:
            if let pct = displayController.getCurrentContrast() {
                return ActionResult(action: .systemInfo(action), success: true, message: "Contrast is \(pct)%")
            }
            return ActionResult(action: .systemInfo(action), success: true, message: "Contrast control needs an external monitor — built-in display has no contrast readout")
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

    private func openURL(_ url: String, browser: String? = nil) -> ActionResult {
        let scheme = URL(string: url)?.scheme?.lowercased()
        let normalized = ["http", "https", "file"].contains(scheme ?? "") ? url : "https://\(url)"
        guard let urlObj = URL(string: normalized) else {
            return ActionResult(
                action: .openURL(url), success: false,
                message: "Invalid URL: \(url)"
            )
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
            "amazon":      "https://www.amazon.com/s?k=",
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
        NSLog("%@", message)
    }
}
