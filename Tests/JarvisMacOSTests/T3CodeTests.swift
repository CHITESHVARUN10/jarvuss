import XCTest
@testable import JarvisMacOS

final class T3CodeTests: XCTestCase {
    private func desktop(_ text: String) -> [DesktopCommand] {
        (corePrepareCommandPlan(raw: text).actions.map(RustPipeline.map) ?? []).compactMap { if case .desktop(let command) = $0 { command } else { nil } }
    }

    func testThreadCommandsReachT3Code() {
        XCTAssertEqual(desktop("Open the thread that is running in T3 code in Garden code"), [DesktopCommand(op: .threadOpen, target: "#running", place: "Garden code")])
        XCTAssertEqual(desktop("in the I want you to create a new trade in project garden"), [DesktopCommand(op: .threadNew, place: "garden")])
        XCTAssertEqual(desktop("open the terminal in T3 code"), [DesktopCommand(op: .t3Key, target: "terminal.toggle", value: 1)])
        XCTAssertEqual(DesktopCommand(op: .threadOpen, target: "#running", place: "garden").description, "Open the thread that is running in ‘garden’")
    }

    func testARowNamesItsStateAndProject() {
        XCTAssertTrue(T3Code.parse("Fix login, tests, Working, garden_app", title: "Fix login, tests", project: "garden_app") == ("garden_app", "Working"))
        XCTAssertTrue(T3Code.parse("Fix login, garden_app", title: "Fix login", project: "garden_app") == ("garden_app", ""))
        XCTAssertTrue(T3Code.parse("Fix login, Pending Approval, stereo", title: "Fix login", project: nil) == ("stereo", "Pending Approval"))
    }

    func testTheUsersOwnShortcutIsPressed() {
        let file = Data(#"[{"key":"mod+shift+y","command":"diff.toggle"},{"key":"ctrl+shift+,","command":"composer.decreaseEffort"},{"key":"strange","command":"chat.new"}]"#.utf8)
        XCTAssertEqual(T3Code.shortcut("diff.toggle", in: file), "cmd+shift+y")
        XCTAssertEqual(T3Code.shortcut("composer.decreaseEffort", in: file), "ctrl+shift+,")
        XCTAssertEqual(T3Code.shortcut("chat.new", in: file), "cmd+n")
        XCTAssertEqual(T3Code.shortcut("sidebar.toggle", in: nil), "cmd+b")
        XCTAssertNil(T3Code.shortcut("unknown", in: file))
    }

    /// Reads the real sidebar without changing anything: JARVIS_TEST_T3=1.
    @MainActor func testReadsTheRealSidebar() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_TEST_T3"] != nil else { throw XCTSkip("Needs T3 Code.") }
        let app = try XCTUnwrap(NSWorkspace.shared.runningApplications.first(where: T3Code.isT3))
        let clock = ContinuousClock.now
        let read = await T3Code.read(app)
        let bar = try XCTUnwrap(read)
        print("LIVE T3: \(bar.projects.count) projects, \(bar.rows.count) threads, \(bar.rows.filter(\.isWorking).count) working, \(bar.rows.filter(\.isCurrent).count) current, add \(bar.projects.filter { $0.add != nil }.count), search \(bar.search != nil), \(ContinuousClock.now - clock)")
        XCTAssertFalse(bar.rows.isEmpty)
        XCTAssertFalse(bar.rows.contains { $0.project.isEmpty || $0.title.isEmpty })
    }

    /// Opens another thread and a new one, then goes back: JARVIS_TEST_T3=move, JARVIS_TEST_T3_PROJECT=<name>.
    @MainActor func testMovesBetweenRealThreads() async throws {
        let values = ProcessInfo.processInfo.environment
        guard values["JARVIS_TEST_T3"] == "move", let project = values["JARVIS_TEST_T3_PROJECT"] else { throw XCTSkip("Needs T3 Code.") }
        let app = try XCTUnwrap(NSWorkspace.shared.runningApplications.first(where: T3Code.isT3))
        let read = await T3Code.read(app)
        let rows = try XCTUnwrap(read).rows, now = try XCTUnwrap(rows.first(where: \.isCurrent)), other = try XCTUnwrap(rows.first { !$0.isCurrent && $0.title != now.title })
        func run(_ name: String, _ command: DesktopCommand) async {
            let clock = ContinuousClock.now, result = await T3Code.perform(command)
            print("LIVE T3 \(name): \(result.success) \(result.verification) in \(ContinuousClock.now - clock)\(result.success ? "" : " " + result.message)")
            XCTAssertTrue(result.success, name)
        }
        await run("open", DesktopCommand(op: .threadOpen, target: other.title, place: other.project))
        await run("back", DesktopCommand(op: .threadOpen, target: now.title, place: now.project))
        await run("list", DesktopCommand(op: .threadList, target: "#running"))
        await run("new through the picker", DesktopCommand(op: .threadNew))
        try await Task.sleep(for: .milliseconds(700))
        await run("project", DesktopCommand(op: .threadNew, place: project))
        await run("return", DesktopCommand(op: .threadOpen, target: now.title, place: now.project))
    }
}
