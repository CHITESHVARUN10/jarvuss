import AppKit
import Foundation

extension AppState {
    func matchedAutomation(for command: String) -> (automation: VoiceAutomation, isOffVariant: Bool)? {
        guard !automations.isEmpty, corePersonalCommand(raw: command) == nil else { return nil }
        let enabled = automations.filter { $0.isDisabled != true }
        if let exact = enabled.first(where: { $0.keyword.caseInsensitiveCompare(command) == .orderedSame }) { return (exact, false) }
        let keywords = enabled.map { CoreAutomationKeywords(keyword: $0.keyword, offKeyword: $0.offKeyword) }
        guard let match = coreMatchAutomation(text: command, keywords: keywords), Int(match.index) < enabled.count else { return nil }
        return (enabled[Int(match.index)], match.isOffVariant)
    }

    func executeAutomation(_ automation: VoiceAutomation, isOffVariant: Bool, assistantReady: @MainActor () -> Bool = { LiveAgent.shared.isReady }) async -> Bool {
        guard !Task.isCancelled else { return false }
        if isOffVariant {
            ResponseEngine.shared.respond(to: "Automation \(automation.keyword) turned off", speak: voiceResponseEnabled)
            return true
        }
        appendLog("[Automation] Executing \(automation.actions.count) actions for '\(automation.keyword)'")
        assistantState = .executing
        var needsAssistant = false
        var allSucceeded = !automation.actions.isEmpty
        var previousSucceeded = true
        for action in automation.actions {
            guard !Task.isCancelled else { return false }
            if action.requiresPreviousSuccess && !previousSucceeded {
                appendLog("[Automation] Skipped dependent step after a failed or skipped step.")
                PipelineTrace.current?.event("routine_step_skipped", fields: ["step_id": action.id.uuidString])
                allSucceeded = false; previousSucceeded = false
                continue
            }
            previousSucceeded = false
            if let error = action.validationMessage {
                appendLog("[Automation][ERROR] \(error)")
                allSucceeded = false
                continue
            }
            let plan: [PlannedAction]
            if action.type == .command {
                let ready = assistantReady()
                if action.requiresAssistant == true && !ready {
                    needsAssistant = true
                    allSucceeded = false
                    continue
                }
                guard case .allowed = ready ? SafetyGuard.validate(request: action.value) : SafetyGuard.validate(rawCommand: action.value) else {
                    appendLog("[Automation][ERROR] Command blocked by safety policy.")
                    allSucceeded = false
                    continue
                }
                // Use the shared planner directly; saved routine keywords must not recurse.
                plan = await actionPlanner.plan(from: action.value, requestID: PipelineTrace.current?.id ?? UUID())
                if RoutineRecorder.needsAssistant(plan), !assistantReady() {
                    needsAssistant = true
                    allSucceeded = false
                    continue
                }
            } else {
                plan = plannedAction(for: action).map { [$0] } ?? []
            }
            guard !Task.isCancelled else { return false }
            if !plan.isEmpty {
                let results = await ActionExecutor.$spoken.withValue(action.type == .command ? action.value : "") { await actionExecutor.execute(
                    plan: plan,
                    onStepStart: { [weak self] plannedAction in
                        guard !Task.isCancelled else { return }
                        self?.appendLog("[Automation] ▶ \(plannedAction.description)")
                    },
                    onStepComplete: { [weak self] result in
                        guard !Task.isCancelled else { return }
                        self?.appendLog("[Automation] \(result.success ? "✓" : "✗") \(result.message)")
                    }
                ) }
                previousSucceeded = results.count == plan.count && results.allSatisfy(\.success)
                allSucceeded = allSucceeded && previousSucceeded
            } else {
                appendLog("[Automation][ERROR] Skipped \(action.type.rawValue) — no value configured")
                allSucceeded = false
            }
        }
        guard !Task.isCancelled else { return false }
        ResponseEngine.shared.respond(
            to: needsAssistant ? "Turn on assistant mode to run this routine." : allSucceeded ? "Automation \(automation.keyword) executed" : "Automation \(automation.keyword) had failed steps",
            speak: voiceResponseEnabled)
        return allSucceeded
    }

    func plannedAction(for action: AutomationAction) -> PlannedAction? {
        coreCompileRoutineAction(typeName: action.type.rawValue, value: action.value).flatMap(RustPipeline.map)
    }

