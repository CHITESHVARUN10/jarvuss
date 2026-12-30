import XCTest
@testable import JarvisMacOS

@MainActor
final class ListPickerTests: XCTestCase {
    func testPositionsCountVisibleRowsButAllIncludesHiddenRows() {
        let rows = (1...9).map { (name: "Frame-\($0).png", isVisible: $0 == 3 || $0 == 7) }
        func find(_ spoken: String) -> [Int] { ListPicker.find(spoken, kind: "", in: rows) }
        XCTAssertEqual(find("#1"), [2])
        XCTAssertEqual(find("#-1"), [6])
        XCTAssertEqual(find("#9"), [])
        XCTAssertEqual(find("all"), Array(rows.indices))
    }

    func testOnlyPrefersASingleVisibleMatchThenASingleMatchInTheList() {
        let rows = [("Frost.pdf", false), ("Glow.pdf", true), ("Dusk.mov", false), ("Mist.png", true)]
            .map { (name: $0.0, isVisible: $0.1) }
        XCTAssertEqual(ListPicker.find("only", kind: "pdf", in: rows), [1])
        XCTAssertEqual(ListPicker.find("only", kind: "file", in: rows), [])
        XCTAssertEqual(ListPicker.find("only", kind: "video", in: rows), [2])
        XCTAssertEqual(ListPicker.find("only", kind: "audio", in: rows), [])
    }

    func testNamesNeedASingleBestMatch() {
        let rows = ["Pebble.pdf", "Pebble.png", "Pebbles.png", "Ripple.png", "Rimple.png"]
            .map { (name: $0, isVisible: true) }
        func find(_ spoken: String) -> [Int] { ListPicker.find(spoken, kind: "", in: rows) }
        XCTAssertEqual(find("pebble.png"), [1])
        XCTAssertEqual(find("pebbles"), [2])
        XCTAssertEqual(find("pebble"), [], "Two files have the same stem")
        XCTAssertEqual(find("pebb"), [], "Several names share the prefix")
        XCTAssertEqual(find("rippel.png"), [3])
        XCTAssertEqual(find("ritple.png"), [], "Two spellings are equally close")
    }

    func testSectionHeadings() {
        XCTAssertTrue(ListPicker.isUnder("movie", "Movies"))
        XCTAssertTrue(ListPicker.isUnder("pictures", "Images"))
        XCTAssertTrue(ListPicker.isUnder("pdf", "PDF Documents"))
        XCTAssertFalse(ListPicker.isUnder("movie", ""))
        XCTAssertFalse(ListPicker.isUnder("movie", "Images"))
    }

    func testFileKinds() {
        for (kind, match, other) in [
            ("image", "Prism.png", "Prism.mov"),
            ("screenshot", "Screenshot Prism.png", "Prism.png"),
            ("video", "Orbit.mov", "Orbit.png"),
            ("pdf", "Sketch.pdf", "Sketch.txt"),
            ("folder", "Sketches", "Sketches.pdf"),
            ("document", "Outline.txt", "Outline.png"),
            ("spreadsheet", "Grid.csv", "Grid.txt"),
            ("presentation", "Pitch.pptx", "Pitch.pdf"),
            ("audio", "Chime.mp3", "Chime.png"),
            ("jpg", "Flare.jpeg", "Flare.png"),
            ("jpeg", "Flare.jpg", "Flare.png"),
            ("png", "Flare.PNG", "Flare.jpg"),
            ("csv", "Grid.csv", "Grid.xlsx")
        ] {
            XCTAssertTrue(ListPicker.fits(match, kind), "\(match) should match \(kind)")
            XCTAssertFalse(ListPicker.fits(other, kind), "\(other) should not match \(kind)")
        }
        XCTAssertFalse(ListPicker.fits("Screenshot Prism.txt", "screenshot"))
        XCTAssertTrue(ListPicker.fits("Outline.pdf", "document"))
        for kind in ["", "file", "mail", "note"] { XCTAssertTrue(ListPicker.fits("Ripple", kind), kind) }
    }

    func testOpenStepNeedsATarget() throws {
        let step = try XCTUnwrap(AgentStep("@open photo.jpg"))
        XCTAssertEqual(step.verb, .open)
        XCTAssertEqual(step.target, "photo.jpg")
        XCTAssertEqual(step.title, "Opening photo.jpg")
        XCTAssertNil(AgentStep("@open"))
        XCTAssertNil(AgentStep("@open   \t"))
    }

    func testListCommandDescriptionsIncludeTheHeading() {
        XCTAssertEqual(DesktopCommand(op: .openItems, target: "#1@images", place: "image").description, "Open image 1 under images")
        XCTAssertEqual(DesktopCommand(op: .selectItems, target: "#1@images", place: "image").description, "Select image 1 under images")
        XCTAssertEqual(DesktopCommand(op: .openItems, target: "only@movies").description, "Open the file under movies")
        XCTAssertEqual(DesktopCommand(op: .selectItems, target: "only@movies", place: "video").description, "Select the video under movies")
    }
}
