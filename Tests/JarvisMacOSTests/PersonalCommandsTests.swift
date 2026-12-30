import XCTest
@testable import JarvisMacOS

final class ScreenWatcherTests: XCTestCase {
    func testWholeWordsAlreadyVisibleAndFlicker() {
        var rule = WatchRule("appears", target: "ready")
        let missing = WatchSnapshot(text: "Already", target: "ready")
        let present = WatchSnapshot(text: "READY!", target: "ready")
        XCTAssertEqual(rule.observe(missing), .wait)
        XCTAssertEqual(rule.observe(present), .wait)
        XCTAssertEqual(rule.observe(missing), .wait)
        XCTAssertEqual(rule.observe(present), .wait)
        XCTAssertEqual(rule.observe(present), .report("“ready” appeared."))
        var already = WatchRule("appears", target: "ready")
        XCTAssertEqual(already.observe(present), .report("“ready” is already visible."))
        var gone = WatchRule("gone", target: "ready")
        XCTAssertEqual(gone.observe(present), .wait)
        XCTAssertEqual(gone.observe(missing), .wait)
        XCTAssertEqual(gone.observe(missing), .report("“ready” disappeared."))
        var absent = WatchRule("gone", target: "ready")
        guard case .refuse = absent.observe(missing) else { return XCTFail("Nothing to disappear") }
    }

    func testBuildProgressAndResult() {
        for (status, expected) in [("Build failed", "failed"), ("Exit code: 1", "failed"), ("Error", "failed"),
                                   ("Succeeded", "succeeded"), ("Passed", "passed"), ("Exit code 0", "finished"), ("Idle", "finished")] {
            var rule = WatchRule("build")
            XCTAssertEqual(rule.observe(.init(text: "Compiling")), .wait)
            XCTAssertEqual(rule.observe(.init(text: "Idle")), .wait)
            XCTAssertEqual(rule.observe(.init(text: "Building")), .wait)
            XCTAssertEqual(rule.observe(.init(text: status)), .wait)
            XCTAssertEqual(rule.observe(.init(text: status)), .report("The build \(expected)."))
        }
        var failure = WatchRule("failure")
        XCTAssertEqual(failure.observe(.init(text: "Running")), .wait)
        XCTAssertEqual(failure.observe(.init(text: "Idle")), .wait)
        XCTAssertEqual(failure.observe(.init(text: "Idle")), .wait)
        XCTAssertEqual(failure.observe(.init(text: "Failed")), .wait)
        XCTAssertEqual(failure.observe(.init(text: "Failed")), .report("The build failed."))
        var done = WatchRule("done")
        XCTAssertEqual(done.observe(.init(text: "Sync", progress: true)), .wait)
        XCTAssertEqual(done.observe(.init(text: "Sync")), .wait)
        XCTAssertEqual(done.observe(.init(text: "Sync")), .report("The task finished."))
        var nothing = WatchRule("done")
        guard case .refuse = nothing.observe(.init(text: "Home")) else { return XCTFail("No task") }
    }

    func testPageChangeAndEmptyReads() {
        var rule = WatchRule("page")
        for text in ["Before", "After", "Before", "After"] {
            XCTAssertEqual(rule.observe(.init(text: text)), .wait)
        }
        XCTAssertEqual(rule.observe(.init(text: "After")), .report("The page changed."))
        var empty = WatchRule("page")
        guard case .refuse = empty.observe(.init(text: "")) else { return XCTFail("Empty page") }
    }

    func testDownloadPollingUsesOnlyTheGivenFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let part = folder.appendingPathComponent("file.part")
        try Data([1, 2, 3]).write(to: part)
        let initial = await DownloadWatch.files(in: folder)
        let watch = try XCTUnwrap(DownloadWatch(try XCTUnwrap(initial)))
        let running = await DownloadWatch.files(in: folder, watching: watch)
        XCTAssertNil(watch.outcome(try XCTUnwrap(running)))
        try FileManager.default.moveItem(at: part, to: folder.appendingPathComponent("file"))
        let after = await DownloadWatch.files(in: folder, watching: watch)
        XCTAssertEqual(watch.outcome(try XCTUnwrap(after)), "The download finished.")
    }

    func testDownloadsNeedAnActualFinishedFile() throws {
        let part = DownloadWatch.File(id: 1, size: 200), old = DownloadWatch.File(id: 2, size: 100)
        XCTAssertNil(DownloadWatch(["old": old]))
        for suffix in ["crdownload", "download", "part"] {
            let name = "report.pdf." + suffix
            let watch = try XCTUnwrap(DownloadWatch([name: part, "report.pdf": old]))
            XCTAssertNil(watch.outcome([name: part]))
            XCTAssertEqual(watch.outcome(["report.pdf": old, "unrelated": old]), "The download stopped without a finished file.")
            XCTAssertEqual(watch.outcome([:]), "The download stopped without a finished file.")
            XCTAssertEqual(watch.outcome(["report.pdf": part]), "The download finished.")
            XCTAssertEqual(watch.outcome(["renamed.pdf": part]), "The download finished.")
        }
    }
}