    func invalidateActiveCommand() {
        activeCommandRunToken = nil
        currentCommand = ""
        assistantState = micActive ? .listening : .idle
    }

    func runCommand(_ command: String, testTrace: CommandTestTrace? = nil, routine: VoiceAutomation? = nil, live: Bool = false) async {
        guard !Task.isCancelled, !command.isEmpty else { return }
        let token = UUID()
        activeCommandRunToken = token
        defer {
            if activeCommandRunToken == token { invalidateActiveCommand() }
        }
        let trace = PipelineTrace.current ?? PipelineTrace(id: testTrace?.requestID ?? UUID(), source: "command")
        await PipelineTrace.$current.withValue(trace) {
            await runCommandBody(command, runToken: token, testTrace: testTrace, routine: routine, live: live)
        }
    }

    func runCommandBody(_ command: String, runToken: UUID, testTrace: CommandTestTrace? = nil, routine: VoiceAutomation? = nil, live: Bool = false) async {
        // Refused before any history, database or log can keep the words.
        if Logger.givesSecret(command) {
            appendLog("[Safety] Refused a request to enter a password.")
            commandResults.send(DesktopCommandResult(id: testTrace?.requestID ?? UUID(), command: "Enter a password", outcome: CommandOutcome.failure.rawValue,
                message: "Please enter passwords and codes yourself.", steps: [], milliseconds: 0))
            testTrace?.outcome = CommandOutcome.failure.rawValue
            return
        }
        let note = routine == nil ? AppNotes.command(command) : nil
        // A code goes from the voice to the page: no history, log or assistant sees it.
        let code = routine == nil && note == nil ? FormFiller.code(command) : nil
        let historyText = code != nil ? "Enter a code" : note?.op.title ?? command
        if testTrace == nil { trackRecentCommand(historyText) }
        UndoJournal.shared.begin()
        ScreenMemory.shared.begin()
        var outcome = CommandOutcome.failure
        var ignored = false
        let startedAt = ContinuousClock.now
        var resultMessage = "No actions completed."
        var resultSteps: [DesktopCommandResult.Step] = []
        let requestID = testTrace?.requestID ?? PipelineTrace.current?.id ?? UUID()
        lastCommandForReview = historyText
        lastCommandTraceID = requestID
        defer {
            if Task.isCancelled || activeCommandRunToken != runToken { outcome = .cancelled }
            testTrace?.outcome = outcome.rawValue
            testTrace?.record("finished", outcome.rawValue)
            PipelineTrace.current?.event("command_finished", fields: ["outcome": outcome.rawValue])
            if testTrace == nil, !ignored {
                statsRecorder.recordCommand(success: outcome == .success)
                let elapsed = startedAt.duration(to: .now).components
                commandResults.send(DesktopCommandResult(id: requestID, command: historyText, outcome: outcome.rawValue,
                    message: outcome == .cancelled ? "Command cancelled." : resultMessage, steps: resultSteps,
                    milliseconds: Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)))
            }
            intentLog.append([
                "event": testTrace == nil ? "execute_command" : "test_execute_command",
                "request_id": requestID.uuidString,
                "text": historyText,
                "success": outcome == .success,
                "outcome": outcome.rawValue,
            ])
        }

        // Keep preferences and answers out of plan, step and transcript logs.
        if let own = note ?? code {
            let result = await DesktopController.shared.perform(own, owner: self)
            resultMessage = result.message
            outcome = result.success ? .success : .failure
            resultSteps = [.init(title: own.value == FormFiller.Wish.code.rawValue && own.op == .fillForm ? historyText : own.op.title, state: result.success ? .done : .failed)]
            ResponseEngine.shared.respond(to: resultMessage, speak: voiceResponseEnabled, succeeded: result.success)
            return
        }

        if let routine {
            let success = await executeAutomation(routine, isOffVariant: false)
            resultMessage = ResponseEngine.shared.lastResponse
            outcome = success ? .success : .failure
            resultSteps = Self.routineSteps(routine, succeeded: success)
            return
        }

        let lower = command.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if ["stop", "cancel", "abort", "cancel that", "stop that"].contains(lower), lower != "cancel" || FilePanel.current() == nil {
            ResponseEngine.shared.stopSpeaking()
            resultMessage = "Stopped speaking."
            outcome = .success
            return
        }

