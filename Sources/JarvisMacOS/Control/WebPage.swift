import AppKit
import ApplicationServices

/// The page in the front browser window: its address, and whether it can go back.
@MainActor
enum WebPage {
    static func address(_ app: NSRunningApplication?) async -> URL? {
        guard let app, DesktopController.browsers.contains(app.bundleIdentifier ?? "") else { return nil }
        let pid = app.processIdentifier
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            let found = search(pid, limit: 800) { AX.string($0, kAXRoleAttribute) == "AXWebArea" }
            return found.flatMap { AX.value($0, kAXURLAttribute) as? URL }
        }.value
    }

    /// A page of search results, where "the first link" is the first result and never a menu or a festive logo.
    nonisolated static func isResults(_ url: URL?) -> Bool {
        guard let url, let host = url.host()?.lowercased() else { return false }
        if host.range(of: #"^(www\.)?google\.[a-z.]{2,6}$|^search\.brave\.com$|^search\.yahoo\.com$|^(www\.)?ecosia\.org$|^(www\.)?startpage\.com$"#, options: .regularExpression) != nil { return url.path().hasPrefix("/search") || url.path().hasPrefix("/sp/") }
        if host == "duckduckgo.com" { return url.query()?.contains("q=") == true }
        return host.hasSuffix("bing.com") && url.path().hasPrefix("/search")
    }

    /// Pages that are a document, where Return starts a line and never sends.
    nonisolated static func isDocument(_ url: URL?) -> Bool {
        guard let host = url?.host()?.lowercased(), let path = url?.path() else { return false }
        return host == "docs.google.com" && ["/document/", "/spreadsheets/", "/presentation/"].contains(where: path.hasPrefix)
    }

    /// A tab that a page opened has nothing to go back to: its Back button is off.
    static func cannotGoBack(_ app: NSRunningApplication) async -> Bool {
        let pid = app.processIdentifier
        return await Task.detached(priority: .userInitiated) {
            let button = search(pid, limit: 400, skipsPage: true) { item in
                AX.string(item, kAXRoleAttribute) == "AXButton" && [kAXDescriptionAttribute, kAXTitleAttribute].contains { key in
                    AX.string(button: item, key).range(of: #"^(go )?back\b"#, options: [.regularExpression, .caseInsensitive]) != nil
                }
            }
            return button.map { AX.bool($0, kAXEnabledAttribute) == false } ?? false
        }.value
    }

    nonisolated private static func search(_ pid: pid_t, limit: Int, skipsPage: Bool = false, _ fits: (AXUIElement) -> Bool) -> AXUIElement? {
        let root = AXUIElementCreateApplication(pid), deadline = ContinuousClock.now + .milliseconds(500)
        AXUIElementSetMessagingTimeout(root, 0.3)
        guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute) else { return nil }
        var queue = [window], next = 0
        while next < queue.count, next < limit, ContinuousClock.now < deadline {
            let item = queue[next]
            next += 1
            AXUIElementSetMessagingTimeout(item, 0.1)
            if fits(item) { return item }
            if skipsPage, AX.string(item, kAXRoleAttribute) == "AXWebArea" { continue }
            queue += AX.value(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        return nil
    }
}

private extension AX {
    static func string(button: AXUIElement, _ key: String) -> String { string(button, key) ?? "" }
}

/// Apps and sites where the user let the assistant click and draw on places that have no name.
/// Sending, deleting and paying ask every time, here too.
@MainActor
enum TrustedPlaces {
    static let key = "jarvis.trustedPlaces"
    static var all: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func trust(_ place: String) { if !all.contains(place) { UserDefaults.standard.set(all + [place], forKey: key) } }
    static func forget() { UserDefaults.standard.removeObject(forKey: key) }

    /// A site counts for itself, not for the whole browser. Nil when the page cannot be told.
    static func place(_ app: NSRunningApplication) async -> (id: String, name: String)? {
        guard DesktopController.browsers.contains(app.bundleIdentifier ?? "") else { return app.bundleIdentifier.map { ($0, app.localizedName ?? $0) } }
        guard let url = await WebPage.address(app) else { return nil }
        if url.isFileURL { return ("file", "pages on this Mac") }
        guard let host = url.host()?.lowercased(), ["http", "https"].contains(url.scheme ?? "") else { return nil }
        let name = host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        return ("site:" + name, name)
    }

    /// What the assistant says is at a place that the app gives no name for.
    nonisolated static func soundsRisky(_ words: String) -> Bool {
        words.range(of: #"(?i)\b(send|submit|post|publish|tweet|reply|share|invite|pay|payment|buy|purchase|order|checkout|subscribe|unsubscribe|donate|transfer|withdraw|delete|remove|trash|discard|uninstall|revoke|sign (in|out|up)|log ?(in|out)|authori[sz]e|grant|allow|approve|confirm|accept|agree|install|merge|deploy|reset|unfollow|unfriend|reserve|don['’]?t save)\b"#, options: .regularExpression) != nil
    }
}
