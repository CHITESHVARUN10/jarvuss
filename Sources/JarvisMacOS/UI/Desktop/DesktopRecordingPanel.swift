import AppKit
import Combine
import SwiftUI

/// The shortcut window stays nonactivating so the focused editor can receive
/// dictation. The native card covers initial loading and model errors.
@MainActor
final class DesktopRecordingPanel: NSView {
    let fallback: NSHostingView<DictationHUDView>
    let web = DesktopWebView(document: "recording", transparent: true)
    private let material = NSVisualEffectView()
    private weak var model: DictationController?
    private var subscription: AnyCancellable?
    private var loaded = false
    private var active = false
    private var currentAppearance: [String: Any] = [:]
    private(set) var resultHeight: CGFloat?
    var onResultResize: (() -> Void)?

    init(model: DictationController) {
        self.model = model
        fallback = NSHostingView(rootView: DictationHUDView(model: model))
        super.init(frame: .zero)
        fallback.sizingOptions = []
        material.material = .hudWindow
        material.blendingMode = .behindWindow
        material.state = .active
        material.appearance = NSAppearance(named: .darkAqua)
        material.wantsLayer = true
        material.layer?.cornerRadius = 22
        material.layer?.masksToBounds = true
        for child in [fallback, material, web] {
            child.frame = bounds
            child.autoresizingMask = [.width, .height]
            addSubview(child)
        }
        material.isHidden = true
        web.isHidden = true
        web.onLoad = { [weak self] in
            guard let self else { return }
            self.loaded = true
            self.currentAppearance.removeAll()
            self.render()
        }
        web.handle = { [weak self] action, args in
            guard let self, self.active, let model = self.model else { return nil }
            switch action {
            case "resultHeight":
                guard model.phase == .TranscriptReady, model.showsTranscriptResult,
                      args["session"] as? String == (model.pipelineTrace?.id.uuidString ?? ""),
                      let height = args["height"] as? Double, (80...480).contains(height),
                      self.resultHeight != CGFloat(height) else { return nil }
                self.resultHeight = CGFloat(height)
                self.onResultResize?()
            case "finish":
                if model.mode == .action { model.toggleAction() } else { model.toggleDictation() }
            case "cancel", "close": model.dismissTranscript()
            case "copy":
                if args["original"] as? Bool == true { return model.copyOriginalTranscript() }
                return model.copyTranscript(dismissAfterCopy: false)
            case "permission": model.openAccessibilityPane()
            default: break
            }
            return nil
        }
        subscription = model.objectWillChange
            .receive(on: DispatchQueue.main)
            .throttle(for: .milliseconds(50), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] in self?.render() }
    }

    required init?(coder: NSCoder) { nil }

    func setActive(_ active: Bool) {
        self.active = active
        if !active { resultHeight = nil }
        render()
    }

    private func render() {
        guard active, let model else { return }
        let phase: String?
        if model.shortcutPreparing { phase = nil }
        else {
            switch model.phase {
            case .Recording: phase = "recording"
            case .Processing: phase = "processing"
            case .TranscriptReady: phase = model.showsTranscriptResult ? "result" : "processing"
            default: phase = nil
            }
        }
        if phase != "result" { resultHeight = nil }
        let showGlass = loaded && phase != nil
        fallback.isHidden = showGlass
        material.isHidden = !showGlass
        web.isHidden = !showGlass
        guard showGlass, let phase else { return }
        let values = AppAppearance.shared.desktopValues
        if !NSDictionary(dictionary: values).isEqual(to: currentAppearance) {
            currentAppearance = values
            web.deliver("appearance", values)
        }
        let engines: [ShortcutSpeechModel: String] = [
            .whisper: "Whisper Turbo", .moonshine: "Moonshine v2 Medium",
            .speedasr: "SpeedASR v1", .fluid: "Fluid Speech Pro"
        ]
        web.deliver("recording", [
            "mode": model.mode == .action ? "command" : "dictation", "phase": phase,
            "session": model.pipelineTrace?.id.uuidString ?? "",
            "layout": model.captureStarting ? "starting" : model.mode == .action ? "action" : "dictation",
            "elapsed": Int(model.recordedSeconds), "limit": model.activeRecordingLimitMinutes,
            "starting": model.captureStarting, "level": model.audioLevel.isFinite ? min(1, max(0, model.audioLevel)) : 0,
            "partial": model.livePreviewEnabled ? model.partialTranscript : "",
            "engine": engines[.selected] ?? "Whisper Turbo",
            "message": model.transcript, "original": model.copyOriginalEnabled ? model.originalTranscript : "",
            "resultTitle": model.copyCardTitle, "notice": model.insertNotice,
            "permission": model.insertNotice.localizedCaseInsensitiveContains("Accessibility")
        ])
    }
}