        switch LiveAgent.shared.isReady ? SafetyGuard.validate(request: command) : SafetyGuard.validate(rawCommand: command) {
        case .blocked(let reason):
            resultMessage = reason
            testTrace?.record("safety", reason)
            appendLog("⛔ Safety blocked: \(reason)")
            if testTrace == nil {
                dbManager.saveEvent(eventType: "safety_blocked", transcript: command,
                                    matched: false, metadata: ["reason": reason])
            }
            return
        case .installPreview(let cmd, let source):
            resultMessage = "Installation requires review. Open the source directly to continue."
            testTrace?.record("safety", "Install preview only: \(cmd). \(source)")
            appendLog("🔒 Install preview (not executed): '\(cmd)'. \(source)")
            if testTrace == nil {
                dbManager.saveEvent(eventType: "install_preview", transcript: command,
                                    matched: false, metadata: ["command": cmd, "source": source])
            }
            return
        case .allowed:
            break
        }

        // A document name/content phrase can contain a routine keyword.
        // Explicit native search/settings/result commands keep their meaning.
        if LocalSearchParser.route(command) == nil, SpotifyShuffleParser.parse(command) == nil,
           SystemVolumeParser.route(command) == nil, WorkspaceCommandParser.plan(command) == nil,
           let match = matchedAutomation(for: command) {
            testTrace?.record("routine", match.automation.keyword)
            let success = await executeAutomation(match.automation, isOffVariant: match.isOffVariant)
            resultMessage = ResponseEngine.shared.lastResponse
            resultSteps = match.isOffVariant ? [] : Self.routineSteps(match.automation, succeeded: success)
            outcome = success ? .success : .failure
            return
        }
        if tryHandleQuickInfoCommand(command) {
            resultMessage = ResponseEngine.shared.lastResponse
            testTrace?.record("local_info", resultMessage)
            outcome = .success
            return
        }

