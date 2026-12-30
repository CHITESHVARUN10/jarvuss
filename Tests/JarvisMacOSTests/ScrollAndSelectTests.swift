import XCTest
@testable import JarvisMacOS

@MainActor
final class ScrollAndSelectTests: XCTestCase {
    private func pane(_ x: Double, _ y: Double, _ width: Double, _ height: Double, web: Bool = false) -> PageScroller.Pane {
        .init(frame: CGRect(x: x, y: y, width: width, height: height), element: AXUIElementCreateSystemWide(), isWeb: web)
    }

    func testTheNamedPartScrolls() {
        let window = CGRect(x: 0, y: 0, width: 740, height: 625)
        // System Settings: a side list beside the page.
        let panes = [pane(0, 98, 232, 527), pane(232, 52, 508, 573)]
        func chosen(_ place: String, pointer: CGPoint = .zero) -> CGFloat {
            PageScroller.choose(PageScroller.side(place), from: panes, window: window, pointer: pointer).frame.minX
        }
        for place in ["", "right", "right hand side", "right side", "right-hand side"] { XCTAssertEqual(chosen(place), 232, place) }
        for place in ["sidebar", "left", "left hand side", "side bar"] { XCTAssertEqual(chosen(place), 0, place) }
        XCTAssertEqual(chosen("pointer", pointer: CGPoint(x: 100, y: 300)), 0)
        XCTAssertEqual(chosen("pointer", pointer: CGPoint(x: 600, y: 300)), 232)
        // Spotlight has a row of filters above its apps.
        let spotlight = [pane(236, 0, 375, 86), pane(20, 117, 804, 26), pane(0, 158, 844, 459)]
        for place in ["", "right"] { XCTAssertEqual(PageScroller.choose(PageScroller.side(place), from: spotlight, window: CGRect(x: 0, y: 0, width: 844, height: 617), pointer: .zero).frame.minY, 158, place) }
    }

    func testAPageIsScrolledWhereItWasAsked() {
        let window = CGRect(x: 0, y: 0, width: 1000, height: 800), page = pane(0, 80, 1000, 720, web: true)
        func places(_ side: PageScroller.Side, _ pointer: CGPoint = .zero) -> [Double] { PageScroller.choose(side, from: [page], window: window, pointer: pointer).places }
        XCTAssertEqual(places(.main), [0.5, 0.75], "Never the side list when the page is at its end")
        XCTAssertEqual(places(.left).first, 0.09)
        XCTAssertEqual(places(.right).first, 0.91)
        XCTAssertEqual(places(.pointer, CGPoint(x: 250, y: 300)), [0.25])
        XCTAssertEqual(PageScroller.choose(.main, from: [], window: window, pointer: .zero).frame, window)
    }

    func testBarFollowsTheSizeOfThePage() {
        // Half of the page shows, so the whole way is one more view.
        XCTAssertEqual(PageScroller.Bar.rate(track: 400, thumb: 200, view: 500), 1 / 500, accuracy: 0.00001)
    }

    func testSpokenFilesAreFound() {
        let rows = [("Reports", true), ("alpha.png", true), ("beta.jpeg", true), ("gamma.txt", true), ("logo-b.png", true), ("pati.jpg", true), ("zeta.pdf", true), ("later.png", false)]
            .map { (name: $0.0, isVisible: $0.1) }
        func find(_ spoken: String, _ kind: String = "") -> [String] { ListPicker.find(spoken, kind: kind, in: rows).map { rows[$0].name } }
        XCTAssertEqual(find("#4", "image"), ["pati.jpg"], "Only pictures count")
        XCTAssertEqual(find("#3", "image"), ["logo-b.png"])
        XCTAssertEqual(find("#4"), ["gamma.txt"])
        XCTAssertEqual(find("#-1", "image"), ["pati.jpg"], "The last one that shows")
        XCTAssertEqual(find("#6", "image"), [])
        XCTAssertEqual(find("all", "image").count, 5)
        XCTAssertEqual(find("party.JPG"), ["pati.jpg"], "Heard, not spelled")
        XCTAssertEqual(find("beta.jpg"), ["beta.jpeg"])
        XCTAssertEqual(find("logo b.png"), ["logo-b.png"])
        XCTAssertEqual(find("logo"), ["logo-b.png"])
        XCTAssertEqual(find("later.png"), ["later.png"], "A name also finds what is scrolled away")
        for name in ["budget.png", "invoice", "party.pdf"] { XCTAssertEqual(find(name), [], name) }
    }

    func testSelectionStepIsUnderstood() {
        XCTAssertEqual(AgentStep("@select #12 | #15")?.target, "#12 | #15")
        XCTAssertNil(AgentStep("@select"))
        for (text, answer) in [("yeah here I want to select the party.JPG", true), ("yeah that was a good film", false)] { XCTAssertEqual(AppState.isRequest(text), answer, text) }
    }

