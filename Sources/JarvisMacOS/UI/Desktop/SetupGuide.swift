import Foundation

/// The web view has a nonpersistent data store. Save only the position and
/// presentation state here. Permissions and model availability are always live.
struct SetupGuide {
    enum Step: String, CaseIterable {
        case welcome, microphone, access, model, assistant, practice, done
    }

    private static let stepKey = "jarvis.guide.step"
    private static let openKey = "jarvis.guide.open"
    private(set) var step: Step
    private(set) var isOpen: Bool

    init(step: Step = .welcome, isOpen: Bool = true) {
        self.step = step
        self.isOpen = isOpen
    }

    init(defaults: UserDefaults) {
        step = defaults.string(forKey: Self.stepKey).flatMap(Step.init) ?? .welcome
        isOpen = defaults.bool(forKey: Self.openKey)
    }

    /// Before the guide existed, some versions never wrote setup.completed.
    /// Check for a previous session before diagnostics creates today's folder.
    static func prepareFirstLaunch(defaults: UserDefaults, previousSessions: URL) {
        guard defaults.object(forKey: openKey) == nil else { return }
        let existing = defaults.bool(forKey: "jarvis.setup.completed")
            || defaults.string(forKey: "jarvis.shortcutSpeech.engine") != nil
            || FileManager.default.fileExists(atPath: previousSessions.path)
        SetupGuide(isOpen: !existing).save(to: defaults)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(step.rawValue, forKey: Self.stepKey)
        defaults.set(isOpen, forKey: Self.openKey)
    }

    func canContinue(microphone: Bool, model: Bool) -> Bool {
        switch step {
        case .welcome, .access: return true
        case .microphone: return microphone
        case .model, .assistant, .practice, .done: return microphone && model
        }
    }

    mutating func move(_ action: String, microphone: Bool, model: Bool) {
        let steps = Step.allCases
        guard let index = steps.firstIndex(of: step) else { return }
        switch action {
        case "open": isOpen = true
        case "skip": isOpen = false
        case "back" where index > 0: step = steps[index - 1]
        case "next":
            guard canContinue(microphone: microphone, model: model) else {
                step = microphone ? .model : .microphone
                return
            }
            if step == .done {
                isOpen = false
                step = .welcome
            } else { step = steps[index + 1] }
        default: break
        }
    }
}
