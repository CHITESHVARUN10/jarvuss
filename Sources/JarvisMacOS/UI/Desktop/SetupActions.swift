import AppKit
import AVFoundation
import Combine

/// The work behind the Setup sheets. The page draws the state published here;
/// system prompts, installs and credentials stay on this side of the bridge.
@MainActor
final class SetupActions: ObservableObject {
    @Published private(set) var busyTopic: String?
    @Published private(set) var progress = ""
    /// The outcome of the last action, shown only in the sheet it came from.
    @Published private(set) var notice: (topic: String, text: String, failed: Bool)?
    @Published private(set) var ollamaInstalled = false
    private let app: AppState
    private let model: IntentModelSetup

    init(app: AppState, model: IntentModelSetup) {
        self.app = app
        self.model = model
    }

    var values: [String: Any] {
        return [
            "busy": busyTopic ?? "", "progress": progress,
            "notice": notice.map { ["topic": $0.topic, "text": $0.text, "failed": $0.failed] as [String: Any] } ?? NSNull(),
            "ollamaInstalled": ollamaInstalled, "ollamaRunning": app.ollamaReachable,
            "ollamaModel": app.ollamaModelInstalled, "ollamaModelName": JarvisModel.name,
            "spotifyInstalled": app.spotifyNativeAvailable
        ]
    }

    /// Reads what a sheet shows when it opens.
    func prepare(_ topic: String) async {
        if notice?.topic != topic { notice = nil }
        switch topic {
        case "ollama":
            ollamaInstalled = await Task.detached { OllamaSetup.isInstalled() }.value
            await app.refreshOllamaStatus()
        case "intentModel":
            await model.refreshRuntimeStatus()
            if model.lastChecked == nil { model.checkForUpdates() }
        default: break
        }
    }

    func perform(_ topic: String, _ operation: String, _ fields: [String: String]) async throws {
        switch (topic, operation) {
        case ("microphone", "request"): await requestMicrophone()
        case ("microphone", "settings"): open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case ("accessibility", "settings"):
            open_accessibility_pane()
            _ = request_event_posting_permission()
            report(topic, "In Privacy & Security → Accessibility, turn on Jarvis.")
        case ("screen", "settings"):
            if !ScreenPicture.isAllowed && !CGRequestScreenCaptureAccess() {
                open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                report(topic, "Turn on Jarvis under Screen & System Audio Recording. Reopen Jarvis if macOS asks.")
            }
        case ("spotify", "open"): open("spotify:")
        case ("spotify", "settings"): open("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        case ("intentModel", "reinstall"): model.installLatest(force: true)
        case ("ollama", "install"):
            await run(topic) { progress in
                let failure = await OllamaSetup.install(onLine: progress)
                return failure.isEmpty ? ("Ollama is installed.", false) : (failure, true)
            }
            await prepare(topic)
        case ("ollama", "start"):
            await run(topic) { _ in (await OllamaSetup.start(), false) }
            await prepare(topic)
        case ("ollama", "pull"):
            await run(topic) { progress in
                let failure = await OllamaSetup.pullModel(onProgress: progress)
                return (failure ?? "The AI model is ready.", failure != nil)
            }
            await prepare(topic)
        case ("helper", "start"):
            await run(topic) { progress in (await HelperSetup.prepare(onLine: progress), false) }
        default: throw DesktopUIError("Unknown setup action.")
        }
    }

    private func run(_ topic: String, _ work: (@escaping (String) -> Void) async -> (text: String, failed: Bool)) async {
        guard busyTopic == nil else {
            report(topic, "Another setup task is still running.", failed: true)
            return
        }
        busyTopic = topic; progress = ""; notice = nil
        let result = await work { line in Task { @MainActor [weak self] in self?.progress = line } }
        busyTopic = nil; progress = ""
        report(topic, result.text, failed: result.failed)
    }

    private func report(_ topic: String, _ text: String, failed: Bool = false) {
        notice = (topic, text, failed)
    }

    private func open(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }

    private func requestMicrophone() async {
        // macOS asks once. After a refusal only System Settings can change it.
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else {
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            report("microphone", "In Privacy & Security → Microphone, turn on Jarvis.")
            return
        }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        report("microphone", granted ? "Microphone access is on."
            : "Access was refused. Turn on Jarvis in Privacy & Security → Microphone.", failed: !granted)
    }
}
