import XCTest
@testable import JarvisMacOS

final class PrivateDataTests: XCTestCase {
    private let files = FileManager.default
    private var folder: URL!

    override func setUpWithError() throws {
        folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder.appendingPathComponent("logs"), withIntermediateDirectories: true)
    }
    override func tearDown() { try? files.removeItem(at: folder) }

    private func mode(_ url: URL) throws -> Int? { try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }

    func testOtherAccountsCannotReadTheData() throws {
        let log = folder.appendingPathComponent("logs/commands.log"), routines = folder.appendingPathComponent("automations.json")
        for file in [log, routines] {
            try Data("words".utf8).write(to: file)
            try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        }
        RuntimeConfiguration.protectData(in: folder)
        XCTAssertEqual(try mode(folder), 0o700)
        XCTAssertEqual(try mode(folder.appendingPathComponent("logs")), 0o700)
        XCTAssertEqual(try mode(log), 0o600)
        XCTAssertEqual(try mode(routines), 0o600)
    }

    func testTestsNeverUseTheRealFolder() {
        XCTAssertFalse(RuntimeConfiguration.dataDirectory.path.contains("Application Support/Jarvis"))
        XCTAssertEqual(String(cString: getenv("JARVIS_DATA_DIR")), RuntimeConfiguration.dataDirectory.path)
    }

    func testFilesThatRunCodeAreNotDocuments() throws {
        for name in ["run.command", "setup.sh", "Tool.app", "theme.terminal", "go.inetloc", "tool.py"] {
            let file = folder.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: file)
            XCTAssertTrue(FileSearchController.runsCode(file), name)
        }
        for name in ["notes.txt", "report.pdf", "page.html", "photo.png"] {
            let file = folder.appendingPathComponent(name)
            try Data("text".utf8).write(to: file)
            XCTAssertFalse(FileSearchController.runsCode(file), name)
        }
        // A harmless name can still lead to a script.
        let link = folder.appendingPathComponent("notes link.txt")
        try files.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("run.command"))
        XCTAssertTrue(FileSearchController.runsCode(link))
    }

    /// "Save what Jarvis hears" also covers the logs.
    func testSwitchedOffHistoryLeavesNoWordsInTheLogs() throws {
        let saved = UserDefaults.standard.object(forKey: RuntimeConfiguration.savesRequestsKey)
        defer { UserDefaults.standard.set(saved, forKey: RuntimeConfiguration.savesRequestsKey) }
        let logs = RuntimeConfiguration.dataDirectory.appendingPathComponent("logs"), words = "phrase-\(UUID().uuidString)"
        func written() -> Bool {
            ["commands.log", "intent_router.jsonl"].contains { (try? String(contentsOf: logs.appendingPathComponent($0), encoding: .utf8))?.contains(words) == true }
        }
        let logger = Logger(), router = IntentRouterLog()
        UserDefaults.standard.set(false, forKey: RuntimeConfiguration.savesRequestsKey)
        XCTAssertTrue(logger.log(event: words).contains(words), "the open window still shows it")
        router.append(["event": "plan", "text": words])
        XCTAssertFalse(written())
        UserDefaults.standard.set(true, forKey: RuntimeConfiguration.savesRequestsKey)
        logger.log(event: words)
        XCTAssertTrue(written())
    }

    func testEveryRiskyFileIsNamedBeforeOpening() {
        let names = ["a.png", "b.command", "c.app", "d.sh", "e.tool"]
        for name in names { XCTAssertTrue(ListPicker.warning(names).contains(name), name) }
        XCTAssertTrue(ListPicker.warning([String(repeating: "x", count: 200) + ".command"]).contains(".command"))
    }

    @MainActor func testLinksToScriptsAreRefused() async throws {
        let script = folder.appendingPathComponent("run.command")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: script)
        let results = await ActionExecutor().execute(plan: [.openURL(script.absoluteString)], onStepStart: { _ in }, onStepComplete: { _ in })
        XCTAssertEqual(results.first?.success, false)
    }
}
