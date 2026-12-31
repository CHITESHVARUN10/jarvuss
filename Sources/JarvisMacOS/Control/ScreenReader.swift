import AppKit
import ApplicationServices

/// One thing on screen that can be named out loud.
struct ScreenElement: @unchecked Sendable {
    let element: AXUIElement
    let label: String
    let role: String
    let frame: CGRect
    /// The headline of a video, result or post, which people count.
    var isEntry = false
    /// A file or folder, and where it stands: "3 under Images".
    var isFile = false, place = ""
}

/// Reads the front window's controls. Attributes are fetched in batches because
/// every separate request is a round trip to the other app.
enum ScreenReader {
    private static let names = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute,
                                kAXEnabledAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, "AXPlaceholderValue", "AXProtectedContent", kAXSubroleAttribute]
    static let interactive: Set<String> = ["AXButton", "AXLink", "AXCheckBox", "AXSwitch", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXMenuItem", "AXMenuBarItem", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXTab", "AXDisclosureTriangle",
        "AXSlider", "AXIncrementor", "AXCell", "AXRow", "AXImage", "AXToolbarButton"]

    static func elements(pid: pid_t, limit: Int = 6000, budget: Duration = .milliseconds(1800),
                         skipsFields: Bool = false, longText: Bool = false) async -> [ScreenElement] {
        await Task.detached(priority: .userInitiated) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.6)
            var roots: [AXUIElement] = []
            if let window = AX.element(app, kAXFocusedWindowAttribute) ?? AX.element(app, kAXMainWindowAttribute) { roots.append(window) }
            if let menu = AX.element(app, kAXMenuBarAttribute) { roots.append(menu) }
            let bounds = roots.first.flatMap(AX.frame)
            let deadline = ContinuousClock.now + budget
            var queue = roots, next = 0, found: [ScreenElement] = []
            while next < queue.count, next < limit, ContinuousClock.now < deadline {
                let element = queue[next]
                next += 1
                AXUIElementSetMessagingTimeout(element, 0.4)
                var raw: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(), &raw) == .success,
                      let values = raw as? [AnyObject], values.count == names.count else { continue }
                var role = values[0] as? String ?? ""
                // WhatsApp calls its search field static text.
                if values[11] as? String == "AXSearchField" { role = "AXSearchField" }
                // What someone typed, and anything an app protects, stays out with everything inside it.
                if protected(role, subrole: values[11] as? String, content: values[10] as? Bool) || skipsFields && isField(role) { continue }
                let frame = AX.point(values[6]).flatMap { origin in AX.size(values[7]).map { CGRect(origin: origin, size: $0) } } ?? .zero
                let children = values[8] as? [AXUIElement] ?? []
                // Closed menus list every command in the app; only their titles are on screen.
                if role == "AXMenuBarItem" { if AX.bool(element, kAXSelectedAttribute) == true { queue += children } } else { queue += children }
                guard frame.width > 1, frame.height > 1, values[5] as? Bool != false else { continue }
                if let bounds, !role.hasPrefix("AXMenu"), !bounds.intersects(frame) { continue }
                let text = role == "AXStaticText" || role == "AXLink" ? values[3] as? String : nil
                let own = [values[1] as? String, values[2] as? String, text, values[9] as? String, values[4] as? String]
                var label = own.compactMap { $0 }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
                // A search result is one large link; people call it by its headline.
                let headline = role == "AXLink" ? headline(children) ?? resultTitle(label) : nil
                if let headline { label = headline }
                if label.isEmpty, interactive.contains(role), !isField(role) { label = childText(children) }
                label = label.filter { !$0.unicodeScalars.allSatisfy(\.properties.isDefaultIgnorableCodePoint) }
                guard !label.isEmpty, label.count <= (longText && role == "AXStaticText" ? 3000 : 200) else { continue }
                if interactive.contains(role) || role == "AXStaticText" {
                    found.append(ScreenElement(element: element, label: label, role: role, frame: frame, isEntry: headline != nil))
                }
            }
            return found
        }.value
    }

    /// Some engines name a result "Site https://site.com › page Headline". Nil when the name has no address in it.
    static func resultTitle(_ label: String) -> String? {
        guard let start = label.range(of: #"^.{0,90}?https?://\S+(?: › \S+)* "#, options: .regularExpression) else { return nil }
        let title = label[start.upperBound...].trimmingCharacters(in: .whitespaces)
        return title.contains(where: \.isLetter) && !title.contains("://") && !title.hasPrefix("›") ? String(title.prefix(160)) : nil
    }

    /// The heading inside a link.
    static func headline(_ children: [AXUIElement]) -> String? {
        for child in children.prefix(3) where AX.string(child, kAXRoleAttribute) == "AXHeading" {
            let words = [AX.string(child, kAXTitleAttribute) ?? "", childText(AX.value(child, kAXChildrenAttribute) as? [AXUIElement] ?? [])].first { !$0.isEmpty } ?? ""
            return words.isEmpty || words.count > 160 ? nil : words
        }
        return nil
    }

    static func protected(_ role: String, subrole: String?, content: Bool?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField" || content == true
    }

    static func protected(_ element: AXUIElement) -> Bool {
        protected(AX.string(element, kAXRoleAttribute) ?? "", subrole: AX.string(element, kAXSubroleAttribute),
                  content: AX.bool(element, "AXProtectedContent"))
    }

    /// A key can act on a different message or selection in the same app.
    struct Focus: Equatable {
        let window: AXUIElement, title: String?, element: AXUIElement, role: String
        let name: String?, value: String?, range: NSRange?, selected: [AXUIElement]?
    }

    static func focus(_ pid: pid_t) -> Focus? {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.2)
        guard let window = AX.element(root, kAXFocusedWindowAttribute),
              let field = AX.element(root, kAXFocusedUIElementAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.2)
        AXUIElementSetMessagingTimeout(field, 0.2)
        let keys = [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent", kAXTitleAttribute, kAXDescriptionAttribute,
                    kAXValueAttribute, kAXSelectedTextRangeAttribute, kAXSelectedChildrenAttribute]
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(field, keys as CFArray, [], &raw) == .success,
              let values = raw as? [AnyObject], values.count == keys.count, let role = values[0] as? String,
              !protected(role, subrole: values[1] as? String, content: values[2] as? Bool) else { return nil }
        var selection = CFRange(), range: NSRange?
        if CFGetTypeID(values[6]) == AXValueGetTypeID(), AXValueGetValue(values[6] as! AXValue, .cfRange, &selection) {
            range = NSRange(location: selection.location, length: selection.length)
        }
        let value = values[5] as? String ?? (values[5] as? NSAttributedString)?.string
        guard !isField(role) || value != nil else { return nil }
        return Focus(window: window, title: AX.string(window, kAXTitleAttribute), element: field, role: role,
                     name: values[3] as? String ?? values[4] as? String, value: value, range: range, selected: values[7] as? [AXUIElement])
    }

    /// Web buttons often keep their text in a child instead of a title.
    static func childText(_ children: [AXUIElement], depth: Int = 0) -> String {
        let metadata = [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent", "AXEditable"]
        for child in children.prefix(6) {
            AXUIElementSetMessagingTimeout(child, 0.2)
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(child, metadata as CFArray, [], &raw) == .success,
                  let values = raw as? [AnyObject], values.count == metadata.count, let role = values[0] as? String else { continue }
            // Finder and file pickers keep a file's name in a field.
            if let file = AX.string(child, kAXFilenameAttribute), !file.isEmpty { return file }
            guard !isField(role), values[1] as? String != "AXSearchField", values[3] as? Bool != true,
                  !protected(role, subrole: values[1] as? String, content: values[2] as? Bool) else { continue }
            let text = [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].lazy.compactMap { AX.string(child, $0) }.first { !$0.isEmpty }
            if let text { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
            if depth < 2, let next = AX.value(child, kAXChildrenAttribute) as? [AXUIElement] {
                let nested = childText(next, depth: depth + 1)
                if !nested.isEmpty { return nested }
            }
        }
        return ""
    }

    struct Identity: Equatable {
        let role: String, name: String, labels: [String], url: URL?
        var isRisky: Bool { labels.contains { coreIsRiskyControl(label: $0) } }
    }

    /// What a control says it is, including text inside it.
    static func identity(_ element: AXUIElement) -> Identity {
        AXUIElementSetMessagingTimeout(element, 0.3)
        let own = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute].compactMap { AX.string(element, $0) }
        let role = AX.string(element, kAXRoleAttribute) ?? ""
        let inside = isField(role) ? "" : childText(AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        let labels = (own + [inside]).filter { !$0.isEmpty }
        return Identity(role: role, name: labels.first ?? "", labels: labels, url: role == "AXLink" ? AX.value(element, kAXURLAttribute) as? URL : nil)
    }

    static func name(_ element: AXUIElement) -> String {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let name = AX.string(element, key), !name.isEmpty { return name }
        }
        let value = isField(element) || protected(element) ? "AXPlaceholderValue" : kAXValueAttribute
        return [value, kAXHelpAttribute].lazy
            .compactMap { AX.string(element, $0) }.first { !$0.isEmpty } ?? ""
    }

    /// The nearest element, going outwards, that can be pressed or typed in.
    static func pressable(_ element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<6 {
            guard let candidate = current else { return nil }
            let role = AX.string(candidate, kAXRoleAttribute) ?? ""
            if role == "AXWindow" || role == "AXApplication" { return nil }
            if isField(role) || AX.actions(candidate).contains(kAXPressAction) { return candidate }
            current = AX.element(candidate, kAXParentAttribute)
        }
        return nil
    }

    /// Side lists, such as the one in Finder, open a row by selecting it.
    static func row(_ element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<5 {
            guard let item = current else { return nil }
            if AX.string(item, kAXRoleAttribute) == "AXRow" {
                var canSelect = DarwinBoolean(false)
                return AXUIElementIsAttributeSettable(item, kAXSelectedAttribute as CFString, &canSelect) == .success && canSelect.boolValue ? item : nil
            }
            current = AX.element(item, kAXParentAttribute)
        }
        return nil
    }

    /// Where a few words are inside a text on screen, in Accessibility coordinates.
    static func place(of words: String, pid: pid_t) async -> (frame: CGRect, item: ScreenElement)? {
        let texts = await elements(pid: pid, skipsFields: true).filter { $0.label.range(of: words, options: [.caseInsensitive, .diacriticInsensitive]) != nil && $0.label.count > words.count }
        // Containers repeat the words of the text inside them.
        for item in texts.sorted(by: { $0.label.count < $1.label.count }).prefix(6) {
            AXUIElementSetMessagingTimeout(item.element, 0.3)
            guard let value = AX.string(item.element, kAXValueAttribute), let found = value.range(of: words, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            let part = NSRange(found, in: value)
            var range = CFRange(location: part.location, length: part.length), raw: CFTypeRef?, box = CGRect.zero
            guard let argument = AXValueCreate(.cfRange, &range),
                  AXUIElementCopyParameterizedAttributeValue(item.element, kAXBoundsForRangeParameterizedAttribute as CFString, argument, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXValueGetTypeID(), AXValueGetValue(raw as! AXValue, .cgRect, &box),
                  box.width > 2, box.height > 2, item.frame.insetBy(dx: -4, dy: -4).contains(CGPoint(x: box.midX, y: box.midY)) else { continue }
            return (box, item)
        }
        return nil
    }

    static func isField(_ element: AXUIElement) -> Bool {
        isField(AX.string(element, kAXRoleAttribute) ?? "") || AX.string(element, kAXSubroleAttribute) == "AXSearchField"
    }

    /// A new search replaces the old one, so its words are selected first.
    static func selectSearch(_ field: AXUIElement) {
        let names = [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"].compactMap { AX.string(field, $0)?.lowercased() }
        guard AX.string(field, kAXSubroleAttribute) == "AXSearchField" || names.contains(where: { $0.hasPrefix("search") }),
              let text = AX.string(field, kAXValueAttribute), !text.isEmpty else { return }
        var range = CFRange(location: 0, length: text.utf16.count)
        if let value = AXValueCreate(.cfRange, &range) { AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) }
    }

    /// What lies at a point. Chromium first answers from its last lookup and corrects itself
    /// a moment later, so it is asked twice.
    static func hit(_ root: AXUIElement, at point: CGPoint) async -> AXUIElement? {
        var found: AXUIElement?
        AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &found)
        try? await Task.sleep(for: .milliseconds(40))
        found = nil
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &found) == .success else { return nil }
        return found
    }

    /// False when a header, dialog or another page lies over the start of the item.
    static func isOnTop(_ item: ScreenElement, in app: AXUIElement) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(item.frame.minX + min(20, item.frame.width / 2)), Float(item.frame.midY), &hit) == .success, let hit else { return true }
        func above(_ low: AXUIElement, _ high: AXUIElement) -> Bool {
            var current: AXUIElement? = low
            for _ in 0..<30 {
                guard let element = current else { return false }
                if CFEqual(element, high) { return true }
                current = AX.element(element, kAXParentAttribute)
            }
            return false
        }
        return above(hit, item.element) || above(item.element, hit)
    }

    /// Command menus say that the highlighted row has the focus, while keys go to the search field above it.
    static func pickerField(_ focus: AXUIElement) -> AXUIElement? {
        guard !isField(focus), AX.bool(focus, kAXSelectedAttribute) == true else { return nil }
        var dialog: AXUIElement? = focus
        for _ in 0..<10 {
            guard let element = dialog else { return nil }
            if AX.string(element, kAXSubroleAttribute)?.contains("Dialog") == true { break }
            dialog = AX.element(element, kAXParentAttribute)
        }
        guard let dialog, AX.string(dialog, kAXSubroleAttribute)?.contains("Dialog") == true else { return nil }
        var queue = [dialog], next = 0
        let clock = ContinuousClock.now
        while next < queue.count, next < 60, ContinuousClock.now - clock < .milliseconds(500) {
            let element = queue[next]
            next += 1
            if AX.string(element, kAXRoleAttribute) == "AXComboBox" { return protected(element) ? nil : element }
            queue += AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        return nil
    }

    /// Escape closes an open menu or dialog. Without one it may stop what the app is doing.
    static func isInMenu(_ focus: AXUIElement) -> Bool {
        var current: AXUIElement? = focus
        for _ in 0..<25 {
            guard let element = current else { return false }
            if AX.string(element, kAXRoleAttribute) == "AXMenu" || AX.string(element, kAXSubroleAttribute)?.contains("Dialog") == true { return true }
            current = AX.element(element, kAXParentAttribute)
        }
        return false
    }

    /// Types into the search field of an open command menu. Nil when none is open.
    @MainActor static func typeInPicker(_ text: String, _ app: NSRunningApplication) async -> Bool? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.4)
        guard let focus = AX.element(root, kAXFocusedUIElementAttribute), let field = pickerField(focus) else { return nil }
        guard FrontApp.shared.hasKeys(app), !text.contains(where: \.isNewline), KeySender.write(text) else { return false }
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(40))
            if AX.string(field, kAXValueAttribute)?.contains(text) == true { return true }
        }
        return false
    }

    /// Some search fields hand the caret to a smaller field inside them.
    static func isSame(_ focus: AXUIElement, as field: AXUIElement) -> Bool {
        if CFEqual(focus, field) { return true }
        if let own = pickerField(focus) { return CFEqual(own, field) }
        guard isField(focus), let inner = AX.frame(focus), let outer = AX.frame(field) else { return false }
        return outer.insetBy(dx: -4, dy: -4).contains(inner)
    }

    static func isField(_ role: String) -> Bool { ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role) }

    /// The browser tab in front carries the name of its page, so clicking it does nothing.
    static func isCurrentTab(_ item: ScreenElement) -> Bool {
        item.role == "AXRadioButton" && AX.string(item.element, kAXSubroleAttribute) == "AXTabButton" && AX.value(item.element, kAXValueAttribute) as? Int == 1
    }

    /// What a spoken name means on the page in front: never the tab that is already open,
    /// and the first of several results with that headline.
    static func matchOnPage(_ spoken: String, noun: String, in elements: [ScreenElement]) -> [ScreenElement] {
        var pool = elements, found = match(spoken, noun: noun, in: pool)
        if noun != "tab", let tab = found.first(where: isCurrentTab) {
            pool.removeAll { CFEqual($0.element, tab.element) }
            found = match(spoken, noun: noun, in: pool)
        }
        guard found.count > 1 else { return found }
        let results = found.filter(\.isEntry).sorted { $0.frame.minY < $1.frame.minY }
        return results.isEmpty ? found : [results[0]]
    }

    /// The best match for a spoken name. Several results mean equal matches.
    static func match(_ spoken: String, noun: String, in elements: [ScreenElement]) -> [ScreenElement] {
        func pick(_ pool: [ScreenElement]) -> [ScreenElement] {
            coreMatchScreenControls(spoken: spoken, noun: noun, controls: pool.map { CoreScreenControl(label: $0.label, role: $0.role) })
                .map { pool[Int($0)] }
        }
        let controls = pick(elements.filter { interactive.contains($0.role) })
        let found = controls.isEmpty ? pick(elements.filter { !interactive.contains($0.role) }) : controls
        // A link and the picture inside it are one target.
        var distinct: [ScreenElement] = []
        for item in found where !distinct.contains(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(item.frame) || item.frame.insetBy(dx: -4, dy: -4).contains($0.frame) }) {
            distinct.append(item)
        }
        return distinct
    }
}
