import XCTest
@testable import JarvisMacOS

/// Moves a made-up video by voice phrases and checks that drawings leave when the page changes.
/// Takes over the screen: JARVIS_BENCH_VIDEO=1. A film for the browser's own player: JARVIS_BENCH_FILM=/path/film.mp4 (90 minutes).
final class VideoBenchTests: XCTestCase {
    @MainActor private func open(_ address: String) async throws -> (NSRunningApplication, () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), chrome = Process()
        chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        chrome.arguments = ["--user-data-dir=\(dir.path)", "--no-first-run", "--no-default-browser-check", "--window-size=1300,900", "--force-renderer-accessibility", "--mute-audio", address]
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()
        try await Task.sleep(for: .seconds(4))
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: chrome.processIdentifier))
        app.activate()
        try await Task.sleep(for: .seconds(1.5))
        return (app, { chrome.terminate(); chrome.waitUntilExit(); try? FileManager.default.removeItem(at: dir) })
    }

    @MainActor private func say(_ text: String) async -> String {
        let plan = await ActionPlanner().plan(from: text)
        var said = plan.map(\.description).joined(separator: " + ")
        _ = await ActionExecutor.$spoken.withValue(text) { await ActionExecutor().execute(plan: plan, onStepStart: { _ in }, onStepComplete: { said += " | \($0.message)" }) }
        return said
    }

    @MainActor private func title(_ app: NSRunningApplication) -> String {
        AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXMainWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } ?? ""
    }

    private let phrases: [(String, Double)] = [("go to the middle", 2700), ("go to 20 minutes", 1200), ("skip 20 minutes", 2400), ("go back 10 minutes", 1800), ("play the video from half point", 2700),
                                               ("drag the timeline to 1 hour", 3600), ("skip 15 seconds", 3615), ("go to one minute 30 seconds in the video", 90)]

    @MainActor func testThePlaceInAVideo() async throws {
        let values = ProcessInfo.processInfo.environment
        guard values["JARVIS_BENCH_VIDEO"] != nil else { throw XCTSkip("Takes over the screen") }
        let page = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Bench/video.html").absoluteString
        let control = LiveControl.shared.isEnabled
        LiveControl.shared.isEnabled = true
        defer { LiveControl.shared.isEnabled = control; ScreenMarks.shared.clear() }
        for (key, address) in [("at", page)] + (values["JARVIS_BENCH_FILM"].map { [("native", page + "#file://" + $0)] } ?? []) {
            let (app, close) = try await open(address)
            defer { close() }
            func state(_ key: String) -> Double {
                let title = title(app)
                guard let from = title.firstIndex(of: "{"), let to = title.lastIndex(of: "}"), let all = try? JSONSerialization.jsonObject(with: Data(title[from...to].utf8)) as? [String: Any] else { return -1 }
                return (all[key] as? NSNumber)?.doubleValue ?? -1
            }
            for (text, wanted) in phrases {
                guard FrontApp.shared.target == app else { throw XCTSkip("Another app came to the front") }
                let mouse = NSEvent.mouseLocation, start = ContinuousClock.now, said = await say(text), took = Int((ContinuousClock.now - start) / .milliseconds(1))
                try await Task.sleep(for: .milliseconds(250))
                let at = state(key), good = abs(at - wanted) <= 9
                print("BENCH \(good ? "ok  " : "FAIL") \(took) ms \(key) \(text): \(at), wanted \(wanted)\(good ? "" : "\n        " + said)")
                XCTAssertTrue(good, text)
                XCTAssertEqual(NSEvent.mouseLocation, mouse, "The user's pointer stays")
            }
            guard key == "at" else { continue }
            // Drawings leave with the page they were drawn on.
            func gone(_ why: String, _ change: () async -> Void) async throws {
                try await Task.sleep(for: .milliseconds(800))
                ScreenMarks.shared.begin("draw a cat")
                ScreenMarks.shared.draw(try XCTUnwrap(Sketch("circle 50 50 20")), in: app)
                try await Task.sleep(for: .seconds(1.2))
                XCTAssertFalse(ScreenMarks.shared.isEmpty, "Nothing changed before \(why)")
                await change()
                for _ in 0..<30 where !ScreenMarks.shared.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
                print("BENCH \(ScreenMarks.shared.isEmpty ? "ok  " : "FAIL") the drawing left after \(why)")
                XCTAssertTrue(ScreenMarks.shared.isEmpty, why)
                ScreenMarks.shared.clear()
            }
            try await gone("scrolling by voice") { _ = await say("scroll down") }
            try await gone("page down") { _ = await KeySender.press("pagedown") }
            try await gone("a new tab") { _ = await KeySender.press("cmd+t") }
            try await gone("another app") { _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: ["-a", "Finder"]) }
        }
    }

    /// JARVIS_BENCH_SITE holds the address of a public video longer than ten minutes.
    @MainActor func testARealPlayer() async throws {
        guard let address = ProcessInfo.processInfo.environment["JARVIS_BENCH_SITE"] else { throw XCTSkip("Opens a website") }
        let (app, close) = try await open(address)
        defer { close() }
        try await Task.sleep(for: .seconds(4))
        for text in ["go to the middle", "go to 2 minutes", "skip 5 minutes", "go back 1 minute"] {
            guard FrontApp.shared.target == app else { throw XCTSkip("Another app came to the front") }
            let start = ContinuousClock.now, said = await say(text), took = Int((ContinuousClock.now - start) / .milliseconds(1))
            let window = try XCTUnwrap(AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXMainWindowAttribute)), bar = await PageMediaControls.timeline(in: window)
            print("BENCH site \(took) ms \(text): \(bar.flatMap { AX.string($0, kAXValueDescriptionAttribute) } ?? "no timeline") — \(said)")
        }
    }
}
