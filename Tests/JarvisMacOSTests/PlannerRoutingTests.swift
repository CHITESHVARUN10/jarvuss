import XCTest
@testable import JarvisMacOS

private final class CountingIntentRouter: IntentRouting {
    var calls = 0
    var answer: [PlannedAction]?
    func route(_ text: String, requestID: UUID) async -> [PlannedAction]? {
        calls += 1
        return answer
    }
}

final class PlannerRoutingTests: XCTestCase {
    override func setUp() { TestSupport.pinRustPipelineOff() }
    override func tearDown() { TestSupport.unpinRustPipeline() }

    func testSimpleCommandsSkipLearnedInference() async {
        let router = CountingIntentRouter()
        let planner = ActionPlanner(intentModelRouter: router, intentLog: IntentRouterLog(enabled: false), assistantReady: { true })
        let fixtures: [(String, [PlannedAction])] = [
            ("open spotify", [.openApp("Spotify")]),
            ("pause", [.mediaControl(.pause)]),
            ("mute", [.volumeControl(.mute)]),
            ("open youtube", [.openURL("https://www.youtube.com")]),
        ]
        for (command, expected) in fixtures {
            let plan = await planner.plan(from: command)
            XCTAssertEqual(plan, expected, command)
        }
        XCTAssertEqual(router.calls, 0)
    }

    func testMisheardNamesRouteWithoutModel() async {
        let router = CountingIntentRouter()
        let planner = ActionPlanner(intentModelRouter: router, intentLog: IntentRouterLog(enabled: false), assistantReady: { true })
        let site = await planner.plan(from: "open chant GPT in breif")
        XCTAssertEqual(site, [.openURLInBrowser(url: "https://chatgpt.com", browser: "Brave Browser")])
        let tabs = await planner.plan(from: "open a new tab in brief")
        XCTAssertEqual(tabs, [.workspace(WorkspaceCommand(operation: .newTab, app: .brave))])
        XCTAssertEqual(router.calls, 0)
    }

    /// The real built-in model, with nothing else to help.
    func testCueHandlesEverydayCommands() async {
        let planner = ActionPlanner(intentLog: IntentRouterLog(enabled: false), assistantReady: { false })
        let fixtures: [(String, [PlannedAction])] = [
            ("open spotify", [.openApp("Spotify")]), ("pause", [.mediaControl(.pause)]), ("play", [.mediaControl(.play)]),
            ("mute", [.volumeControl(.mute)]), ("open youtube", [.openURL("https://www.youtube.com")]),
            ("open spotify and open whatsapp", [.openApp("Spotify"), .openApp("WhatsApp")]),
            ("play Rare Song by AB", [.mediaControl(.playSong("Rare Song by AB"))]),
            ("search youtube for cat videos", [.searchWeb(engine: "YouTube", query: "cat videos")]),
            ("don't open spotify", [.aiQuery("don't open spotify")]),
            // A recording in a chat, in words that no exact rule knows.
            ("kindly play me the voice clip from Asha", [.desktop(DesktopCommand(op: .playMessage, target: "Asha", place: "whatsapp"))]),
            ("play that last voice thing she sent", [.desktop(DesktopCommand(op: .playMessage, place: "whatsapp"))]),
            ("play Message in a Bottle", [.mediaControl(.playSong("Message in a Bottle"))]),
        ]
        // What is on the screen stays with the exact commands.
        for text in ["click on the first result", "click on Google Docs", "search here for running shoes", "type hello world", "scroll down"] {
            let plan = await planner.plan(from: text)
            guard plan.count == 1, case .desktop? = plan.first else { XCTFail("\(text): \(plan)"); continue }
        }
        for (command, expected) in fixtures {
            let plan = await planner.plan(from: command)
            XCTAssertEqual(plan, expected, command)
        }
    }

    func testCompoundCommandStillUsesLearnedRouterAndKeepsAllSteps() async {
        let router = CountingIntentRouter()
        router.answer = [.openApp("Spotify"), .openApp("Safari")]
        let planner = ActionPlanner(intentModelRouter: router, intentLog: IntentRouterLog(enabled: false))
        let plan = await planner.plan(from: "open spotify and open safari")
        XCTAssertEqual(plan, router.answer)
        XCTAssertEqual(router.calls, 1)
    }

    func testCancelledPlanDoesNotStartInference() async {
        let router = CountingIntentRouter()
        let planner = ActionPlanner(intentModelRouter: router, intentLog: IntentRouterLog(enabled: false))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await planner.plan(from: "open spotify and open safari")
        }
        let plan = await task.value
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(router.calls, 0)
    }
}
