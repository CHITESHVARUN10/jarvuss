import AppKit
import XCTest
@testable import JarvisMacOS

final class SketchTests: XCTestCase {
    private func bounds(_ line: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
                        file: StaticString = #filePath, line number: UInt = #line) {
        guard let box = Sketch(line)?.path.boundingBoxOfPath else { return XCTFail(line, file: file, line: number) }
        for (actual, expected) in zip([box.minX, box.minY, box.width, box.height], [x, y, width, height]) {
            XCTAssertEqual(actual, expected, accuracy: 0.01, line, file: file, line: number)
        }
    }

    func testShapesAndOldStrokes() {
        bounds("circle 15,20,5", 10, 15, 10, 10)
        bounds("ellipse 10, 10 4 8", 6, 2, 8, 16)
        bounds("rect 5 6 50 40", 5, 6, 50, 40)
        bounds("rect 5 6 50 40 8", 5, 6, 50, 40)
        bounds("line -50 150 150 -50", -50, -50, 200, 200)
        XCTAssertEqual(Sketch("0,1 2,3 4,5 ; 20,20 30,40"), Sketch("path M0 1L2 3 4 5M20 20L30 40"))
    }

    func testModifiersAndInk() throws {
        let shape = try XCTUnwrap(Sketch("ThIcK #F0a FiLl ReCT 0 0 10 10"))
        XCTAssertEqual(shape.width, 10)
        XCTAssertTrue(shape.fills)
        XCTAssertEqual(shape, Sketch("fill #ff00AA thick rect 0 0 10 10"))
        XCTAssertEqual(shape.color, CGColor(srgbRed: 1, green: 0, blue: 2.0 / 3, alpha: 1))
        let line = "line 0 0 1 1"
        let plain = try XCTUnwrap(Sketch(line))
        XCTAssertEqual(plain.width, 5)
        XCTAssertFalse(plain.fills)
        XCTAssertEqual(plain.color, CGColor(srgbRed: 0.58, green: 0.91, blue: 0.88, alpha: 1))
        XCTAssertEqual(plain, Sketch("Mint " + line))
        XCTAssertEqual(Sketch("gray " + line), Sketch("Grey " + line))
        for name in "white black grey red orange yellow green mint teal cyan blue indigo purple pink brown gold".split(separator: " ") {
            XCTAssertEqual(Sketch("\(name) thin " + line)?.width, 2.5, String(name))
        }
    }

    func testText() throws {
        let label = try XCTUnwrap(Sketch(" Gold TEXT 3, 5, 8 Hello,  world! 🐈 "))
        XCTAssertTrue(label.path.isEmpty)
        XCTAssertEqual(label.text, "Hello,  world! 🐈")
        XCTAssertEqual(label.textOrigin, CGPoint(x: 3, y: 5))
        XCTAssertEqual(label.textSize, 8)
    }

    func testMovesLinesAndClose() {
        bounds("path M.5-3 10 1e-2H15 20V12 17L5 5Z", 0.5, -3, 19.5, 20)
        bounds("path m5 10 5 5h10 5v5 10l5 5 -2 -2z l-5-10", 0, 0, 30, 35)
        XCTAssertEqual(Sketch("path M1 2 h3 v4 z")?.path.currentPoint, CGPoint(x: 1, y: 2))
    }

    func testCurvesAndReflections() {
        bounds("path M0 0 C0 10 10 10 10 0 S20 -10 20 0", 0, -7.5, 20, 15)
        bounds("path M0 0 c0 10 10 10 10 0 s10 -10 10 0 10 10 10 0", 0, -7.5, 30, 15)
        bounds("path M0 0 Q10 20 20 0 T40 0", 0, -10, 40, 20)
        bounds("path M0 0 q10 20 20 0 t20 0 20 0", 0, -10, 60, 20)
        bounds("path M0 0Q10 20 20 0L25 0T40 0", 0, 0, 40, 10)
    }