@MainActor
final class AppNotesTests: XCTestCase {
    func testNotesArePrivateAndScopedToWholeAppNames() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.json")
        let store = AppNotes(file: file)
        for phrase in ["in Mail, always sign with Best, thanks", "remember for WhatsApp: keep replies short"] {
            let validated = try XCTUnwrap(CommandValidator.validate(phrase))
            let plan = try XCTUnwrap(corePrepareCommandPlan(raw: validated).actions.map(RustPipeline.map))
            guard case .desktop(let command) = plan.first else { return XCTFail("Expected note") }
            XCTAssertTrue(store.perform(command).success)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        let restored = AppNotes(file: file)
        XCTAssertEqual(restored.notes, store.notes)
        XCTAssertTrue(restored.preferences(front: "Gmail", request: "send email").isEmpty)
        let preferences = restored.preferences(front: "mail", request: "open WHATSAPP")
        XCTAssertEqual(preferences, ["Mail — sign with Best, thanks", "WhatsApp — keep replies short"])
        let message = AgentSteps.message("reply", screen: "Untrusted content", preferences: preferences)
        XCTAssertTrue(message.components(separatedBy: "<screen-").first?.contains(preferences[0]) == true)
        XCTAssertTrue(AgentSteps.instructions.contains("never grant permission"))
        XCTAssertTrue(restored.perform(.init(op: .noteList, target: "mail")).message.contains("Best, thanks"))
        XCTAssertTrue(restored.perform(.init(op: .noteForget, target: "Mail")).success)
        XCTAssertEqual(AppNotes(file: file).notes.map(\.app), ["WhatsApp"])
    }

    func testNoteLimitsAndSecrets() {
        let store = AppNotes()
        func add(_ text: String, _ name: String = "Mail") -> Bool {
            store.perform(.init(op: .noteAdd, target: text, place: name)).success
        }
        XCTAssertFalse(add("my api key"))
        XCTAssertFalse(add("use a password"))
        XCTAssertFalse(add(String(repeating: "a ", count: 101)))
        for i in 0..<5 { XCTAssertTrue(add("Preference \(i)")) }
        XCTAssertFalse(add("More", "mail"))
        XCTAssertTrue(add("More", "Messages"))
        XCTAssertTrue(store.remove(app: "mail", text: "Preference 1").success)
        XCTAssertTrue(add("Replacement"))
    }
}

private struct ReplayPlanner: ActionPlanning {
    func plan(from raw: String, requestID: UUID) async -> [PlannedAction] { [.aiQuery(raw)] }
}

@MainActor
final class RoutineRecorderTests: XCTestCase {
    private func state(_ folder: URL, executor: ActionExecutor? = nil) -> AppState {
        AppState(logger: Logger(logURL: folder.appendingPathComponent("commands.log")),
                 dbManager: DBManager(file: nil), actionPlanner: ReplayPlanner(),
                 actionExecutor: executor ?? ActionExecutor(actionRunner: { action in
                     XCTFail("An assistant request must not execute while off")
                     return ActionResult(action: action, success: false, message: "")
                 }),
                 statsRecorder: StatsRecorder(buffer: StatsBufferStore(fileURL: folder.appendingPathComponent("stats.json")), retryInterval: 0),
                 intentLog: IntentRouterLog(logURL: folder.appendingPathComponent("intent.jsonl")),
                 activateServices: false, automationStore: AutomationStore(fileURL: folder.appendingPathComponent("routines.json")))
    }

    private func result(_ action: PlannedAction, _ ok: Bool = true, acted: Bool? = nil) -> ActionResult {
        ActionResult(action: action, success: ok, message: "", assistantActed: acted)
    }

