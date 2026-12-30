import XCTest
@testable import JarvisMacOS

final class ChatOpenerTests: XCTestCase {
    @MainActor
    func testOnlyConfiguredAppsAreEligible() async {
        XCTAssertTrue(ChatOpener.supports("whats app"))
        XCTAssertTrue(ChatOpener.supports("net.whatsapp.WhatsApp"))
        for app in ["Messages", "Telegram", "Slack", "Discord", "WhatsApp Web", ""] {
            XCTAssertFalse(ChatOpener.supports(app))
        }
    }

    func testExactNameWinsRegardlessOfOrderCaseOrSpacing() {
        XCTAssertEqual(ChatOpener.choose(" SAM  Lee ", from: ["Sam Lee Jr", "sam Lee", "Lee Sam"]), .one(1))
    }

    func testOneWholeWordOrPhraseOnly() {
        let rows = ["Samuel", "Samantha Lee", "Dr Sam Lee Jr"]
        XCTAssertEqual(ChatOpener.choose("Sam", from: rows), .one(2))
        XCTAssertEqual(ChatOpener.choose("Sam Lee", from: rows), .one(2))
        XCTAssertEqual(ChatOpener.choose("am", from: rows), .none)
        XCTAssertEqual(ChatOpener.choose("Sam Jr", from: rows), .none)
    }

    func testAmbiguityCountsPeopleEvenWhenNamesAreIdentical() {
        XCTAssertEqual(ChatOpener.choose("Sam", from: ["Sam A", "Sam B", "Samuel"]), .several(2))
        XCTAssertEqual(ChatOpener.choose("Sam", from: ["Sam", "SAM", "Sam B"]), .several(2))
    }

    func testNoGuessWhenResultsAreMissingOrUnreadable() {
        XCTAssertEqual(ChatOpener.choose("Sam", from: []), .none)
        XCTAssertEqual(ChatOpener.choose("", from: ["Sam"]), .none)
        XCTAssertEqual(ChatOpener.choose("Sam", from: ["Sam", nil]), .incomplete)
        XCTAssertEqual(ChatOpener.choose("Sam", from: ["  ", "Sam Lee"]), .incomplete)
    }

    func testDoesNotFoldDistinctNamesTogether() {
        XCTAssertEqual(ChatOpener.choose("Jose", from: ["José", "Josef"]), .none)
        XCTAssertEqual(ChatOpener.choose("李", from: ["李华", "李"]), .one(1))
    }
}
