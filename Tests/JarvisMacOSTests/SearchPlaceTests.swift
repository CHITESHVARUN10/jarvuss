import XCTest
@testable import JarvisMacOS

/// The same words go to different places, depending on what is in front.
final class SearchPlaceTests: XCTestCase {
    private func plan(_ text: String, _ front: String? = nil, named: Bool = false) -> [PlannedAction]? { SearchPlace.plan(text, front: front, isNamed: named) }

    func testTheAppInFrontDecidesWhenNoPlaceIsNamed() {
        XCTAssertEqual(plan("search for invoices", "com.google.Chrome"), [.searchWeb(engine: "Google", query: "invoices")])
        XCTAssertEqual(plan("search for invoices", "com.spotify.client"), [.desktop(DesktopCommand(op: .searchChats, target: "invoices", place: "Spotify"))])
        guard case .searchFiles(let request)? = plan("search for invoices", "com.apple.finder")?.first else { return XCTFail("Finder searches files") }
        XCTAssertEqual(request.query, "invoices")
        XCTAssertNil(plan("search for invoices", "com.apple.Notes"), "Its own search field")
        XCTAssertNil(plan("search for invoices", nil))
        XCTAssertNil(plan("search for invoices on google", "com.apple.finder"), "A named place is handled first")
    }

    func testANamedPlaceWinsOverTheAppInFront() {
        XCTAssertEqual(plan("search for shoes on google", "com.apple.finder", named: true), [.searchWeb(engine: "Google", query: "shoes")])
        XCTAssertEqual(plan("search for calculator in spotlight", "com.google.Chrome", named: true), [.desktop(DesktopCommand(op: .spotlight, target: "calculator"))])
        guard case .searchFiles(let request)? = plan("search for pdf files from last week in finder", "com.google.Chrome", named: true)?.first else { return XCTFail("Files") }
        XCTAssertEqual(request.date, .lastWeek)
        XCTAssertNil(plan("search for invoices", "com.apple.finder", named: true))
    }

    func testThePlannerUsesIt() async {
        let web = await ActionPlanner(assistantReady: { false }).plan(from: "search for invoices on google")
        XCTAssertEqual(web, [.searchWeb(engine: "Google", query: "invoices")])
        let files = await ActionPlanner(assistantReady: { true }).plan(from: "search for invoices in finder")
        guard case .searchFiles? = files.first, files.count == 1 else { return XCTFail("\(files)") }
    }
}
