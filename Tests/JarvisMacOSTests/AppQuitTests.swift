import XCTest
@testable import JarvisMacOS

final class AppQuitTests: XCTestCase {
    private typealias Progress = AppController.QuitProgress

    /// WhatsApp drops its window at once but its process lives on for 20 seconds.
    func testAnAppWhoseWindowsAreGoneCountsAsClosedBeforeItsProcessExits() {
        var progress = Progress(hadWindows: true)
        XCTAssertEqual(progress.observe(exited: false, windows: 1, after: .milliseconds(0)), .waiting)
        XCTAssertEqual(progress.observe(exited: false, windows: 0, after: .milliseconds(100)), .waiting)
        XCTAssertEqual(progress.observe(exited: false, windows: 0, after: .milliseconds(700)), .closed)
    }

    func testAWindowThatReturnsWithASaveQuestionIsNotClosed() {
        var progress = Progress(hadWindows: true)
        XCTAssertEqual(progress.observe(exited: false, windows: 0, after: .milliseconds(100)), .waiting)
        XCTAssertEqual(progress.observe(exited: false, windows: 1, after: .milliseconds(300)), .waiting)
        XCTAssertEqual(progress.observe(exited: false, windows: 0, after: .milliseconds(700)), .waiting)
        XCTAssertEqual(progress.observe(exited: false, windows: 1, after: .seconds(6)), .blocked)
    }

    func testAnAppWithoutWindowsClosesOnlyWhenItExits() {
        var progress = Progress(hadWindows: false)
        XCTAssertEqual(progress.observe(exited: false, windows: 0, after: .seconds(1)), .waiting)
        XCTAssertEqual(progress.observe(exited: false, windows: 0, after: .seconds(3)), .closing)
        XCTAssertEqual(progress.observe(exited: true, windows: 0, after: .seconds(1)), .closed)
    }
}
