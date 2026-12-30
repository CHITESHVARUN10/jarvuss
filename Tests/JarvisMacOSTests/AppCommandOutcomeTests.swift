import AVFoundation
import XCTest
@testable import JarvisMacOS

private struct SilentMicrophone: AudioCapturing {
    func startListeningWithPermission(onLevelUpdate: @escaping (Float) -> Void,
                                     onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?) async throws {
        XCTFail("Unit tests must not start the microphone")
    }
    func stopListening() {}
}

private struct FixedPlanner: ActionPlanning {
    let actions: [PlannedAction]
    func plan(from raw: String, requestID: UUID) async -> [PlannedAction] { actions }
}

private actor DeferredPlanner: ActionPlanning {
    let oldStarted: XCTestExpectation
    let newStarted: XCTestExpectation
    private var pending: [String: CheckedContinuation<[PlannedAction], Never>] = [:]
    init(oldStarted: XCTestExpectation, newStarted: XCTestExpectation) {
        self.oldStarted = oldStarted
        self.newStarted = newStarted
    }
    func plan(from raw: String, requestID: UUID) async -> [PlannedAction] {
        await withCheckedContinuation {
            pending[raw] = $0
            (raw == "old command" ? oldStarted : newStarted).fulfill()
        }
    }
    func resolve(_ command: String) {
        pending.removeValue(forKey: command)?.resume(returning: [.openApp(command)])
    }
}

private final class FailedExecutor: PlanExecuting {
    var onLog: ((String) -> Void)?
    var calls = 0
    var plans: [[PlannedAction]] = []
    var succeed = false
    var failingCalls: [String] = []
    func execute(plan: [PlannedAction],
                 onStepStart: @escaping @MainActor (PlannedAction) -> Void,
                 onStepComplete: @escaping @MainActor (ActionResult) -> Void) async -> [ActionResult] {
        calls += 1
        plans.append(plan)
        var results: [ActionResult] = []
        for action in plan {
            await onStepStart(action)
            let result = ActionResult(action: action, success: succeed && !failingCalls.contains(action.description), message: "\(action.description) result")
            results.append(result)
            await onStepComplete(result)
        }
        return results
    }
}

@MainActor
final class AppCommandOutcomeTests: XCTestCase {
    private var directory: URL!
    private var stats: StatsRecorder!
    private var executor: FailedExecutor!
    private var app: AppState!

    override func setUpWithError() throws {
        TestSupport.pinRustPipelineOff()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        stats = StatsRecorder(buffer: StatsBufferStore(fileURL: directory.appendingPathComponent("stats.json")), retryInterval: 0)
        executor = FailedExecutor()
        app = AppState(micManager: SilentMicrophone(), logger: Logger(logURL: directory.appendingPathComponent("commands.log")),
                       dbManager: DBManager(configuration: [:]), actionPlanner: FixedPlanner(actions: [.openApp("test")]),
                       actionExecutor: executor, statsRecorder: stats,
                       intentLog: IntentRouterLog(logURL: directory.appendingPathComponent("intent.jsonl")),
                       activateServices: false)
        app.voiceResponseEnabled = false
    }

    override func tearDownWithError() throws {
        app = nil
        stats = nil
        try FileManager.default.removeItem(at: directory)
        TestSupport.unpinRustPipeline()
    }

    private func commandEvents() throws -> [[String: Any]] {
        try String(contentsOf: directory.appendingPathComponent("intent.jsonl"), encoding: .utf8)
            .split(separator: "\n").compactMap { line in
                let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                return object?["event"] as? String == "execute_command" ? object : nil
            }
    }

    func testRepeatedWakeWordCommandsRunEachTime() async {
        app.voiceModeEnabled = true
        app.handleTranscript("Jarvis open Safari", isFinal: true)
        app.handleTranscript("Jarvis open Safari", isFinal: true)
        for _ in 0..<100 {
            if executor.calls == 2 { break }
            await Task.yield()
        }
        XCTAssertEqual(executor.calls, 2)
    }