    /// Works on the real screen: JARVIS_TEST_LISTS=1, while nobody uses the Mac.
    func testRealMacAppsScrollAndSelect() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_TEST_LISTS"] == "1" else { throw XCTSkip("Controls the screen") }
        let live = LiveControl.shared.isEnabled
        LiveControl.shared.isEnabled = true
        defer { LiveControl.shared.isEnabled = live }
        func run(_ command: DesktopCommand) async -> ControllerResult {
            let start = ContinuousClock.now, result = await DesktopController.shared.perform(command)
            print("LIVE \(command.op.rawValue) \(command.target) \(command.place): \(result.message) \(result.success) \((ContinuousClock.now - start) / .milliseconds(1)) ms")
            return result
        }
        func check(_ command: DesktopCommand, _ note: String = "") async { let result = await run(command); XCTAssertTrue(result.success, "\(command) \(result.message) \(note)") }
        func front(_ bundle: String) async { for _ in 0..<60 where FrontApp.shared.target?.bundleIdentifier != bundle { try? await Task.sleep(for: .milliseconds(100)) }; try? await Task.sleep(for: .milliseconds(900)) }

        // The file picker, in a small program of its own when one is given.
        if let host = ProcessInfo.processInfo.environment["JARVIS_TEST_PICKER"], let files = ProcessInfo.processInfo.environment["JARVIS_TEST_FILES"] {
            let picker = Process(), pipe = Pipe()
            (picker.executableURL, picker.arguments, picker.standardOutput) = (URL(fileURLWithPath: host), [files], pipe)
            try picker.run()
            defer { picker.terminate() }
            for _ in 0..<60 where FrontApp.shared.target?.processIdentifier != picker.processIdentifier { try await Task.sleep(for: .milliseconds(100)) }
            try await Task.sleep(for: .milliseconds(1500))
            await check(DesktopCommand(op: .selectItems, target: "#2|#3", place: "image"))
            await check(DesktopCommand(op: .selectItems, target: "party.jpg|logo-b.png"))
            await check(DesktopCommand(op: .selectItems, target: "gamma.txt", value: 1))
            await check(DesktopCommand(op: .selectItems, target: "gamma.txt", value: 2))
            await check(DesktopCommand(op: .click, target: "Open", place: "button"))
            let end = Date().addingTimeInterval(3)
            while picker.isRunning, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(picker.isRunning)
            if !picker.isRunning { print("LIVE picker gave", String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "") }
        }

        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.SystemProfiler.AboutExtension")!)
        await front("com.apple.systempreferences")
        for place in ["", "right hand side", "sidebar"] {
            _ = await run(DesktopCommand(op: .scrollUp, place: place, value: 20))
            await check(DesktopCommand(op: .scrollDown, place: place, value: 2))
            await check(DesktopCommand(op: .scrollUp, place: place, value: 2))
        }
        await check(DesktopCommand(op: .scrollBottom))
        await check(DesktopCommand(op: .scrollTop))
        _ = await run(DesktopCommand(op: .scrollStart, target: "down", place: "right", value: 3))
        try await Task.sleep(for: .milliseconds(900))
        _ = await run(DesktopCommand(op: .scrollStop))

