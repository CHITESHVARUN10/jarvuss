import AppKit
import ApplicationServices

/// Finds the address in a message or page and opens it, in the browser that was
/// named or the usual one. Runs on this Mac without a model.
@MainActor
enum LinkOpener {
    struct Link: @unchecked Sendable {
        let url: URL
        /// The words that lead to the address, such as "Hugging Face".
        let name: String
        let item: ScreenElement
        /// In the bar at the top, a menu or the foot of a page, not its content.
        var isAround = false
        /// A headline is or holds this link, as on every result of a search.
        var headline: String?
    }
    /// "Open that link in Brave" means the one spoken of a moment ago.
    private static var last: (link: Link, pid: pid_t, at: Date)?

    static func open(_ name: String, number: Int, browser: String) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = FrontApp.shared.target else { return failed("Open the page or message with the link first.") }
        guard !DesktopController.isTerminal(app) else { return failed("Jarvis does not read terminal apps.") }
        var chosen: URL?
        if !browser.isEmpty {
            let spoken = browser.replacingOccurrences(of: "(?i) (browser|app)$", with: "", options: .regularExpression)
            chosen = [browser, spoken].lazy.compactMap { AppController.applicationURL(AppAliasResolver.resolveSpoken($0)) }.first
            guard let found = chosen else { return failed("\(browser) isn’t installed.") }
            // "The link in WhatsApp" says where the link is, not where to open it.
            if FrontApp.running(named: spoken) == app, !isBrowser(found) { chosen = nil }
            else if !isBrowser(found) { return failed("\(browser) can’t open links.") }
        }
        // "The first link" of a search is its first result, whatever else the page links to.
        let page = await WebPage.address(app)
        if number != 0, chosen == nil, let page, WebPage.isResults(page) {
            return ScreenMarks.shared.numbers.isEmpty ? await SearchResults.open(number, in: app, page: page) : await PageEntries.open(number, "result")
        }
        if number == 0, let link = known(name, in: app) { return await follow(link, in: chosen, from: app) }
        if AX.wake(app.processIdentifier) { try? await Task.sleep(for: .milliseconds(800)) }
        let links = await visible(in: app)
        guard !Task.isCancelled, FrontApp.shared.target == app else { return failed("Stopped.") }
        var found: [Link]
        if number != 0 {
            let content = Self.content(links, of: page), index = number < 0 ? content.count - 1 : number - 1
            found = content.indices.contains(index) ? [content[index]] : []
        } else { found = name.isEmpty || name == "this" ? links : match(name, in: links) }
        // After a search, "the Spotify link" is the first result with that name.
        if number == 0, found.count != 1 || !name.isEmpty, name != "this", let page, WebPage.isResults(page),
           let result = match(name, in: await SearchResults.visible(in: app, page: page)).first { found = [result] }
        guard let link = found.first else {
            // On a page of search results, the first link is the first result.
            if number > 0, chosen == nil, DesktopController.browsers.contains(app.bundleIdentifier ?? "") { return await PageEntries.open(number, "result") }
            // A page may call something a link that has no address, such as a button.
            if !name.isEmpty, name != "this", chosen == nil { return await LiveControl.shared.click(name, noun: "link", in: app) }
            return failed(links.isEmpty ? "I can’t find a link in \(app.localizedName ?? "this app")." : "I can’t find that link. I see \(links.count).")
        }
        guard Set(found.map(\.url)).count == 1 else {
            PageEntries.show(found.map { ($0.item, $0.item.frame) }, numbered: true, small: true, in: app)
            choices = (found, chosen)
            return failed("Which link? Say “click 1” or another number.")
        }
        return await follow(link, in: chosen, from: app)
    }

    /// What people count as links: not the logo, which leads to the start page, and not the menus.
    nonisolated static func content(_ links: [Link], of page: URL?) -> [Link] {
        let own = links.filter { link in
            !link.isAround && !(link.url.host() == page?.host() && ["", "/"].contains(link.url.path()) && link.url.query() == nil)
        }
        return own.isEmpty ? links : own
    }

    /// The links that carry numbers now, and the browser asked for.
    private static var choices: (links: [Link], browser: URL?)?

    /// New numbers on screen have nothing to do with the last question.
    static func forgetChoices() { choices = nil }

    /// "Click 2" after Jarvis asked which link.
    static func choose(_ item: ScreenElement, in app: NSRunningApplication) async -> ControllerResult? {
        guard let choices, let link = choices.links.first(where: { CFEqual($0.item.element, item.element) && $0.item.frame == item.frame }) else { return nil }
        self.choices = nil
        return await follow(link, in: choices.browser, from: app)
    }

    /// Words in a message say what the address is for, and "hugging face" is huggingface.co.
    nonisolated static func match(_ spoken: String, in links: [Link]) -> [Link] {
        func squash(_ text: String) -> String { text.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber } }
        let wanted = ScreenMemory.words(spoken), whole = squash(wanted.joined())
        guard whole.count > 1 else { return [] }
        let exact = links.filter { squash($0.name) == whole }
        if !exact.isEmpty { return exact }
        let named = links.filter { squash($0.name).contains(whole) || squash($0.url.host() ?? "").contains(whole) }
        if !named.isEmpty { return named }
        return links.filter { link in
            let text = squash(link.name + (link.url.host() ?? "") + link.url.path())
            return wanted.allSatisfy { text.contains(squash($0)) }
        }
    }

    /// Every address in a text, each with the words before it.
    nonisolated static func addresses(in text: String) -> [(url: URL, name: String)] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let whole = text as NSString
        var from = 0, found: [(URL, String)] = []
        for hit in detector.matches(in: text, range: NSRange(location: 0, length: whole.length)) {
            defer { from = NSMaxRange(hit.range) }
            guard let url = hit.url, isWeb(url) else { continue }
            // An app that cuts a long text short leaves a broken address.
            if NSMaxRange(hit.range) < whole.length, whole.substring(from: NSMaxRange(hit.range)).hasPrefix("…") { continue }
            if whole.substring(with: hit.range).hasSuffix("..") { continue }
            let before = whole.substring(with: NSRange(location: from, length: hit.range.location - from))
            let line = before.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            found.append((url, String(line.trimmingCharacters(in: CharacterSet(charactersIn: " \t()[]<>:-–—|,.")).suffix(80))))
        }
        return found
    }

    nonisolated private static func isWeb(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host()?.isEmpty == false }

    private static func isBrowser(_ app: URL) -> Bool {
        NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://example.com")!).contains { $0.standardizedFileURL == app.standardizedFileURL }
    }

    /// The link from a moment ago, or the one under the user's own pointer.
    private static func known(_ name: String, in app: NSRunningApplication) -> Link? {
        if name.isEmpty, let last, last.pid == app.processIdentifier, Date().timeIntervalSince(last.at) < 120 { return last.link }
        guard name.isEmpty || name == "this" else { return nil }
        let mouse = NSEvent.mouseLocation, root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.4)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(mouse.x), Float((NSScreen.screens.first?.frame.height ?? 0) - mouse.y), &hit) == .success else { return nil }
        for _ in 0..<4 {
            guard let element = hit, let frame = AX.frame(element) else { return nil }
            let item = ScreenElement(element: element, label: ScreenReader.name(element), role: AX.string(element, kAXRoleAttribute) ?? "", frame: frame)
            if ScreenReader.isField(element) || AX.bool(element, "AXProtectedContent") == true { return nil }
            if let url = AX.value(element, kAXURLAttribute) as? URL, isWeb(url), item.role == "AXLink" { return Link(url: url, name: item.label, item: item) }
            let links = addresses(in: item.label)
            if links.count == 1 { return Link(url: links[0].url, name: links[0].name, item: item) }
            hit = AX.element(element, kAXParentAttribute)
        }
        return nil
    }

    /// Links and written addresses in the front window, from top to bottom.
    /// `written` false is for searches: it brings the notes that mark advertisements, and leaves out addresses in plain text, which may lie inside a link and stand for it.
    static func visible(in app: NSRunningApplication, written: Bool = true) async -> [Link] {
        let pid = app.processIdentifier
        return await Task.detached(priority: .userInitiated) { () -> [Link] in
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.4)
            guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute), let bounds = AX.frame(window) else { return [] }
            let names = [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent", kAXURLAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                         kAXValueAttribute, kAXChildrenAttribute, kAXPositionAttribute, kAXSizeAttribute]
            var queue = [(item: window, isAround: false, inHeading: false)], next = 0, found: [Link] = []
            let deadline = ContinuousClock.now + .milliseconds(1800)
            while next < queue.count, next < 6000, ContinuousClock.now < deadline {
                let (element, around, inHeading) = queue[next]
                next += 1
                AXUIElementSetMessagingTimeout(element, 0.3)
                var raw: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &raw) == .success, let values = raw as? [AnyObject], values.count == names.count,
                      let role = values[0] as? String, values[1] as? String != "AXSecureTextField", values[2] as? Bool != true, !ScreenReader.isField(role) else { continue }
                let isAround = around || ["AXLandmarkNavigation", "AXLandmarkBanner", "AXLandmarkContentInfo", "AXLandmarkSearch"].contains(values[1] as? String ?? "")
                queue += (values[7] as? [AXUIElement] ?? []).map { ($0, isAround, role == "AXHeading") }
                guard role != "AXWindow", let at = AX.point(values[8]), let size = AX.size(values[9]), size.width > 2, size.height > 2,
                      bounds.contains(CGPoint(x: at.x + size.width / 2, y: at.y + size.height / 2)) else { continue }
                let item = ScreenElement(element: element, label: String((values[4...6].compactMap { $0 as? String }.first { !$0.isEmpty } ?? "").prefix(200)), role: role, frame: CGRect(origin: at, size: size))
                if role == "AXLink", let url = values[3] as? URL {
                    let name = item.label.isEmpty ? ScreenReader.identity(element).name : item.label
                    // Only a search asks for headlines, and it asks without written addresses.
                    let headline = written ? nil : ScreenReader.headline(values[7] as? [AXUIElement] ?? []) ?? ScreenReader.resultTitle(name) ?? (inHeading && !name.isEmpty ? name : nil)
                    if isWeb(url) { found.append(Link(url: url, name: name, item: item, isAround: isAround, headline: headline)) }
                    continue
                }
                if !written, let note = values[4...6].lazy.compactMap({ $0 as? String }).first(where: SearchResults.isNote), let url = URL(string: "about:blank") {
                    found.append(Link(url: url, name: note, item: item))
                }
                guard written, role != "AXWebArea" else { continue }
                let texts = Set(values[4...6].compactMap { $0 as? String }.filter { $0.contains(".") && $0.count < 8000 })
                for text in texts { found += addresses(in: text).map { Link(url: $0.url, name: $0.name, item: item) } }
            }
            guard written else { return found }
            // A message, its text and the link inside it all repeat one address. The smallest is the link itself.
            var distinct: [Link] = []
            for link in found.sorted(by: { $0.item.frame.width * $0.item.frame.height < $1.item.frame.width * $1.item.frame.height }) {
                if let index = distinct.firstIndex(where: { $0.url == link.url && link.item.frame.insetBy(dx: -4, dy: -4).contains($0.item.frame) }) {
                    // The words around a bare address are in the larger text.
                    let own = distinct[index]
                    if own.name.isEmpty || own.name.contains("://") { distinct[index] = Link(url: own.url, name: link.name, item: own.item, isAround: own.isAround) }
                } else { distinct.append(link) }
            }
            return distinct.sorted { abs($0.item.frame.minY - $1.item.frame.minY) > 6 ? $0.item.frame.minY < $1.item.frame.minY : $0.item.frame.minX < $1.item.frame.minX }
        }.value
    }

    private static func follow(_ link: Link, in browser: URL?, from app: NSRunningApplication) async -> ControllerResult {
        last = (link, app.processIdentifier, Date())
        let inBrowser = DesktopController.browsers.contains(app.bundleIdentifier ?? "")
        // A page may do more than open the address, so its own link is clicked.
        if browser == nil || browser?.standardizedFileURL == app.bundleURL?.standardizedFileURL, inBrowser, link.item.role == "AXLink", LiveControl.shared.isActive {
            return await LiveControl.shared.press(link.item, in: app)
        }
        let host = (link.url.host() ?? "the link").replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        guard let target = browser ?? NSWorkspace.shared.urlForApplication(toOpen: link.url) else { return failed("No browser is installed.") }
        JarvisCursor.shared.highlight([link.item.frame], seconds: 1)
        do {
            let opened = try await NSWorkspace.shared.open([link.url], withApplicationAt: target, configuration: .init())
            let name = opened.localizedName ?? target.deletingPathExtension().lastPathComponent
            for _ in 0..<60 where !opened.isActive { try? await Task.sleep(for: .milliseconds(50)) }
            UndoJournal.shared.record("opening \(host)", minor: true) { await UndoJournal.bringForward(app) }
            return opened.isActive ? ControllerResult(message: "Opened \(host) in \(name).", success: true, verification: .verified)
                : .unchecked("Sent \(host) to \(name).")
        } catch { return failed("I couldn’t open \(host): \(error.localizedDescription)") }
    }

    private static func failed(_ message: String) -> ControllerResult { ControllerResult(message: message, success: false) }
}