    func testFollowUpsNeedNoWakeWordAndIgnoreConversation() async {
        app.voiceModeEnabled = true
        app.handleTranscript("Jarvis open Safari", isFinal: true)
        XCTAssertTrue(app.acceptsFollowUp)
        await runs(1)
        app.handleTranscript("yeah I will call you after lunch", isFinal: true)
        app.handleTranscript("close Safari", isFinal: true)
        app.handleTranscript("Jarvis stop listening", isFinal: true)
        await runs(2)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertFalse(app.acceptsFollowUp, "a finishing command must not reopen the follow-up window")
        app.handleTranscript("Jarvis open Safari Jarvis mute", isFinal: true)
        await runs(4)
        // A pause between the verb and its target is still one command.
        app.handleTranscript("Jarvis open", isFinal: true)
        app.handleTranscript("Safari", isFinal: true)
        await runs(5)
        XCTAssertEqual(app.recentCommands.first?.lowercased(), "open safari")
    }

    func testAssistantModeNeedsNoWakeWordAndLiveListeningStillDoes() async {
        app.handleTranscript("open Safari", isFinal: true)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(executor.calls, 0)
        LiveAgent.shared.isEnabled = true
        defer { LiveAgent.shared.isEnabled = false }
        app.handleTranscript("open Safari", isFinal: true)
        await runs(1)
        app.handleTranscript("yeah I will call you after lunch", isFinal: true)
        app.handleTranscript("Jarvis open Safari", isFinal: true)
        await runs(2)
        app.handleTranscript("stop listening", isFinal: true)
        XCTAssertFalse(LiveAgent.shared.isEnabled)
        app.handleTranscript("open Safari", isFinal: true)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(executor.calls, 2, "outside the mode, the wake word is needed again")
    }

    private func runs(_ count: Int) async {
        for _ in 0..<300 where executor.calls < count { await Task.yield() }
        XCTAssertEqual(executor.calls, count)
    }

    func testMisheardWakeWordAndWakeThenPauseBothRunTheCommand() async {
        app.voiceModeEnabled = true
        app.handleTranscript("Jervis, open Safari.", isFinal: true)
        app.handleTranscript("Jarvis.", isFinal: true)
        app.handleTranscript("open Safari", isFinal: true)
        app.handleTranscript("open Safari", isFinal: true) // follow-up inside the armed session
        app.voiceSessionState = .idle
        app.handleTranscript("Hey Jarvis.", isFinal: true)
        app.handleTranscript("open Safari", isFinal: true)
        app.voiceSessionState = .idle
        app.handleTranscript("open Safari", isFinal: true) // no wake word, no session: ignored
        for _ in 0..<300 {
            if executor.calls == 4 { break }
            await Task.yield()
        }
        XCTAssertEqual(executor.calls, 4)
    }

    func testEachStepReportsItsOwnOutcome() async throws {
        executor.succeed = true
        let plan: [PlannedAction] = [.closeApp("WhatsApp"), .closeApp("Google Chrome")]
        executor.failingCalls = [plan[0].description]
        app = AppState(micManager: SilentMicrophone(), logger: Logger(logURL: directory.appendingPathComponent("commands.log")),
                       dbManager: DBManager(configuration: [:]), actionPlanner: FixedPlanner(actions: plan),
                       actionExecutor: executor, statsRecorder: stats,
                       intentLog: IntentRouterLog(logURL: directory.appendingPathComponent("intent.jsonl")),
                       activateServices: false)
        app.voiceResponseEnabled = false
        var results: [DesktopCommandResult] = []
        let subscription = app.commandResults.sink { results.append($0) }
        defer { subscription.cancel() }
        await app.runCommand("close WhatsApp and close Chrome")
        let result = try XCTUnwrap(results.first)
        XCTAssertEqual(result.outcome, "partialFailure")
        XCTAssertEqual(result.steps.map(\.state), [.failed, .done])
        XCTAssertEqual(result.steps.map(\.message), plan.map { "\($0.description) result" })
    }

    func testFailedStepsProduceOneFailureAndFailureTrainingOutcome() async throws {
        await app.runCommand("open test")
        XCTAssertEqual(stats.snapshot().commandsFailed, 1)
        XCTAssertEqual(stats.snapshot().commandsRun, 0)
        let event = try XCTUnwrap(commandEvents().first)
        XCTAssertEqual(event["success"] as? Bool, false)
        XCTAssertEqual(event["outcome"] as? String, "failure")
        XCTAssertEqual(app.assistantState, .idle)
        XCTAssertEqual(app.currentCommand, "")
    }

