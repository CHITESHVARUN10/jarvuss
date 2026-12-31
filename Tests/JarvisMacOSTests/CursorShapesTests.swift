import XCTest
@testable import JarvisMacOS

@MainActor
final class CursorShapesTests: XCTestCase {
    func testStepsForClicksAndShapes() {
        XCTAssertEqual(AgentStep("@doubleclick #12")?.verb, .doubleclick)
        let right = AgentStep("@rightclick 320,240 | Row")
        XCTAssertEqual(right?.point, CGPoint(x: 320, y: 240))
        XCTAssertEqual(right?.note, "Row")
        XCTAssertNil(AgentStep("@doubleclick"))
        XCTAssertEqual(AgentStep("@shape rect 100,100,200,120")?.cursorShape, .rect(CGRect(x: 100, y: 100, width: 200, height: 120)))
        XCTAssertEqual(AgentStep("@shape line 10,20 90,80")?.cursorShape, .line(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 90, y: 80)))
        for wrong in ["@shape rect 100,100,-5,10", "@shape polygon 1,1 2,2", "@shape star 1,1,5,5"] { XCTAssertNil(AgentStep(wrong), wrong) }
    }

    func testClosedShapesEndWhereTheyStart() {
        for shape in [CursorShape.rect(CGRect(x: 0, y: 0, width: 40, height: 20)), .ellipse(CGRect(x: 0, y: 0, width: 40, height: 20)),
                      .polygon([CGPoint(x: 0, y: 0), CGPoint(x: 9, y: 0), CGPoint(x: 5, y: 9)])] {
            guard let line = shape.strokes().first, let first = line.first, let last = line.last else { return XCTFail("\(shape)") }
            XCTAssertEqual(first.x, last.x, accuracy: 0.01)
            XCTAssertEqual(first.y, last.y, accuracy: 0.01)
        }
    }

    func testWaitingEndsWithTheEventTheUserOrTheDeadline() async {
        var looks = 0
        let seen = await CursorSettler.waitUntil(deadline: .seconds(2), interrupted: { false }) { looks += 1; return looks == 3 }
        XCTAssertTrue(seen)
        XCTAssertEqual(looks, 3)
        let stopped = await CursorSettler.waitUntil(deadline: .seconds(2), interrupted: { true }) { XCTFail("Looked after the user took over"); return true }
        XCTAssertFalse(stopped)
        let late = await CursorSettler.waitUntil(deadline: .milliseconds(20), interrupted: { false }) { false }
        XCTAssertFalse(late)
    }
}