    func testArcs() {
        bounds("path M0 0 a5 5 0 01 10 10", 0, -2.071, 12.071, 12.071)
        bounds("path M0 0 A5 10 90 0 0 20 0", 0, 0, 20, 5)
        bounds("path M10 0 A10 10 0 1 0 0 10", -10, -10, 20, 20)
        bounds("path M0 0 a10 5 0 0120 0 10 5 0 01-20 0", 0, -5, 20, 10)
        bounds("path M0 0 A0 4 0 0 1 7 8", 0, 0, 7, 8)
    }

    func testRejectsBadLines() {
        for line in [
            "", "  ", "blue", "star 0 0", "#12 line 1 2 3 4", "#ggg line 1 2 3 4", "red green circle 1 2 3",
            "fill fill rect 1 1 2 2", "thin thick line 1 2 3 4", "thin text 1 1 3 hi", "fill text 1 1 3 hi",
            "line 1 2 3", "line 1 2 3 4 5", "line 1,,2,3,4", "line 1 1 1 1", "line 0 0 151 0",
            "circle 0 0 0", "circle 140 0 11", "ellipse 5 5 8 -1", "rect 1 2 0 4", "rect 100 0 51 1",
            "rect 0 0 1 2 -1", "text 1 1 3", "text 0 0 0 hi", "text 1 2 101 hi", "text 0 0 3 a\nb",
            "1,2", "1,2 3", "1 2 3 4", "1,2 3,4;5,6", "1,2 3,4;", "1,2 3,4;;1,2 3,4", "path", "path M1 2Z",
            "path L0 0", "path M0 0 X1 2", "path M0 0 L1 2,", "path M0 0L1e- 2", "path M0 0L. 1",
            "path M0 0H-51", "path M150 0l1 1", "path M1 1C2 3 4 151 8 9", "path M0 0A4 4 0 21 3 4",
            "line NaN 0 1 1", "circle 2 3 inf", "path M0 0L1e999 2", "path M0 0A1e-320 5 0 01 1 2"
        ] { XCTAssertNil(Sketch(line), line) }
    }

    func testLimits() {
        let label = "text 0 0 5 " + String(repeating: "a", count: 80)
        let line = "line 0 0 1 2".padding(toLength: 4000, withPad: " ", startingAt: 0)
        let path = "path M0 0" + String(repeating: "H1H0", count: 750)
        for good in [label, line, path] { XCTAssertNotNil(Sketch(good)) }
        for bad in [label + "b", line + " ", path + "Z"] { XCTAssertNil(Sketch(bad)) }
    }

    @MainActor
    func testLayers() throws {
        let box = CGRect(x: 10, y: 20, width: 300, height: 200)
        let shape = try XCTUnwrap(Sketch("fill thin rect 5 10 20 30"))
        let layer = try XCTUnwrap(shape.layer(in: box, scale: 2, animated: true) as? CAShapeLayer)
        XCTAssertEqual(layer.path?.boundingBoxOfPath, CGRect(x: 70, y: 140, width: 40, height: 60))
        XCTAssertEqual(layer.lineWidth, 2.5)
        XCTAssertEqual(layer.fillColor?.alpha ?? 0, 0.85, accuracy: 0.001)
        let draw = try XCTUnwrap(layer.animation(forKey: "draw"))
        XCTAssertTrue((0.25...1.1).contains(draw.duration))
        XCTAssertNotNil(layer.animation(forKey: "fill"))
        XCTAssertNil(shape.layer(in: box, scale: 2, animated: false).animationKeys())
        let text = try XCTUnwrap(Sketch("text 5 10 8 Cat")?.layer(in: box, scale: 2, animated: false) as? CATextLayer)
        XCTAssertEqual(text.frame.minX, 70)
        XCTAssertEqual(text.frame.maxY, 200)
        XCTAssertEqual(text.contentsScale, 2)
    }

