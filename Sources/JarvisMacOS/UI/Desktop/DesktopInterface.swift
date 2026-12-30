import AppKit
import AVFoundation
import Combine
import SwiftUI

struct DesktopCommandResult {
    let id: UUID
    let command: String
    let outcome: String
    let message: String
    let steps: [Step]
    let milliseconds: Int

    struct Step {
        /// `sent` ran, but its effect could not be checked. `skipped` never ran; `unknown` ran without its own result.
        enum State: String { case done, sent, failed, skipped, unknown }
        let title: String
        var state: State = .skipped
        var message = ""
    }

    var isChecked: Bool { !steps.contains { $0.state == .sent } }

    var values: [String: Any] {
        ["id": id.uuidString, "command": command, "outcome": outcome, "message": message, "ms": milliseconds,
         "steps": steps.map { ["title": $0.title, "state": $0.state.rawValue, "message": $0.message] }]
    }
}

struct DesktopInterface: NSViewRepresentable {
    let appState: AppState

    func makeCoordinator() -> DesktopSession { DesktopSession(app: appState) }
    func makeNSView(context: Context) -> DesktopWebView { context.coordinator.makeView() }
    func updateNSView(_ view: DesktopWebView, context: Context) {}
}

@MainActor
final class DesktopSession {
    private let app: AppState
    private let appearance = AppAppearance.shared
    private let dictation = DictationController.shared
    private let speechModels = SpeechModels.shared
    private let search = FileSearchController.shared
    private let fileLocations = FileSearchLocationStore.shared
    private let projects = ProjectLocationStore.shared
    private let model = IntentModelSetup.shared
    private let login = LaunchAtLoginController()
    private let sound = SystemSoundModel()
    private let recovery = DisplayRecovery.shared
    private let setupActions: SetupActions
    private var guide = CommandLine.arguments.contains("--test-mode") ? SetupGuide(isOpen: false) : SetupGuide(defaults: .standard)
    private var subscriptions: Set<AnyCancellable> = []
    private var ready = false
    private var visible = false
    private var lastState: Data?
    private var sessionResults: [DesktopCommandResult] = []
    private weak var view: DesktopWebView?

    init(app: AppState) {
        self.app = app
        setupActions = SetupActions(app: app, model: model)
    }

    func makeView() -> DesktopWebView {
        let web = DesktopWebView(document: "index", transparent: true)
        view = web
        web.handle = { [weak self] action, arguments in
            guard let self else { throw DesktopUIError("The window has closed.") }
            return try await self.receive(action, arguments)
        }
        web.onLoad = { [weak self] in self?.pageLoaded() }
        web.onVisibility = { [weak self] visible in
            guard let self else { return }
            self.visible = visible
            self.view?.deliver("visibility", visible)
            if visible {
                self.login.refresh()
                self.pushState(force: true)
                Task { await self.sound.refresh() }
            }
        }
        observeState()
        search.presentResultsInDesktop = { [weak self] in
            guard let self, self.ready, NSApp.isActive, self.view?.window?.isKeyWindow == true else { return false }
            self.view?.deliver("openSearch", self.search.desktopDraft)
            return true
        }
        FloatPanel.presentInDesktop = { [weak self] values in
            guard let self, self.ready, NSApp.isActive, self.view?.window?.isKeyWindow == true else { return false }
            self.view?.deliver("answer", values)
            return true
        }
        return web
    }

    private func observeState() {
        Publishers.MergeMany([
            app.objectWillChange, app.appNotes.objectWillChange, dictation.objectWillChange, fileLocations.objectWillChange,
            projects.objectWillChange, model.objectWillChange, login.objectWillChange, sound.objectWillChange,
            CommandTestHarness.shared.objectWillChange, recovery.objectWillChange, setupActions.objectWillChange,
            LiveControl.shared.objectWillChange, LiveAgent.shared.objectWillChange
        ])
        .throttle(for: .milliseconds(100), scheduler: DispatchQueue.main, latest: true)
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.pushState() }
        .store(in: &subscriptions)