        assistantState = .processing
        currentCommand = command
        lastRecognizedSpeech = command
        appendLog("[Plan] Planning: '\(command)'")
        guard let plan = await actionPlanner.planForExecution(from: command, requestID: requestID, live: live && LiveAgent.shared.isEnabled) else {
            ignored = true
            outcome = .cancelled
            return
        }
        PipelineTrace.current?.event("plan_ready", fields: ["steps": String(plan.count)])
        resultSteps = plan.map { .init(title: $0.description) }
        testTrace?.plan = plan.map(\.description)
        testTrace?.record("planned", "\(plan.count) actions")
        guard !Task.isCancelled, activeCommandRunToken == runToken else { return }
        appendLog("[Plan] \(plan.count) step(s): \(plan.map(\.description).joined(separator: ", "))")
        assistantState = .executing
        let speakResponses = voiceResponseEnabled && !isStartingEarly
        DesktopController.shared.speaks = speakResponses
        let results = await ActionExecutor.$spoken.withValue(command) { await actionExecutor.execute(
            plan: plan,
            onStepStart: { [weak self] action in
                guard let self, self.activeCommandRunToken == runToken, !Task.isCancelled else { return }
                self.appendLog("  ▶ \(action.description)")
            },
            onStepComplete: { [weak self] result in
                guard let self, self.activeCommandRunToken == runToken, !Task.isCancelled else { return }
                testTrace?.steps.append(CommandTestStep(action: result.action.description, success: result.success, message: result.message, verification: result.verification.rawValue))
                self.appendLog("  \(result.success ? "✓" : "✗") \(result.message)")
                intentLog.append([
                    "event": testTrace == nil ? "execute_step" : "test_execute_step", "request_id": requestID.uuidString,
                    "text": command, "action": result.action.description,
                    "success": result.success, "message": result.message,
                    "verification": result.verification.rawValue,
                ])
                ResponseEngine.shared.respond(action: result.action, result: result, speak: speakResponses)
                if plan.count == 1, result.success, case .systemInfo = result.action {
                    self.showFloatingResult(result.message, icon: "info.circle.fill")
                }
            }
        ) }
        guard !Task.isCancelled, activeCommandRunToken == runToken else { return }
        for (index, result) in results.enumerated() where index < resultSteps.count {
            resultSteps[index].state = !result.success ? .failed : result.verification == .verified ? .done : .sent
            resultSteps[index].message = result.message
        }
        outcome = CommandOutcome.evaluate(results, expectedCount: plan.count, cancelled: false)
        if testTrace == nil, outcome == .success { routineRecorder.remember(command, results: results) }
        if !results.isEmpty { resultMessage = results.map(\.message).joined(separator: "\n") }
        if testTrace == nil {
            dbManager.saveEvent(eventType: "multi_action_executed", transcript: command,
                                matched: outcome == .success,
                                executionResult: results.map(\.message).joined(separator: " | "),
                                metadata: ["outcome": outcome.rawValue])
        }
    }

    /// A routine reports one outcome, so a failed one cannot say which step failed.
    private static func routineSteps(_ routine: VoiceAutomation, succeeded: Bool) -> [DesktopCommandResult.Step] {
        routine.actions.map { .init(title: $0.type.displayName, state: succeeded ? .done : .unknown) }
    }

    func showFloatingResult(_ text: String, icon: String) {
        guard presentsUI else { return }
        FloatPanel.show(text: text, icon: icon)
    }

    // MARK: - Quick informational command handler
    @discardableResult
    func tryHandleQuickInfoCommand(_ command: String) -> Bool {
        // Strip wake word and normalize
        var lower = command.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if lower.hasPrefix("jarvis ") {
            lower = String(lower.dropFirst("jarvis ".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Remove trailing punctuation
        lower = lower.trimmingCharacters(in: CharacterSet(charactersIn: "?.!"))

        // Detection lives in QuickInfoMatcher (single table shared with the
        // planner routers). Multi-clause inputs fall through so the
        // conjunction splitter keeps every clause. This stays a presentation
        // fast-path: instant answer + floating panel + TTS.
        guard !QuickInfoMatcher.looksCompound(lower),
              let kind = QuickInfoMatcher.match(lower) else { return false }

        let now = Date()
        let calendar = Calendar.current
        let formatter = DateFormatter()

        switch kind {
        case .time:
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            let timeStr = formatter.string(from: now)
            appendLog("[QuickInfo] Detected time query → \(timeStr)")
            currentCommand = ""
            assistantState = micActive ? .listening : .idle
            ResponseEngine.shared.respond(to: timeStr, speak: voiceResponseEnabled)
            showFloatingResult(timeStr, icon: "clock.fill")
            return true

        case .date:
            formatter.dateStyle = .full
            formatter.timeStyle = .none
            let dateStr = formatter.string(from: now)
            appendLog("[QuickInfo] Detected date query → \(dateStr)")
            currentCommand = ""
            assistantState = micActive ? .listening : .idle
            ResponseEngine.shared.respond(to: dateStr, speak: voiceResponseEnabled)
            showFloatingResult(dateStr, icon: "calendar")
            return true

        case .day:
            let dayNames = ["Sunday","Monday","Tuesday","Wednesday","Thursday","Friday","Saturday"]
            let weekday = calendar.component(.weekday, from: now)
            let dayStr = dayNames[weekday - 1]
            appendLog("[QuickInfo] Detected day query → \(dayStr)")
            currentCommand = ""
            assistantState = micActive ? .listening : .idle
            ResponseEngine.shared.respond(to: dayStr, speak: voiceResponseEnabled)
            showFloatingResult(dayStr, icon: "calendar")
            return true

        case .month:
            let months = ["January","February","March","April","May","June",
                          "July","August","September","October","November","December"]
            let monthIdx = calendar.component(.month, from: now)
            let monthStr = months[monthIdx - 1]
            appendLog("[QuickInfo] Detected month query → \(monthStr)")
            currentCommand = ""
            assistantState = micActive ? .listening : .idle
            ResponseEngine.shared.respond(to: monthStr, speak: voiceResponseEnabled)
            showFloatingResult(monthStr, icon: "calendar.badge.clock")
            return true

        case .year:
            let year = calendar.component(.year, from: now)
            let yearStr = String(year)
            appendLog("[QuickInfo] Detected year query → \(yearStr)")
            currentCommand = ""
            assistantState = micActive ? .listening : .idle
            ResponseEngine.shared.respond(to: yearStr, speak: voiceResponseEnabled)
            showFloatingResult(yearStr, icon: "calendar.badge.clock")
            return true
        }
    }

}
