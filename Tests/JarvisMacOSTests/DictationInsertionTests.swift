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

    func testReadbackConfirmsRichTextParagraphsAndNonBreakingSpaces() {
        XCTAssertTrue(DictationInsertion.confirmsPaste(
            " First line.\nSecond line.", previous: "Draft: placeholder", selection: NSRange(location: 6, length: 12),
            current: "Draft:\u{00a0}First line.\n\nSecond line.", currentSelection: nil
        ))
        XCTAssertTrue(DictationInsertion.confirmsPaste(
            "First\r\nSecond", previous: "", selection: nil,
            current: "First\u{2029}Second", currentSelection: nil
        ))
        XCTAssertFalse(DictationInsertion.confirmsPaste(
            "First\nSecond", previous: "Draft: ", selection: NSRange(location: 7, length: 0),
            current: "Draft: First\n\n", currentSelection: nil
        ))
    }

    func testReadbackFindsInsertionWhenTheEditorOmitsOrMisreportsTheSelection() {
        for selection in [nil, NSRange(location: 0, length: 0), NSRange(location: 40, length: 0)] {
            XCTAssertTrue(DictationInsertion.confirmsPaste(
                "new ", previous: "📝 old", selection: selection, current: "📝 new old", currentSelection: nil
            ))
        }
        // The inserted text can overlap the matching prefix and suffix.
        XCTAssertTrue(DictationInsertion.confirmsPaste(
            "ab", previous: "aba", selection: nil, current: "ababa", currentSelection: nil
        ))
        XCTAssertFalse(DictationInsertion.confirmsPaste(
            "new ", previous: "📝 new old", selection: nil, current: "📝 new old", currentSelection: nil
        ))
        XCTAssertFalse(DictationInsertion.confirmsPaste(
            "new ", previous: "📝 old", selection: nil, current: "📝 new OLD", currentSelection: nil
        ))
        XCTAssertFalse(DictationInsertion.confirmsPaste(
            "new", previous: "abcd", selection: nil, current: "axnewyd", currentSelection: nil
        ))
    }

    func testConfirmedInsertDismissesAndMissingFocusShowsCopyCard() async throws {
        for outcome in [DictationInsertion.Outcome.confirmed, .noEditableFocus, .permissionRequired, .unconfirmed] {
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