    func testNativeFileContentSearchDoesNotTriggerARoutineKeyword() async {
        app.automations = [VoiceAutomation(keyword: "elliptic", actions: [])]
        await app.runCommand("find the file that mentions elliptic curves")
        XCTAssertEqual(executor.calls, 1, "The planner/executor path must win over a keyword found inside document content")
    }

    func testNativeProjectDoesNotTriggerARoutineKeyword() async {
        app.automations = [VoiceAutomation(keyword: "portfolio", actions: [])]
        await app.runCommand("open portfolio project in Finder")
        XCTAssertEqual(executor.calls, 1)
    }

    func testWorkspaceRoutineMapsStructuredSingleAction() {
        XCTAssertEqual(app.plannedAction(for: AutomationAction(type: .workspaceCommand, value: "open a new tab in Chrome")),
                       .workspace(.init(operation: .newTab, app: .chrome)))
        XCTAssertNil(app.plannedAction(for: AutomationAction(type: .workspaceCommand, value: "open a new tab in Chrome and open a new window in Brave")))
    }

    func testRoutineMapsBrowserTabsFilesAndSongs() {
        XCTAssertEqual(app.plannedAction(for: .init(type: .openWebsiteBrave, value: "example.com/docs")),
                       .openURLInBrowser(url: "https://example.com/docs", browser: "Brave Browser"))
        XCTAssertEqual(app.plannedAction(for: .init(type: .openWebsiteChrome, value: "https://example.com")),
                       .openURLInBrowser(url: "https://example.com", browser: "Google Chrome"))
        XCTAssertEqual(app.plannedAction(for: .init(type: .openWebsite, value: "example.org")), .openURL("https://example.org"))
        XCTAssertEqual(app.plannedAction(for: .init(type: .newTab, value: "Chrome")), .workspace(.init(operation: .newTab, app: .chrome)))
        XCTAssertEqual(app.plannedAction(for: .init(type: .newWindow, value: "VS Code")), .workspace(.init(operation: .newWindow, app: .vscode)))
        XCTAssertEqual(app.plannedAction(for: .init(type: .playSong, value: "Blinding Lights by The Weeknd")),
                       .mediaControl(.playSong("Blinding Lights by The Weeknd")))
        XCTAssertEqual(app.plannedAction(for: .init(type: .openFile, value: "/tmp/Routine Notes.pdf")),
                       .openURL(URL(fileURLWithPath: "/tmp/Routine Notes.pdf").absoluteString))
        XCTAssertEqual(app.plannedAction(for: .init(type: .workspaceCommand, value: "open my portfolio project in Terminal")),
                       .workspace(.init(operation: .openProject, app: .terminal, project: "portfolio")))
    }

    func testRoutineStepsUseSharedExecutorInOrderWithoutKeywordRecursion() async {
        executor.succeed = true
        let routine = VoiceAutomation(keyword: "open test", actions: [
            .init(type: .openWebsiteChrome, value: "example.com"),
            .init(type: .newTab, value: "Brave"),
            .init(type: .openFile, value: "/tmp/Notes.pdf"),
            .init(type: .playSong, value: "Blue Monday"),
            .init(type: .command, value: "open test")
        ])
        app.automations = [routine]
        let success = await app.executeAutomation(routine, isOffVariant: false)
        XCTAssertTrue(success)
        XCTAssertEqual(executor.plans.flatMap { $0 }, [
            .openURLInBrowser(url: "https://example.com", browser: "Google Chrome"),
            .workspace(.init(operation: .newTab, app: .brave)),
            .openURL(URL(fileURLWithPath: "/tmp/Notes.pdf").absoluteString),
            .mediaControl(.playSong("Blue Monday")), .openApp("test")
        ])
    }

    func testRoutineCommandCanExecuteACompoundPlan() async {
        executor.succeed = true
        let plan: [PlannedAction] = [.openApp("Notes"), .openFolder("Downloads")]
        app = AppState(micManager: SilentMicrophone(), logger: Logger(logURL: directory.appendingPathComponent("commands.log")),
                       dbManager: DBManager(configuration: [:]), actionPlanner: FixedPlanner(actions: plan),
                       actionExecutor: executor, statsRecorder: stats,
                       intentLog: IntentRouterLog(logURL: directory.appendingPathComponent("intent.jsonl")),
                       activateServices: false)
        app.voiceResponseEnabled = false
        let success = await app.executeAutomation(.init(keyword: "start work", actions: [
            .init(type: .command, value: "open Notes and open Downloads")
        ]), isOffVariant: false)
        XCTAssertTrue(success)
        XCTAssertEqual(executor.plans, [plan])
    }

