import AppKit
import SwiftUI
import XCTest
@testable import JarvisMacOS

final class AnswerCardTests: XCTestCase {
    static let long = ["LEFT SIDEBAR (projects and threads)", "Search: finds a thread", "Projects: garden_app, robo, photos, recipes, house, stereo and six more with their threads below them",
        "Each thread has Snooze, Settle and New thread buttons", "# Middle"] + (1...16).map { "Row \($0): a longer explanation that needs more than one line in a narrow column of a card" }

    func testRowsBecomeHeadingsAndNames() {
        let content = CardContent(title: "Screen", rows: Self.long)
        XCTAssertEqual(content.parts.map(\.heading), ["Left sidebar (projects and threads)", "Middle"])
        XCTAssertEqual(content.parts[0].rows[0].name, "Search")
        XCTAssertEqual(content.parts[0].rows[0].detail, "finds a thread")
        for plain in ["USB", "HDMI 1", "Home (connected)", "Weekly Report", "#4 is next"] { XCTAssertNil(CardContent.heading(plain), plain) }
        XCTAssertEqual(CardContent(title: "On your screen", rows: ["Search: finds a thread", "SETTINGS"], numbered: true).parts[0].rows.map(\.number), [1, 2])
    }

    @MainActor func testTheCardIsAlwaysAsTallAsItsText() {
        for rows in [["Home (connected)", "Office"], Self.long, Array(Self.long.prefix(12)), Self.long + Self.long] {
            let content = CardContent(title: "Screen", rows: rows)
            for widest in [400.0, 900.0] {
                let layout = CardLayout(content, tallest: 620, widest: widest)
                let size = NSHostingView(rootView: AnswerCardView(content: content, layout: layout) {}).fittingSize
                XCTAssertLessThanOrEqual(size.height, 620 + 52, "The words must not run out of the card")
                XCTAssertGreaterThan(size.height, layout.height + 50)
                XCTAssertLessThanOrEqual(size.width, max(widest, 366) + 52)
                XCTAssertEqual(layout.columns.flatMap { $0 }.flatMap(\.rows).count, content.parts.flatMap(\.rows).count)
            }
        }
    }

    func testLabelsStayApart() {
        let area = CGRect(x: 0, y: 0, width: 1500, height: 900), size = CGSize(width: 220, height: 50)
        var taken: [CGRect] = []
        for target in [CGRect(x: 1200, y: 300, width: 200, height: 24), CGRect(x: 1200, y: 330, width: 200, height: 24), CGRect(x: 1200, y: 360, width: 200, height: 24), CGRect(x: 10, y: 870, width: 20, height: 20)] {
            let place = ScreenMarks.free(size, beside: target, gap: 44, in: area, taken: taken)
            XCTAssertTrue(area.contains(place))
            XCTAssertFalse(place.intersects(target))
            for other in taken { XCTAssertFalse(place.intersects(other), "\(place) covers \(other)") }
            taken += [place, target]
        }
        XCTAssertTrue(ScreenMarks.wantsAll("I want you to point every element and tell me the purpose of it"))
        XCTAssertFalse(ScreenMarks.wantsAll("how do I start a new message"))
    }

    func testNotNowIsKeptWhole() {
        for text in ["not now", "Not now", "click not now"] { XCTAssertEqual(TranscriptSanitizer.cleanVoiceSegment(text)?.lowercased(), text.lowercased()) }
        for (said, name) in [("press next", "next"), ("Click on the skip", "skip"), ("not now", "not now"), ("press", "press")] { XCTAssertEqual(ScreenNames.unpressed(said), name) }
        XCTAssertEqual(TranscriptSanitizer.cleanVoiceSegment("open Safari now"), "open Safari")
    }
}