        app.popupManager.$isVisible
            .filter { $0 }.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.view?.deliver("toast", self.app.popupManager.message)
            }.store(in: &subscriptions)

        app.audioTelemetry.$normalized
            .throttle(for: .milliseconds(70), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] level in
                guard let self, self.ready, self.visible else { return }
                self.view?.deliver("meter", level)
            }.store(in: &subscriptions)
        app.$activeSection.dropFirst().removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] section in
                guard let self, self.ready else { return }
                self.view?.deliver("navigate", self.navigation(section))
            }.store(in: &subscriptions)
        app.$expandedSettingsGroup.dropFirst().removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] group in
                guard let self, self.ready, self.app.activeSection == .system, let group else { return }
                let groups: [GeneralSettingsGroup: String] = [.projects: "files", .services: "services", .display: "display", .advanced: "safeguards"]
                if let key = groups[group] { self.view?.deliver("settingsGroup", key) }
            }.store(in: &subscriptions)
        speechModels.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.pushState() }
            .store(in: &subscriptions)
        app.commandResults.sink { [weak self] result in self?.recordResult(result) }
            .store(in: &subscriptions)
        search.objectWillChange.debounce(for: .milliseconds(30), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                guard let self, self.ready else { return }
                if self.search.hasContext { self.view?.deliver("search", self.search.desktopSearchValues) }
                else { self.view?.deliver("closeSearch") }
            }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.login.refresh()
                self.pushState(force: true)
                Task { await self.sound.refresh() }
            }.store(in: &subscriptions)
    }

    private func pageLoaded() {
        guard ready else { return }
        view?.deliver("appearance", appearance.desktopValues)
        view?.deliver("visibility", visible)
        pushState(force: true)
    }

    private func recordResult(_ result: DesktopCommandResult) {
        sessionResults.append(result)
        if sessionResults.count > 50 { sessionResults.removeFirst(sessionResults.count - 50) }
        if ready { view?.deliver("result", result.values) }
        if ready, visible { view?.deliver("activityChanged") }
        Task { await sound.refresh() }
    }

    private func pushState(force: Bool = false) {
        guard ready, visible || force else { return }
        let data = snapshot()
        guard let encoded = try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys]),
              force || lastState != encoded else { return }
        lastState = encoded
        view?.deliverState(encoded)
    }

    private func navigation(_ section: RailSection) -> [String: String] {
        switch section {
        case .system: return ["section": "settings", "tab": "general"]
        case .setup: return ["section": "settings", "tab": "setup"]
        case .about: return ["section": "settings", "tab": "about"]
        case .insights: return ["section": "activity"]
        case .voice: return ["section": "voice", "tab": app.voiceSettingsTab.rawValue.lowercased()]
        default: return ["section": section.rawValue]
        }
    }

    private func snapshot() -> [String: Any] {
        let preferences: [String: Any] = [
            "handsFree": app.voiceModeEnabled,
            "spoken": app.voiceResponseEnabled, "rust": app.useRustPipeline, "liveControl": LiveControl.shared.isEnabled, "alwaysSee": UserDefaults.standard.bool(forKey: ControlTools.sightKey), "login": login.isEnabled,
            "format": dictation.aiFormattingEnabled, "paste": dictation.insertAtCursorEnabled,
            "original": dictation.copyOriginalEnabled, "recordLimit": dictation.recordingLimitMinutes,
            "resultDuration": dictation.cardDismissSeconds, "eventLog": app.eventLoggingEnabled,
            "dictationLog": app.dictationDevLogEnabled, "timeout": app.sessionTimeoutSeconds, "assistantWindow": app.assistantWindowMinutes,
            "shortcutEngine": ShortcutSpeechModel.selected.rawValue,
            "modelIdle": dictation.modelIdleMinutes,
            "helperMode": app.backendMode.rawValue, "memoryLimit": app.memoryLimitGB,
            "locale": UserDefaults.standard.string(forKey: "jarvis.liveSpeech.locale") ?? "en-IN"
        ]
        let mode = LiveAgent.shared.isEnabled, live = app.isLiveListening && !mode
        let title: String
        let subtitle: String
        if mode {
            title = app.assistantState == .processing || app.assistantState == .executing ? app.assistantState.rawValue : "Assistant mode"
            subtitle = "Just talk. You don’t need to say “Jarvis”."
        } else if live && !app.voiceModeEnabled {
            title = "Listening"
            subtitle = "Turn on hands-free mode in Assistant behavior."
        } else {
            title = app.assistantState == .idle ? "Ready for a command" : app.assistantState.rawValue
            subtitle = live ? "Say “Jarvis” followed by a command." : "Run a command, find a file, or dictate at your cursor."
        }
        let assistant: [String: Any] = [
            "live": live, "mode": mode, "mic": app.micActive, "liveEngine": "apple",
            "handsFree": app.voiceModeEnabled,
            "working": app.assistantState == .processing || app.assistantState == .executing,
            "error": app.microphoneError != nil,
            "title": title,
            "subtitle": app.microphoneError ?? subtitle,
            "footer": mode ? "Assistant mode · microphone on" : live ? "Live listening · microphone on"
                : app.micActive ? "Microphone on" : "Standby · microphone off"
        ]
        let modelValues: [String: Any] = [
            "installed": model.installedVersion ?? "", "latest": model.latestVersion ?? "",
            "message": [model.message, model.runtimeWarning].compactMap { $0 }.joined(separator: " · "),
            "damaged": model.runtimeWarning != nil,
            "busy": model.isBusy, "downloading": model.isDownloading,
            "update": model.updateAvailable, "progress": Int(model.progress * 100)
        ]
        let microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let microphone = microphoneStatus == .authorized
        let accessibility = AXIsProcessTrusted()
        let alternativeModels = speechModels.values
        let shortcut = ShortcutSpeechModel.selected
        let shortcutReady = alternativeModels.contains {
            $0["id"] as? String == shortcut.rawValue && $0["installed"] as? Bool == true
        }
        let setup: [String: Any] = [
            "guide": ["open": guide.isOpen, "step": guide.step.rawValue,
                      "canContinue": guide.canContinue(microphone: microphone, model: shortcutReady)],
            "microphoneAsked": microphoneStatus != .notDetermined,
            "screen": guide.isOpen && guide.step == .access && ScreenPicture.isAllowed,
            "recordingCommand": dictation.mode == .action && dictation.phase == .Recording,
            "microphone": microphone ? "Ready" : "Set up",
            "accessibility": accessibility ? "Ready" : "Set up",
            "helper": app.backendStatus,
            "spotify": app.spotifyNativeAvailable ? "Available" : "Optional",
            "ollama": app.ollamaReachable && app.ollamaModelInstalled ? "Ready" : "Set up",
            "essentials": [microphone, shortcutReady].filter { $0 }.count,
            "speechModels": alternativeModels,
            "details": setupActions.values
        ]
        let build = DiagnosticBuild.current
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        let buildValues = ["buildVersion": version, "buildRevision": build.revision,
                           "buildBinary": String(build.executableUUID.prefix(8)), "buildArchitecture": "arm64"]
        let level: Any = sound.snapshot?.level.map { Int(($0 * 100).rounded()) as Any } ?? NSNull()
        let volume: [String: Any] = ["level": level, "writable": sound.snapshot?.canSetVolume == true,
                                     "output": sound.snapshot?.output?.name ?? "", "muted": sound.snapshot?.isMuted == true,
                                     "canMute": (sound.snapshot?.isMuted == true ? sound.snapshot?.canUnmute : sound.snapshot?.canMute) == true,
                                     "detail": sound.snapshot?.detail ?? ""]
        let display: [String: Any] = ["brightness": app.currentBrightness, "contrast": app.currentContrast,
                                      "profile": app.displayProfileName, "restoring": recovery.isRestoring,
                                      "status": recovery.status, "shortcut": recovery.shortcutRegistered]
        return [
            "nav": navigation(app.activeSection),
            "preferences": preferences,
            "assistant": assistant,
            "agents": AgentKind.allCases.map { agentValues($0) },
            "model": modelValues, "setup": setup, "build": buildValues, "volume": volume, "display": display,
            "testRunning": CommandTestHarness.shared.isRunning,
            "dictation": ["formatted": dictation.lastPolished.isEmpty ? dictation.lastOriginal : dictation.lastPolished,
                          "original": dictation.copyOriginalEnabled ? dictation.lastOriginal : ""],
            "recent": app.recentCommands, "logCount": app.logs.count, "history": Array(app.logs.suffix(35).reversed()),
            "appNotes": app.appNotes.notes.map { ["app": $0.app, "text": $0.text] },
            "folders": folders(), "routines": app.automations.map(routineValues), "actionTypes": actionTypes()
        ]
    }

    private func folders() -> [[String: Any]] {
        let standard: [[String: Any]] = ["Downloads", "Desktop", "Documents"].map { ["name": $0, "path": $0, "custom": false] }
        let custom: [[String: Any]] = projects.locations.map {
            ["id": $0.id.uuidString, "name": $0.name, "path": $0.url().path, "custom": true, "kind": $0.isRoot ? "root" : "alias"]
        } + fileLocations.locations.map {
            ["id": $0.id.uuidString, "name": $0.name, "path": $0.path, "custom": true, "kind": "search"]
        }
        return custom + standard
    }

    private func actionTypes() -> [[String: Any]] {
        AutomationActionType.allCases.map {
            ["type": $0.rawValue, "title": $0.displayName, "placeholder": $0.placeholder,
             "requiresValue": $0.requiresValue, "selectable": AutomationActionType.selectableCases.contains($0)]
        }
    }

    private func routineValues(_ routine: VoiceAutomation) -> [String: Any] {
        [
            "id": routine.id.uuidString, "trigger": routine.keyword, "offPhrase": routine.offKeyword ?? "",
            "enabled": routine.isDisabled != true,
            "actions": routine.actions.map { ["id": $0.id.uuidString, "type": $0.type.rawValue,
                                             "target": $0.value, "requires": $0.requiresPreviousSuccess] }
        ]
    }

    private func receive(_ action: String, _ args: [String: Any]) async throws -> Any? {
        let key = args["key"] as? String ?? ""
        let value = args["value"]
        switch action {
        case "ready":
            ready = true
            Task { await model.refreshInstallation(); await sound.refresh() }
            return ["appearance": appearance.desktopValues, "state": snapshot(), "results": sessionResults.map(\.values),
                    "search": FileSearchController.desktopSearchControls]
        case "navigate":
            let section = args["section"] as? String ?? ""
            switch section {
            case "settings":
                switch args["tab"] as? String {
                case "setup": app.activeSection = .setup
                case "about": app.activeSection = .about
                default: app.activeSection = .system
                }
            case "voice":
                app.voiceSettingsTab = VoiceSettingsTab(rawValue: (args["tab"] as? String ?? "").capitalized) ?? .recognition
                app.activeSection = .voice
            case "activity": app.activeSection = .insights
            default:
                if let selected = RailSection(rawValue: section) { app.activeSection = selected }
            }
        case "command":
            guard let input = args["text"] as? String, input.utf8.count <= 4096 else {
                throw DesktopUIError("Enter a supported command of up to 4,096 bytes.")
            }
            if app.recoverDisplayIfRequested(input) { return "recovery" }
            guard let command = CommandValidator.validate(input) else {
                throw DesktopUIError("Enter a supported command of up to 4,096 bytes.")
            }
            let id = (args["id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
            app.appendLog("[Typed] Received: '\(command)'")
            guard app.enqueueTypedCommand(command, deliveryID: id) else {
                throw DesktopUIError("Jarvis already has too many commands queued.")
            }
            return "queued"
        case "formatText":
            guard let text = args["text"] as? String, !text.isEmpty, text.utf8.count <= 4096 else {
                throw DesktopUIError("Enter text to format, up to 4,096 bytes.")
            }
            let rules = TranscriptFormatter.format(text)
            let directive = TranscriptFormatter.listDirective(for: text)
            if dictation.aiFormattingEnabled, TranscriptFormatter.shouldUseLLM(rules, directive: directive) {
                return await DictationPolisher.polish(rulesOutput: rules, directive: directive).text
            }
            return rules.text
        case "newSession":
            sessionResults.removeAll()
            app.resetDesktopSession()
        case "live":
            // One mode at a time. Live listening goes back to needing "Jarvis".
            app.endAssistantMode()
            if args["enabled"] as? Bool == true {
                app.noteManualMicStart()
                await app.startMicrophone()
                if app.isLiveListening, !app.voiceModeEnabled { app.toggleVoiceMode() }
            } else {
                app.stopMicrophone()
            }
        case "assistantMode":
            if args["enabled"] as? Bool == true {
                let result = await app.startAssistantMode()
                if !result.success { view?.deliver("toast", result.message) }
            } else { app.endAssistantMode() }
        case "handsFree":
            setPreference("handsFree", args["enabled"])
        case "window":
            guard let window = view?.window else { return nil }
            switch args["operation"] as? String {
            case "close": window.performClose(nil)
            case "minimize": window.miniaturize(nil)
            case "zoom": window.zoom(nil)
            default: break
            }
        case "correction":
            guard let heard = args["heard"] as? String, !heard.isEmpty, heard.utf8.count <= 4096,
                  let intended = args["intended"] as? String, !intended.isEmpty, intended.utf8.count <= 4096 else {
                throw DesktopUIError("Enter a correction of up to 4,096 bytes.")
            }
            let cause = (args["cause"] as? String).flatMap(CommandCorrection.Cause.init(rawValue:)) ?? .unknown
            let requestID = (args["requestID"] as? String).flatMap(UUID.init(uuidString:))
            try await CommandCorrection(requestID: requestID, heard: heard, intended: intended, cause: cause).save()
            return true
        case "record":
            PillShortcutCoordinator.shared.press(args["mode"] as? String == "command" ? .action : .dictate)
        case "copy":
            guard let text = args["text"] as? String, !text.isEmpty, text.utf8.count <= 1_000_000 else { return false }
            let copied = copy(text)
            if copied { app.statsRecorder.recordCopy(chars: text.count) }
            return copied
        case "openLogs": NSWorkspace.shared.open(CrashDiagnostics.shared.directory)
        case "copyDiagnostics":
            if copy(CrashDiagnostics.shared.summary) { view?.deliver("toast", "Copied diagnostics summary.") }
        case "volume":
            if let level = args["level"] as? Int {
                await sound.apply(.setLevel(min(100, max(0, level))), to: sound.snapshot?.output)
                if let result = sound.lastResult, !result.success { view?.deliver("toast", result.message) }
            }
        case "setting": setPreference(key, value)
        case "agent": setAgent(args)
        case "agentModels": if app.presentsUI { LiveAgent.shared.refreshCatalog() }
        case "appearance":
            setAppearance(key, value)
            return appearance.desktopValues
        case "resetAppearance":
            appearance.reset()
            return appearance.desktopValues
        case "advancedSearch": search.showAdvancedSearch()
        case "searchState", "search", "closeSearch", "cancelSearch", "selectFile", "fileAction":
            return try await search.handleDesktopSearch(action, args)
        case "saveRoutine", "deleteRoutine", "toggleRoutine", "runRoutine":
            try await changeRoutine(action, args)
            pushState()
            return true
        case "checkModel": model.checkForUpdates()
        case "installModel": model.installLatest()
        case "installSpeechModel":
            try speechModels.install(args["id"] as? String ?? "", select: args["select"] as? Bool == true)
        case "cancelSpeechModel": speechModels.cancel(args["id"] as? String ?? "")
        case "cancelModel": model.cancel()
        case "addAppNote", "removeAppNote":
            guard let name = args["app"] as? String, let text = args["text"] as? String else { throw DesktopUIError("Enter an app and a note.") }
            let result = action == "addAppNote"
                ? app.appNotes.perform(DesktopCommand(op: .noteAdd, target: text, place: name))
                : app.appNotes.remove(app: name, text: text)
            guard result.success else { throw DesktopUIError(result.message) }
            pushState(force: true)
            return true
        case "chooseFolder":
            switch args["kind"] as? String {
            case "project": projects.choose(isRoot: true)
            case "alias": projects.choose(isRoot: false)
            default: fileLocations.chooseFolder()
            }
        case "renameFolder", "removeFolder":
            guard let id = (args["id"] as? String).flatMap(UUID.init(uuidString:)) else { throw DesktopUIError("Choose a folder.") }
            if action == "removeFolder" {
                projects.locations.removeAll { $0.id == id }
                fileLocations.locations.removeAll { $0.id == id }
            } else {
                let name = (args["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name.count <= 128 else { throw DesktopUIError("Enter a name of up to 128 characters.") }
                if let index = projects.locations.firstIndex(where: { $0.id == id }) { projects.locations[index].name = name }
                if let index = fileLocations.locations.firstIndex(where: { $0.id == id }) { fileLocations.locations[index].name = name }
            }
        case "brightness", "contrast":
            guard let level = args["level"] as? Int, (0...100).contains(level) else { throw DesktopUIError("Choose a level from 0 to 100.") }
            if action == "brightness" { app.setBrightnessUI(level) } else { app.setContrastUI(level) }
        case "displayOpened":
            app.refreshBrightness(); app.refreshContrast()
            await sound.refresh()
        case "mute":
            await sound.apply(args["muted"] as? Bool == true ? .mute : .unmute, to: sound.snapshot?.output)
            if let result = sound.lastResult, !result.success { view?.deliver("toast", result.message) }
        case "soundSettings": _ = SystemSettingsPane.sound.open()
        case "restoreDisplay": recovery.restore()
        case "checkSetup": break // Push a fresh snapshot while System Settings is open.
        case "guide":
            let action = args["move"] as? String ?? ""
            let wasDone = guide.step == .done
            guide.move(action, microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                       model: (try? speechModels.runtime(ShortcutSpeechModel.selected.rawValue)) != nil)
            guide.save(to: .standard)
            if wasDone && action == "next" && !guide.isOpen { app.setupCompleted = true }
        case "setupOpened": await setupActions.prepare(args["topic"] as? String ?? "")
        case "setupAction":
            let fields = (args["fields"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
            guard fields.values.allSatisfy({ $0.utf8.count <= 1024 }) else { throw DesktopUIError("That value is too long.") }
            try await setupActions.perform(args["topic"] as? String ?? "", args["operation"] as? String ?? "", fields)
        case "activity": return await activity(args["range"] as? String ?? "week")
        case "openRunner": await CommandTestHarness.shared.start(app: app)
        case "stopRunner": CommandTestHarness.shared.stop()
        case "testIntent":
            guard let input = args["text"] as? String, !input.isEmpty, input.utf8.count <= 4096 else {
                throw DesktopUIError("Enter a command of up to 4,096 bytes.")
            }
            return try await testIntent(input)
        default: throw DesktopUIError("Unknown Jarvis action.")
        }
        pushState()
        return nil
    }

    private func agentValues(_ kind: AgentKind) -> [String: Any] {
        let agent = LiveAgent.shared
        return ["id": kind.rawValue, "name": kind.name, "recipient": kind.recipient, "installed": kind.executable != nil,
                "signedIn": agent.signInStatus[kind] as Any? ?? NSNull(), "chosen": agent.kind == kind,
                "loading": agent.loading.contains(kind), "problem": agent.problems[kind] ?? "",
                "models": (agent.catalog[kind] ?? []).map { ["id": $0.id, "name": $0.name] },
                "model": agent.model(for: kind), "efforts": agent.efforts(for: kind), "effort": agent.effort(for: kind)]
    }

    private func setAgent(_ args: [String: Any]) {
        guard let kind = AgentKind(rawValue: args["id"] as? String ?? "") else { return }
        let agent = LiveAgent.shared
        if let model = args["model"] as? String, model.isEmpty || agent.catalog[kind]?.contains(where: { $0.id == model }) == true {
            agent.setModel(model, for: kind)
        } else if let effort = args["effort"] as? String, agent.efforts(for: kind).contains(effort) {
            agent.setModel(agent.model(for: kind), effort: effort, for: kind)
        } else if args["use"] as? Bool == true {
            let result = agent.choose(kind)
            if !result.success { view?.deliver("toast", result.message) }
        }
    }

    private func setPreference(_ key: String, _ value: Any?) {
        if let enabled = value as? Bool {
            switch key {
            case "spoken": app.voiceResponseEnabled = enabled
            case "alwaysSee": UserDefaults.standard.set(enabled, forKey: ControlTools.sightKey)
            case "liveControl":
                let result = LiveControl.shared.setEnabled(enabled)
                if !result.success { view?.deliver("toast", result.message); pushState(force: true) }
            case "handsFree":
                if app.voiceModeEnabled != enabled { app.toggleVoiceMode() }
            case "rust": app.useRustPipeline = enabled
            case "login":
                login.setEnabled(enabled)
                if let error = login.errorText { view?.deliver("toast", error) }
                if login.requiresApproval { login.openLoginItemsSettings() }
            case "format": dictation.aiFormattingEnabled = enabled
            case "paste": dictation.insertAtCursorEnabled = enabled
            case "original": dictation.copyOriginalEnabled = enabled
            case "eventLog": app.eventLoggingEnabled = enabled
            case "dictationLog": app.dictationDevLogEnabled = enabled
            default: break
            }
        }
        guard let text = value as? String else { return }
        switch key {
        case "helperMode": if let mode = BackendMode(rawValue: text) { app.backendMode = mode }
        case "memoryLimit": if let limit = Int(text), [0, 2, 4, 6, 8].contains(limit) { app.memoryLimitGB = limit }
        case "shortcutEngine":
            if ShortcutSpeechModel(rawValue: text) != nil,
               (try? speechModels.runtime(text)) != nil {
                UserDefaults.standard.set(text, forKey: "jarvis.shortcutSpeech.engine")
            }
        case "modelIdle":
            if let minutes = Int(text) { dictation.updateModelIdleTimeout(minutes: minutes) }
        case "locale":
            if !text.isEmpty && text.count <= 32 { UserDefaults.standard.set(text, forKey: "jarvis.liveSpeech.locale") }
        case "recordLimit": if let n = Int(text) { dictation.recordingLimitMinutes = min(60, max(1, n)) }
        case "resultDuration": if let n = Int(text) { dictation.cardDismissSeconds = min(10, max(1, n)) }
        case "timeout": if let n = Int(text) { app.sessionTimeoutSeconds = min(600, max(1, n)) }
        case "assistantWindow": if let n = Int(text) { app.assistantWindowMinutes = min(30, max(1, n)) }
        default: break
        }
    }

    private func setAppearance(_ key: String, _ value: Any?) {
        if key == "motion", let enabled = value as? Bool { appearance.animateOrb = enabled }
        guard let text = value as? String else { return }
        switch key {
        case "accent": if let accent = AccentTheme(rawValue: text) { appearance.accent = accent }
        case "orb": if let orb = AssistantOrbStyle(rawValue: text) { appearance.orbStyle = orb }
        case "glass": if let percent = Double(text) { appearance.glassOpacity = percent / 100 }
        case "contrast": if let percent = Double(text) { appearance.borderContrast = percent / 100 }
        case "scale":
            let sizes: [String: InterfaceTextSize] = ["0.86": .extraSmall, "0.93": .small, "1": .standard, "1.08": .large, "1.16": .extraLarge]
            if let size = sizes[text] { appearance.textSize = size }
        default: break
        }
    }

    private func copy(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

    private func confirm(_ title: String, message: String, action: String) async -> Bool {
        guard let window = view?.window else { return false }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: action)
        return await alert.beginSheetModal(for: window) == .alertSecondButtonReturn
    }

    private func changeRoutine(_ operation: String, _ args: [String: Any]) async throws {
        let idText = args["id"] as? String ?? ""
        let id = UUID(uuidString: idText)
        let existing = app.automations.first(where: { $0.id == id })
        if operation == "saveRoutine" {
            guard idText.isEmpty || existing != nil,
                  let trigger = args["trigger"] as? String, !trigger.isEmpty, trigger.count <= 256,
                  let off = args["off"] as? String, off.count <= 256,
                  let rows = args["actions"] as? [[String: Any]], (1...100).contains(rows.count) else {
                throw DesktopUIError("Enter a trigger phrase and at least one action.")
            }
            guard !app.automations.contains(where: { $0.id != id && $0.keyword.caseInsensitiveCompare(trigger) == .orderedSame }) else {
                throw DesktopUIError("A routine already uses that trigger phrase.")
            }
            let actions = try rows.enumerated().map { index, row in
                guard let type = AutomationActionType(rawValue: row["type"] as? String ?? ""),
                      let text = row["target"] as? String, text.utf8.count <= 4096 else {
                    throw DesktopUIError("Choose a supported action and target.")
                }
                var step = AutomationAction(id: UUID(uuidString: row["id"] as? String ?? "") ?? UUID(),
                    type: type, value: text, requiresPreviousSuccess: index > 0 && row["requires"] as? Bool == true)
                if let old = existing?.actions.first(where: { $0.id == step.id && $0.type == type && $0.value == text }) {
                    step.requiresAssistant = old.requiresAssistant
                }
                if let error = step.validationMessage { throw DesktopUIError(error) }
                return step
            }
            var updated = app.automations
            if let index = updated.firstIndex(where: { $0.id == id }) {
                updated[index].keyword = trigger
                updated[index].offKeyword = off.isEmpty ? nil : off
                updated[index].actions = actions
            } else {
                updated.append(VoiceAutomation(keyword: trigger, offKeyword: off.isEmpty ? nil : off, actions: actions))
            }
            try app.replaceAutomations(updated)
        } else if let existing {
            switch operation {
            case "runRoutine":
                if existing.isDisabled != true { app.enqueueTypedCommand(existing.keyword, routine: existing) }
            case "toggleRoutine":
                var updated = app.automations
                if let index = updated.firstIndex(where: { $0.id == id }) {
                    updated[index].isDisabled = args["enabled"] as? Bool == true ? nil : true
                    try app.replaceAutomations(updated)
                }
            case "deleteRoutine":
                if await confirm("Delete this routine?", message: existing.keyword, action: "Delete routine") {
                    try app.replaceAutomations(app.automations.filter { $0.id != existing.id })
                }
            default: break
            }
        }
    }

    private func testIntent(_ command: String) async throws -> [String: Any] {
        let harness = CommandTestHarness.shared
        // Reuse the in-process test path. The browser runner remains available
        // separately in Advanced and starts its server only on request.
        return try await harness.evaluateIntent(command: command, app: app)
    }

    private func activity(_ range: String) async -> [String: Any] {
        let provider = StatsProvider(dbManager: app.dbManager)
        let selected = StatsRange(rawValue: range.capitalized) ?? .week
        let buckets = await provider.buckets(for: selected)
        let summary = StatsSummary.sum(buckets)
        let commands = summary.commandsRun + summary.commandsFailed
        let values = [
            "kpiTime": duration(summary.talkSecs), "kpiSessions": summary.sessions.formatted(),
            "kpiCommands": commands.formatted(), "kpiSuccess": commands == 0 ? "—" : "\(Int(summary.successPct.rounded()))%",
            "statWords": (summary.chars / 5).formatted(), "statCopies": summary.copies.formatted(),
            "statFailed": summary.commandsFailed.formatted(), "statPromptTokens": summary.tokensPrompt.formatted(),
            "statCompletionTokens": summary.tokensCompletion.formatted(), "statSaved": duration(summary.timeSavedSecs)
        ]
        let bars: [[String: Any]] = chartBuckets(buckets, range: selected)
        return ["values": values, "bars": bars]
    }

    private func chartBuckets(_ days: [DayBucket], range: StatsRange) -> [[String: Any]] {
        let groups = Dictionary(grouping: days, by: { range == .year || range == .lifetime ? String($0.day.prefix(7)) : $0.day })
        let keys = Array(groups.keys.sorted().suffix(7))
        let sums = keys.map { StatsSummary.sum(groups[$0] ?? []) }
        let peak = max(1, sums.map(\.talkSecs).max() ?? 1)
        return zip(keys, sums).map { label, summary in
            ["date": label.count == 10 ? String(label.suffix(5)) : label,
             "pct": summary.talkSecs / peak * 100, "seconds": summary.talkSecs, "speak": duration(summary.talkSecs),
             "sess": summary.sessions, "words": summary.chars / 5]
        }
    }

    private func duration(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m" }
        return "\(total / 3600)h \((total % 3600) / 60)m"
    }
}
