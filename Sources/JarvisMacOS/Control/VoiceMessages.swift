import AppKit
import ApplicationServices

/// Plays the recordings people send in WhatsApp. It presses the message itself,
/// never the microphone button, which would record a new one.
@MainActor
enum VoiceMessages {
    struct Bubble: @unchecked Sendable {
        let element: AXUIElement?, about: String, frame: CGRect
        var isMine: Bool { about.hasPrefix("your ") }
    }

    nonisolated private static let bundle = "net.whatsapp.WhatsApp", cell = "WAMessageBubbleTableViewCell"
    private(set) static var last: AXUIElement?

    static func play(from name: String, number: Int) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        let activity = UserActivity(), mine = name == "#me", person = mine ? "" : name
        guard let app = await front() else { return failed("I can’t find WhatsApp on this Mac.") }
        var found = await read(app), opened = false
        if !person.isEmpty, !fits(person, found.title), !found.bubbles.contains(where: { fits(person, $0.about) }) {
            let chat = await ChatOpener.open(person, app: "WhatsApp")
            // The assistant can still look for the chat itself.
            guard chat.success else { return failed("I can’t find the chat with \(person). \(chat.message)") }
            opened = true
        }
        // A chat that just opened needs a moment to show its messages.
        for _ in 0..<(opened || found.title.isEmpty ? 25 : 4) {
            if opened || found.bubbles.isEmpty {
                try? await Task.sleep(for: .milliseconds(120))
                found = await read(app)
            }
            if !found.bubbles.isEmpty { break }
        }
        guard !activity.happened || opened, !Task.isCancelled else { return failed("Stopped, because you took over.") }
        guard !found.title.isEmpty else { return failed("Open a chat in WhatsApp first, or say whose message to play.") }
        guard let bubble = choose(found.bubbles, mine: mine, person: fits(person, found.title) ? "" : person, number: number), let element = bubble.element else {
            return failed("I can’t find \(mine ? "a voice message from you" : "a voice message") in the part of the chat that shows.")
        }
        guard await press(element, app, opened ? UserActivity() : activity) else { return failed("I couldn’t press the voice message.") }
        last = element
        return ControllerResult(message: "Playing the voice message.", success: true, verification: .submitted)
    }

    private static func failed(_ message: String) -> ControllerResult { ControllerResult(message: message, success: false) }

    static func pause(resumes: Bool) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first, let last, AX.frame(last) != nil else {
            return failed("I don’t know which voice message is playing. Say “play the last voice message”.")
        }
        guard await press(last, app, UserActivity()) else { return failed("I couldn’t press the voice message.") }
        return ControllerResult(message: resumes ? "Playing it again." : "Paused the voice message.", success: true, verification: .submitted)
    }

    /// "Voice message, 12 seconds, …" and "Your voice message, …". A text that only mentions one does not count.
    nonisolated static func voice(_ label: String) -> String? {
        let about = ChatOpener.plain(label).trimmingCharacters(in: .whitespaces).lowercased()
        return about.range(of: #"^(your |unplayed |new )*(voice|audio) message\b"#, options: .regularExpression) == nil ? nil : about
    }

    /// The newest one is the lowest. Numbers from 100 count from the top.
    nonisolated static func choose(_ bubbles: [Bubble], mine: Bool, person: String, number: Int) -> Bubble? {
        var some = bubbles.filter { $0.isMine == mine && (person.isEmpty || fits(person, $0.about)) }
        // "Play the message" in a chat where only the user sent one.
        if some.isEmpty, !mine, person.isEmpty { some = bubbles }
        some.sort { $0.frame.midY < $1.frame.midY }
        let index = number >= 100 ? number - 100 : some.count - 1 - number
        return some.indices.contains(index) ? some[index] : nil
    }

    nonisolated static func fits(_ name: String, _ text: String) -> Bool {
        let name = ChatOpener.normalized(name)
        return !name.isEmpty && " \(ChatOpener.normalized(text).replacingOccurrences(of: ",", with: " ")) ".contains(" \(name) ")
    }

    private static func front() async -> NSRunningApplication? {
        func running() -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first }
        if let app = running(), FrontApp.shared.hasKeys(app) { return app }
        guard await AppController().openAndWaitForLaunch(appName: "WhatsApp").success else { return nil }
        for _ in 0..<60 {
            if let app = running(), app.isActive { return app }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    static func read(_ app: NSRunningApplication) async -> (title: String, bubbles: [Bubble]) {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute), let area = AX.frame(window) else { return ("", []) }
        struct Found: @unchecked Sendable { var title = "", bubbles: [Bubble] = [] }
        let pid = window
        let found = await Task.detached(priority: .userInitiated) {
            var found = Found(), stack = [pid], seen = 0
            let clock = ContinuousClock.now
            while let next = stack.popLast(), seen < 3000, ContinuousClock.now - clock < .seconds(2) {
                seen += 1
                AXUIElementSetMessagingTimeout(next, 0.2)
                let id = AX.string(next, kAXIdentifierAttribute) ?? ""
                if ChatOpener.isHeader(id) { found.title = [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute].lazy.compactMap { AX.string(next, $0) }.first { !$0.isEmpty }.map(ChatOpener.plain) ?? "" }
                if id == cell {
                    if let about = voice(AX.string(next, kAXDescriptionAttribute) ?? ""), let frame = AX.frame(next), area.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                        found.bubbles.append(Bubble(element: next, about: about, frame: frame))
                    }
                    continue
                }
                stack += (AX.value(next, kAXChildrenAttribute) as? [AXUIElement] ?? []).reversed()
            }
            return found
        }.value
        return (found.title, found.bubbles)
    }

    private static func press(_ element: AXUIElement, _ app: NSRunningApplication, _ activity: UserActivity) async -> Bool {
        guard let frame = AX.frame(element), AX.actions(element).contains(kAXPressAction), !activity.happened, !Task.isCancelled,
              await JarvisCursor.shared.glide(to: CGPoint(x: frame.midX, y: frame.midY), activity: activity) else { return false }
        JarvisCursor.shared.press()
        defer { JarvisCursor.shared.fade() }
        guard !activity.happened, !Task.isCancelled, !app.isTerminated else { return false }
        let error = AXUIElementPerformAction(element, kAXPressAction as CFString)
        return error == .success || error == .cannotComplete
    }
}