        await check(DesktopCommand(op: .spotlight))
        _ = await run(DesktopCommand(op: .closePanel, target: "Spotlight"))
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Apps.app"))
        for _ in 0..<40 where FrontApp.shared.overlay == nil { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(1000))
        await check(DesktopCommand(op: .scrollDown, place: "Spotlight", value: 3))
        await check(DesktopCommand(op: .scrollUp, value: 3))
        await check(DesktopCommand(op: .closePanel, target: "Spotlight"))
        XCTAssertNil(FrontApp.shared.overlay)
        let opened = await AppController().openAndWaitForLaunch(appName: "Calculator")
        XCTAssertTrue(opened.success)
        await front("com.apple.calculator")
        if let app = FrontApp.shared.target {
            await check(DesktopCommand(op: .pressKey, target: "escape"))
            let before = await EffectCheck(app)
            for sign in "100+100=" { XCTAssertTrue(KeySender.write(String(sign))); try await Task.sleep(for: .milliseconds(25)) }
            let changed = await before.changed(), texts = await ScreenReader.elements(pid: app.processIdentifier).filter { $0.role == "AXStaticText" }.map(\.label)
            print("LIVE calculator:", changed, texts)
            XCTAssertTrue(changed)
            await check(DesktopCommand(op: .dragItem, target: "the calculator", place: "right hand side"))
            app.terminate()
        }
        await check(DesktopCommand(op: .point, target: "dock"))
        await check(DesktopCommand(op: .missionControl))
        try await Task.sleep(for: .milliseconds(900))
        _ = await KeySender.press("escape")
    }

    func testCursorGoesToSpokenPlaces() {
        let area = CGRect(x: 0, y: 0, width: 1000, height: 800)
        XCTAssertEqual(JarvisCursor.point("top left", in: area), CGPoint(x: 14, y: 14))
        XCTAssertEqual(JarvisCursor.point("center", in: area), CGPoint(x: 500, y: 400))
        XCTAssertEqual(JarvisCursor.point("right", in: area)?.y, 400)
        XCTAssertEqual(JarvisCursor.point("top", in: area)?.x, 500)
        for place in ["top left", "top", "top right", "left", "center", "right", "bottom left", "bottom", "bottom right"] {
            XCTAssertTrue(area.contains(JarvisCursor.point(place, in: area)!), place)
        }
        XCTAssertNil(JarvisCursor.point("the moon", in: area))
        XCTAssertEqual(JarvisCursor.step("up", 50, from: CGPoint(x: 500, y: 400), in: area), CGPoint(x: 500, y: 350))
        XCTAssertEqual(JarvisCursor.step("right", 4000, from: CGPoint(x: 500, y: 400), in: area), CGPoint(x: 996, y: 400))
    }

    func testPrivateFileNamesAreOnlyCounted() {
        XCTAssertEqual(ControlTools.listed("Glow.pdf"), "Glow.pdf")
        XCTAssertEqual(ControlTools.listed("my password list.txt"), "a txt file with a private name")
        XCTAssertFalse(ControlTools.listed("notes password.sk-abcdefghijk").contains("sk-"))
        XCTAssertFalse(ListPicker.fits("Chime.mp3", "video"))
    }

    /// Opens a folder of made-up files in a Finder window of its own and moves Jarvis's cursor.
    func testRealFinderAndCursor() async throws {
        guard let folder = ProcessInfo.processInfo.environment["JARVIS_TEST_FINDER"] else { throw XCTSkip("Controls the screen") }
        let live = LiveControl.shared.isEnabled
        LiveControl.shared.isEnabled = true
        defer { LiveControl.shared.isEnabled = live }
        func check(_ command: DesktopCommand) async {
            let start = ContinuousClock.now, result = await DesktopController.shared.perform(command)
            print("LIVE \(command): \(result.message) \(result.success) \((ContinuousClock.now - start) / .milliseconds(1)) ms")
            XCTAssertTrue(result.success, "\(command) \(result.message)")
        }
        let mouse = NSEvent.mouseLocation
        for place in ["top left", "top", "top right", "right", "bottom right", "bottom", "bottom left", "left", "center"] {
            await check(DesktopCommand(op: .moveCursor, target: place))
            XCTAssertNotNil(JarvisCursor.shared.aim)
        }
        let before = try XCTUnwrap(JarvisCursor.shared.placed)
        await check(DesktopCommand(op: .moveCursor, target: "up", place: "again", value: 50))
        XCTAssertEqual(JarvisCursor.shared.placed?.y, before.y - 50)
        XCTAssertEqual(NSEvent.mouseLocation, mouse, "The person's own pointer stays where it is")

        NSWorkspace.shared.open(URL(fileURLWithPath: folder))
        for _ in 0..<60 where FrontApp.shared.target?.bundleIdentifier != "com.apple.finder" { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(1200))
        await check(DesktopCommand(op: .selectItems, target: "#1", place: "image"))
        await check(DesktopCommand(op: .selectItems, target: "only", place: "pdf"))
        await check(DesktopCommand(op: .moveCursor, target: "center", place: "window"))
        await check(DesktopCommand(op: .openItems, target: "only", place: "folder"))
        await check(DesktopCommand(op: .closeWindow))
    }

    /// Selects by heading in a Finder window that is grouped by kind. Never prints a file name.
    func testRealFinderHeadings() async throws {
        guard let folder = ProcessInfo.processInfo.environment["JARVIS_TEST_HEADINGS"] else { throw XCTSkip("Controls the screen") }
        NSWorkspace.shared.open(URL(fileURLWithPath: folder))
        for _ in 0..<60 where FrontApp.shared.target?.bundleIdentifier != "com.apple.finder" { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(1200))
        for (target, place) in [("#1@images", "image"), ("#1", "image"), ("#1@movies", ""), ("only@movies", "video"), ("#1@no such heading", "")] {
            let start = ContinuousClock.now, result = await ListPicker.select([target], kind: place, .replace)
            print("LIVE \(target) \(place): \(result.success) \((ContinuousClock.now - start) / .milliseconds(1)) ms \(result.success ? "" : result.message.replacingOccurrences(of: "‘.*’", with: "…", options: .regularExpression))")
        }
    }
}