    func testFailedRoutineStepSkipsOnlyDependentSteps() async {
        let routine = VoiceAutomation(keyword: "work", actions: [
            .init(type: .openApp, value: "Missing app"),
            .init(type: .newTab, value: "Chrome", requiresPreviousSuccess: true),
            .init(type: .playSong, value: "Independent song")
        ])
        let succeeded = await app.executeAutomation(routine, isOffVariant: false)
        XCTAssertFalse(succeeded)
        XCTAssertEqual(executor.plans, [[.openApp("Missing app")], [.mediaControl(.playSong("Independent song"))]])
    }

    func testRoutineCommandsKeepSafetyAndInvalidStepsAreFailures() async {
        executor.succeed = true
        let routine = VoiceAutomation(keyword: "work mode", actions: [
            .init(type: .command, value: "sudo delete everything"),
            .init(type: .openWebsiteChrome, value: "file:///etc/passwd"),
            .init(type: .newTab, value: "unsupported app"),
            .init(type: .openApp, value: "Notes")
        ])
        let success = await app.executeAutomation(routine, isOffVariant: false)
        XCTAssertFalse(success)
        XCTAssertEqual(executor.plans, [[.openApp("Notes")]])
        XCTAssertNotNil(AutomationAction(type: .openWebsite, value: "javascript:alert(1)").validationMessage)
        XCTAssertNotNil(AutomationAction(type: .openFile, value: "relative.pdf").validationMessage)
    }

    func testRoutineActionEncodingKeepsExistingSavedRoutinesCompatible() throws {
        let old = AutomationAction(type: .playSong, value: "Blue Monday")
        let encoded = try JSONEncoder().encode(old)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["type"] as? String, "play_song")
        XCTAssertEqual(try JSONDecoder().decode(AutomationAction.self, from: encoded), old)
        for type in AutomationActionType.selectableCases {
            let action = AutomationAction(type: type, value: "example")
            XCTAssertEqual(try JSONDecoder().decode(AutomationAction.self, from: JSONEncoder().encode(action)), action)
        }
    }

    func testBlockedCommandRecordsExactlyOneFailureWithoutExecution() async throws {
        await app.runCommand("sudo open test")
        XCTAssertEqual(executor.calls, 0)
        XCTAssertEqual(stats.snapshot().commandsFailed, 1)
        XCTAssertEqual(try commandEvents().count, 1)
    }

    func testQuickInformationIsRecordedAsSuccessfulWithoutExecutor() async throws {
        await app.runCommand("what time is it")
        XCTAssertEqual(executor.calls, 0)
        XCTAssertEqual(stats.snapshot().commandsRun, 1)
        XCTAssertEqual(stats.snapshot().commandsFailed, 0)
        XCTAssertEqual(try commandEvents().first?["outcome"] as? String, "success")
    }

    func testSupersededPlannerCannotExecuteOrResetReplacementState() async throws {
        let oldStarted = expectation(description: "old planner started")
        let newStarted = expectation(description: "replacement planner started")
        let planner = DeferredPlanner(oldStarted: oldStarted, newStarted: newStarted)
        app = AppState(micManager: SilentMicrophone(), logger: Logger(logURL: directory.appendingPathComponent("commands.log")),
                       dbManager: DBManager(configuration: [:]), actionPlanner: planner,
                       actionExecutor: executor, statsRecorder: stats,
                       intentLog: IntentRouterLog(logURL: directory.appendingPathComponent("intent.jsonl")),
                       activateServices: false)
        let old = Task { await app.runCommand("old command") }
        await fulfillment(of: [oldStarted], timeout: 1)
        app.invalidateActiveCommand()
        old.cancel()
        let replacement = Task { await app.runCommand("new command") }
        await fulfillment(of: [newStarted], timeout: 1)
        await planner.resolve("old command")
        await old.value
        XCTAssertEqual(app.currentCommand, "new command")
        XCTAssertEqual(app.assistantState, .processing)
        XCTAssertEqual(executor.calls, 0)
        await planner.resolve("new command")
        await replacement.value
        XCTAssertEqual(executor.calls, 1)
        let outcomes = try commandEvents().compactMap { $0["outcome"] as? String }
        XCTAssertEqual(outcomes, ["cancelled", "failure"])
    }
}
