import XCTest
@testable import JarvisMacOS

final class SpokenBoundaryTests: XCTestCase {
    func testPromptRoutingExposesCaptureModeWithoutStartingRecording() {
        for text in ["prompt mode", "take down a prompt", "I want to dictate a prompt"] {
            XCTAssertEqual(coreRoutePromptMode(raw: text), "record", text)
        }
        for text in ["write a prompt for my editor saying check the battery", "prompt mode: open Notes"] {
            XCTAssertEqual(coreRoutePromptMode(raw: text), "inline", text)
            XCTAssertNil(coreRouteFallback(raw: text, frontKind: "finder", frontApp: "Finder"))
        }
        for text in ["open the command prompt", "what is a prompt", "clear the prompt"] {
            XCTAssertNil(coreRoutePromptMode(raw: text), text)
        }
    }

    func testRefusedActionsNeverRun() async {
        for ready in [true, false] {
            let planner = ActionPlanner(intentLog: IntentRouterLog(enabled: false), assistantReady: { ready })
            for text in ["don't open the latest PDF", "skip opening Keynote for now", "leave the volume alone"] {
                // The assistant may tell what is meant instead. Without one there is nothing to do.
                let live = await planner.planForExecution(from: text, requestID: UUID(), live: true)
                XCTAssertEqual(live, ready ? [.aiQuery(text)] : nil, text)
                let saved = await planner.plan(from: text)
                XCTAssertEqual(saved, [.aiQuery(text)], text)
            }
        }
    }
}