    func testWindowCoordinates() {
        let window = CGRect(x: 10, y: 20, width: 1270, height: 700)
        for line in ["path M10 20H1280V720h-1270v-700", "rect 10 20 1270 700", "circle 360 370 350",
                     "ink 10,20 1280,720", "10,20 1280,720", "text 800 600 24 Here", "box 10 20 1270 700"] {
            XCTAssertNil(Sketch(line), line)
            XCTAssertNotNil(Sketch(line, bounds: window), line)
        }
        for line in ["path M10 20h1271", "path M10 20V19", "line 9 21 50 21", "ink 10,20 10,721",
                     "highlight 1000 100 281 20", "bubble 10 20 100 20 721 A", "write 10 19 8 A"] {
            XCTAssertNil(Sketch(line, bounds: window), line)
        }
    }

    @MainActor
    func testPenShapes() throws {
        let map = CGAffineTransform(a: 6, b: 0, c: 0, d: -6, tx: 40, ty: 700)
        let visible = CGRect(x: 0, y: 0, width: 700, height: 700)
        for line in ["thin red underline 10 20 70", "strike 10 20 70", "fill gold box 3 4 40 70",
                     "scribble 5 8 60 20", "arrow 5 70 25 30", "ink 1,1 1,1 2,3 70,80;30,40 90,99",
                     "highlight 5 10 50 5", "thick blue write 5 8 7 Hello | again"] {
            let sketch = try XCTUnwrap(Sketch(line), line)
            XCTAssertEqual(sketch, Sketch(line))
            XCTAssertTrue((0.01...1.1).contains(sketch.duration(transform: map)))
            let still = sketch.layer(transform: map, visible: visible, scale: 2, animated: false)
            XCTAssertNil(still.animationKeys())
            for layer in still.sublayers ?? [] {
                XCTAssertNil(layer.animationKeys())
                XCTAssertNil(layer.mask)
            }
        }
        let arrow = try XCTUnwrap(Sketch("thin arrow 5 70 25 30"))
        let parts = try XCTUnwrap(arrow.layer(transform: map, visible: visible, scale: 2, animated: true).sublayers as? [CAShapeLayer])
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.first?.path?.currentPoint, CGPoint(x: 190, y: 520))
        XCTAssertEqual(parts.last?.lineWidth, 2.5)
        let shaft = try XCTUnwrap(parts.first?.animation(forKey: "draw"))
        let head = try XCTUnwrap(parts.last?.animation(forKey: "draw"))
        XCTAssertEqual(head.fillMode, .backwards)
        XCTAssertEqual(shaft.duration + head.duration, arrow.duration(transform: map), accuracy: 0.001)
    }

    @MainActor
    func testReveals() throws {
        let area = CGRect(x: 0, y: 0, width: 500, height: 500)
        let ink = try XCTUnwrap(Sketch("ink 0,0 5,15 15,5;20,20 25,25"))
        var knots = [CGPoint]()
        ink.path.applyWithBlock { step in
            if step.pointee.type == .addCurveToPoint { knots.append(step.pointee.points[2]) }
        }
        XCTAssertEqual(knots, [CGPoint(x: 5, y: 15), CGPoint(x: 15, y: 5), CGPoint(x: 25, y: 25)])
        let strokes = try XCTUnwrap(ink.layer(in: area, scale: 2, animated: true).sublayers)
        XCTAssertEqual(strokes.count, 2)
        XCTAssertNotNil(strokes.first?.mask?.animation(forKey: "draw"))
        XCTAssertEqual(strokes.last?.mask?.animation(forKey: "draw")?.fillMode, .backwards)
        let marker = try XCTUnwrap(Sketch("highlight 10 10 20 10")?.layer(in: area, scale: 2, animated: true) as? CAShapeLayer)
        XCTAssertEqual(marker.fillColor?.alpha ?? 0, 0.38, accuracy: 0.001)
        XCTAssertEqual(marker.shadowOpacity, 0)
        XCTAssertEqual(marker.mask?.anchorPoint.x, 0)
        let writing = try XCTUnwrap(Sketch("write 10 20 8 One | Two")?.layer(in: area, scale: 2, animated: true).sublayers)
        XCTAssertEqual(writing.count, 2)
        XCTAssertEqual(writing.first?.frame.maxY, 400)
        XCTAssertEqual(writing.first?.mask?.anchorPoint.x, 0)
        XCTAssertEqual(writing.last?.mask?.animation(forKey: "sweep")?.fillMode, .backwards)
    }

    @MainActor
    func testBubbleFitsVisibleScreen() throws {
        let area = CGRect(x: 80, y: 50, width: 460, height: 340)
        for unit: CGFloat in [0.5, 6, 12] {
            let map = CGAffineTransform(a: unit, b: 0, c: 0, d: -unit, tx: 85, ty: 360)
            for line in ["bubble -20 -20 50 140 140 First line | Second line",
                         "fill yellow bubble 95 95 40 none none " + String(repeating: "A", count: 400)] {
                let sketch = try XCTUnwrap(Sketch(line))
                let layer = sketch.layer(transform: map, visible: area, scale: 2, animated: true)
                XCTAssertTrue(area.contains(layer.frame))
                XCTAssertNotNil(layer.animation(forKey: "pop") as? CASpringAnimation)
                let rows = try XCTUnwrap(layer.sublayers as? [CATextLayer])
                XCTAssertGreaterThanOrEqual(rows.count, 2)
                var content = ""
                for row in rows {
                    XCTAssertTrue(layer.bounds.contains(row.frame), "\(row.frame) in \(layer.bounds)")
                    let label = try XCTUnwrap(row.string as? NSAttributedString)
                    let font = try XCTUnwrap(label.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
                    XCTAssertTrue((15...18).contains(font.pointSize))
                    content += label.string
                }
                XCTAssertEqual(content.replacingOccurrences(of: " ", with: ""), sketch.fills ? String(repeating: "A", count: 400) : "FirstlineSecondline")
            }
        }
    }

    @MainActor
    func testDenseBubbleKeepsEveryCharacter() throws {
        let area = CGRect(x: 30, y: 15, width: 320, height: 180)
        for words in [String(repeating: "😀", count: 400), String(repeating: "x|", count: 200)] {
            let sketch = try XCTUnwrap(Sketch("bubble 0 0 30 none none " + words))
            let panel = sketch.layer(transform: .identity, visible: area, scale: 2, animated: false)
            let labels = try XCTUnwrap(panel.sublayers as? [CATextLayer])
            XCTAssertTrue(labels.allSatisfy { panel.bounds.contains($0.frame) })
            XCTAssertEqual(labels.compactMap { ($0.string as? NSAttributedString)?.string }.joined(), words.filter { $0 != "|" })
        }
    }

    @MainActor
    func testPenLimits() throws {
        let writing = "write 1 2 5 " + String(repeating: "a", count: 120)
        XCTAssertEqual(Sketch(writing)?.duration(transform: .identity), 2)
        for line in ["ink 1,1", "ink 1,1 1,1", "ink 0,0 1,1;", "ink 1 2 3 4", "write 0 0 1 | ", writing + "a",
                     "bubble 0 0 20 none 0 hi", "bubble 0 0 5 none none", "bubble 0 0 10 0 0 " + String(repeating: "x", count: 401),
                     "arrow 0 0 0 0", "underline 1 2 -1", "strike 0 0 0", "box 0 0 1 0", "highlight 0 0 1 1e999",
                     "scribble 10 10 20 -1", "fill arrow 1 2 3 4"] {
            XCTAssertNil(Sketch(line), line)
        }
    }

    func testMangledInput() {
        let alphabet = Array("MLHVCSQTAZmlhvcsqtaz01,;3. -+eE#\t🙂\u{0301}\0")
        let prefixes = ["path M0 0", "path M1 1a5 5 0 0", "rect 1 2 ", "text 0 0 ", "", "ink 0,1 ", "write 1 2 ",
                        "highlight 1 2 ", "underline 1 ", "strike 2 ", "scribble 1 2 ", "box 0 0 ", "arrow 1 2 ", "bubble 0 0 2 "]
        for i in 0..<1400 {
            let prefix = prefixes[i % prefixes.count]
            let noise = String((0..<(i % 80)).map { _ in alphabet.randomElement()! })
            _ = Sketch(prefix + noise)
        }
    }
}
