import XCTest
@testable import JarvisMacOS

final class VoiceMessageTests: XCTestCase {
    private func bubble(_ label: String, _ y: CGFloat) -> VoiceMessages.Bubble? {
        VoiceMessages.voice(label).map { VoiceMessages.Bubble(element: nil, about: $0, frame: CGRect(x: 0, y: y, width: 200, height: 70)) }
    }

    func testPicksTheRightRecording() throws {
        let all = [bubble("\u{200E}Voice message, 0:12, 10:01", 500), bubble("Your voice message, 0:04, 10:05", 700), bubble("Voice message, Asha, 0:30", 100),
                   bubble("message, I got your voice message, 10:02", 900), bubble("Your message, voice message please", 950)].compactMap { $0 }
        XCTAssertEqual(all.count, 3)
        func y(mine: Bool = false, person: String = "", number: Int = 0) -> CGFloat? { VoiceMessages.choose(all, mine: mine, person: person, number: number)?.frame.minY }
        XCTAssertEqual(y(), 500)
        XCTAssertEqual(y(number: 1), 100)
        XCTAssertEqual(y(number: 100), 100)
        XCTAssertEqual(y(mine: true), 700)
        XCTAssertEqual(y(person: "asha"), 100)
        XCTAssertNil(y(person: "Ravi"))
        XCTAssertNil(y(number: 2))
        XCTAssertEqual(VoiceMessages.choose([all[1]], mine: false, person: "", number: 0)?.frame.minY, 700)
    }

    /// Plays a recording the user sent, in the chat that is open, for a second and without sound. It prints nothing from the chat.
    @MainActor func testPlaysInWhatsApp() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_BENCH_WHATSAPP"] == "1" else { throw XCTSkip("Uses the real app") }
        func sound(_ on: Bool) { NSAppleScript(source: "set volume \(on ? "without" : "with") output muted")?.executeAndReturnError(nil) }
        let muted = NSAppleScript(source: "output muted of (get volume settings)")?.executeAndReturnError(nil).booleanValue ?? false
        sound(false)
        defer { if !muted { sound(true) } }
        func words() -> String { VoiceMessages.last.map { item in [kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute].map { AX.string(item, $0) ?? "" }.joined(separator: "|") } ?? "" }
        // The chat that is open already, found again in the list.
        _ = await AppController().openAndWaitForLaunch(appName: "WhatsApp")
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "net.whatsapp.WhatsApp").first)
        try await Task.sleep(for: .milliseconds(500))
        let title = await VoiceMessages.read(app).title
        let opened = title.isEmpty ? nil : await ChatOpener.open(title, app: "WhatsApp")
        print("BENCH open chat \(opened?.success == true) \(opened?.verification == .verified)")
        XCTAssertEqual(opened?.success, true)
        let began = ContinuousClock.now
        let played = await VoiceMessages.play(from: "#me", number: 0)
        print("BENCH play \(played.success) \((ContinuousClock.now - began) / .milliseconds(1)) ms \(played.success ? "" : played.message)")
        XCTAssertTrue(played.success, played.message)
        try await Task.sleep(for: .milliseconds(600))
        let first = words()
        try await Task.sleep(for: .milliseconds(1300))
        let second = words()
        let paused = await VoiceMessages.pause(resumes: false)
        try await Task.sleep(for: .milliseconds(500))
        let third = words()
        try await Task.sleep(for: .milliseconds(1300))
        print("BENCH moves while playing \(first != second), still after pause \(third == words()), says pause \(first.lowercased().contains("pause")) then \(third.lowercased().contains("pause"))")
        XCTAssertTrue(paused.success)
    }

    /// "Play the message" once started a song with that name.
    func testNeverBecomesASong() async {
        for said in ["play the message", "play the message that was sent by that person", "play the last voice note", "play the message from Asha", "play the audio message"] {
            let assisted = RustPipeline.map(corePrepareCommandPlan(raw: said).actions ?? []), local = RustPipeline.map(corePrepareLocalPlan(raw: said).actions ?? [])
            for plan in [assisted, local] {
                guard plan.count == 1, case .desktop(let command) = plan[0] else { XCTFail("\(said): \(plan)"); continue }
                XCTAssertEqual(command.op, .playMessage, said)
                XCTAssertEqual(command.target, said.hasSuffix("Asha") ? "Asha" : "", said)
            }
        }
        let steps = RustPipeline.map(corePrepareCommandPlan(raw: "open the chat with Asha in WhatsApp and play the last voice message").actions ?? [])
        XCTAssertEqual(steps.count, 2, "\(steps)")
        XCTAssertEqual(coreCommitMessage(raw: "git commit -m 'Fix it'"), "Fix it")
    }
}
