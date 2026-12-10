import XCTest
@testable import JarvisMacOS

@MainActor
final class DictationInsertionTests: XCTestCase {
    func testReadbackConfirmsReplacementAtUTF16Selection() {
        XCTAssertTrue(DictationInsertion.confirmsPaste("new", previous: "📝 old", selection: NSRange(location: 3, length: 3),
                                                      current: "📝 new", currentSelection: nil))
        XCTAssertFalse(DictationInsertion.confirmsPaste("new", previous: "new old", selection: NSRange(location: 4, length: 3),
                                                       current: "new old", currentSelection: nil))
        XCTAssertFalse(DictationInsertion.confirmsPaste("new", previous: nil, selection: nil,
                                                       current: "new", currentSelection: nil))
    }

    func testConfirmedInsertDismissesAndMissingFocusShowsCopyCard() async throws {
        for outcome in [DictationInsertion.Outcome.confirmed, .noEditableFocus, .unconfirmed] {
            let suite = "jarvis-dictation-insert-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            var phase = AppPhase.Ready
            let controller = DictationController(defaults: defaults, capture: DictationCapture(
                phase: { phase },
                start: { phase = .Recording; return true },
                stop: { phase = .Processing },
                cancel: { phase = .Ready }
            ), presentsUI: false, releaseTransientMic: {}, insert: { text in
                XCTAssertEqual(text, "Meeting starts soon.")
                return outcome
            })
            defer {
                controller.dismissTranscript()
                defaults.removePersistentDomain(forName: suite)
            }
            controller.toggleDictation()
            controller.toggleDictation()
            controller.receiveDictationTranscript("meeting starts soon", speechSeconds: 2)
            XCTAssertFalse(controller.showsTranscriptResult)
            let deadline = ContinuousClock.now + .seconds(1)
            while controller.phase == .TranscriptReady, !controller.showsTranscriptResult,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let fallback = outcome != .confirmed
            XCTAssertEqual(controller.showsTranscriptResult, fallback)
            XCTAssertEqual(controller.phase, fallback ? .TranscriptReady : .Ready)
            XCTAssertEqual(controller.lastPolished, "Meeting starts soon.")
            if fallback { XCTAssertEqual(controller.transcript, "Meeting starts soon.") }
        }
    }
}