    func testAssistedReplayUsesTheOriginalRequestAndExecutor() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = "draft a short invitation"
        let app = state(folder, executor: ActionExecutor(actionRunner: { action in
            XCTAssertEqual(ActionExecutor.spoken, request)
            XCTAssertEqual(action, .aiQuery(request))
            return ActionResult(action: action, success: true, message: "Drafted.", assistantActed: true)
        }))
        var step = AutomationAction(type: .command, value: request)
        step.requiresAssistant = true
        let success = await app.executeAutomation(.init(keyword: "invitation", actions: [step]), isOffVariant: false, assistantReady: { true })
        XCTAssertTrue(success)
    }

    func testNoteCommandsStayOutOfHistoryAndTheAssistant() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = state(folder)
        let phrase = "in Mail, always sign with thanks"
        XCTAssertEqual(TranscriptSanitizer.cleanVoiceSegment(phrase), phrase)
        await app.runCommand(phrase)
        await app.runCommand("what are my notes for Mail")
        XCTAssertEqual(app.appNotes.notes.first?.text, "sign with thanks")
        XCTAssertFalse(app.recentCommands.joined().contains("sign with thanks"))
        let log = try String(contentsOf: folder.appendingPathComponent("intent.jsonl"), encoding: .utf8)
        XCTAssertFalse(log.contains("sign with thanks"))
        XCTAssertFalse(Logger(logURL: folder.appendingPathComponent("commands.log")).log(event: "[Queue] '\(phrase)'").contains("sign with thanks"))
    }

    func testRecordingKeepsOnlySuccessfulRequestsAndReplacesAfterConfirmation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder); ActionConfirmation.shared.override = nil }
        let app = state(folder), recorder = app.routineRecorder
        recorder.remember("open Music", results: [result(.openApp("Music"))])
        _ = await recorder.perform(.init(op: .routineRecord), in: app)
        recorder.remember("open Mail", results: [result(.openApp("Mail"))])
        recorder.remember("open Missing", results: [result(.openApp("Missing"), false)])
        recorder.remember("enter my password", results: [result(.desktop(.init(op: .typeText)))])
        recorder.remember("type an api key", results: [result(.desktop(.init(op: .typeText)))])
        recorder.remember("what time is it", results: [result(.systemInfo(.currentTime))])
        recorder.remember("what is the answer", results: [result(.aiQuery("question"), acted: false)])
        for op in [DesktopOp.undo, .assistantOn, .routineSave, .scrollStop, .routineStop] {
            recorder.remember(op.title, results: [result(.desktop(.init(op: op)))])
        }
        recorder.remember("make a short draft", results: [result(.aiQuery("make a short draft"), acted: true)])
        let save = DesktopCommand(op: .routineSave, target: "morning setup")
        let saved = await recorder.perform(save, in: app)
        XCTAssertTrue(saved.success, saved.message)
        let routine = try XCTUnwrap(app.automations.first)
        XCTAssertEqual(routine.actions.map(\.type), [.command, .command])
        XCTAssertEqual(routine.actions.map(\.value), ["open Mail", "make a short draft"])
        XCTAssertEqual(routine.actions.last?.requiresAssistant, true)
        XCTAssertEqual(AutomationStore(fileURL: folder.appendingPathComponent("routines.json")).load(), [routine])
        XCTAssertEqual(app.matchedAutomation(for: "morning setup")?.automation, routine)
        XCTAssertNil(app.matchedAutomation(for: "save that as morning setup"))
        ActionConfirmation.shared.override = { _ in false }
        let denied = await recorder.perform(save, in: app)
        XCTAssertFalse(denied.success)
        XCTAssertEqual(app.automations, [routine])
        ActionConfirmation.shared.override = { _ in true }
        let replaced = await recorder.perform(save, in: app)
        XCTAssertTrue(replaced.success)
        XCTAssertEqual(app.automations.first?.id, routine.id)
        XCTAssertEqual(app.automations.first?.actions.map(\.value), ["make a short draft"])
        let off = await app.executeAutomation(app.automations[0], isOffVariant: false)
        XCTAssertFalse(off)
        XCTAssertTrue(ResponseEngine.shared.lastResponse.contains("Turn on assistant mode"))
    }

    func testLastStepsStopContextAndNames() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = state(folder), recorder = app.routineRecorder
        _ = await recorder.perform(.init(op: .routineRecord), in: app)
        for name in ["Notes", "Music", "Mail"] { recorder.remember("open \(name)", results: [result(.openApp(name))]) }
        _ = await recorder.perform(.init(op: .routineStop), in: app)
        XCTAssertTrue(app.automations.isEmpty)
        for name in ["a", "1a", "scroll down", "stop", "open Safari", "what time is it"] {
            let saved = await recorder.perform(.init(op: .routineSave, target: name), in: app)
            XCTAssertFalse(saved.success, name)
        }
        let saved = await recorder.perform(.init(op: .routineSave, target: "daily setup", value: 2), in: app)
        XCTAssertTrue(saved.success, saved.message)
        XCTAssertEqual(app.automations.first?.actions.map(\.value), ["open Music", "open Mail"])
        for words in ["click it", "open number 3", "the second one"] {
            recorder.remember(words, results: [result(.desktop(.init(op: .click)))])
            let refusal = await recorder.perform(.init(op: .routineSave, target: "other setup"), in: app)
            XCTAssertFalse(refusal.success)
            XCTAssertTrue(refusal.message.contains(words))
        }
        recorder.remember("daily review", results: [result(.aiQuery("daily review"), acted: true)])
        let recursive = await recorder.perform(.init(op: .routineSave, target: "daily review"), in: app)
        XCTAssertFalse(recursive.success)
        let unmarked = await app.executeAutomation(.init(keyword: "review", actions: [.init(type: .command, value: "make a draft")]), isOffVariant: false)
        XCTAssertFalse(unmarked)
        XCTAssertTrue(ResponseEngine.shared.lastResponse.contains("Turn on assistant mode"))
    }
}
