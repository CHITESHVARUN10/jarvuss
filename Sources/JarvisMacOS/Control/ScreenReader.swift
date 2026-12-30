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
                         skipsFields: Bool = false) async -> [ScreenElement] {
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
                if skipsFields, isField(role) || values[10] as? Bool == true || values[11] as? String == "AXSecureTextField" { continue }
                let frame = AX.point(values[6]).flatMap { origin in AX.size(values[7]).map { CGRect(origin: origin, size: $0) } } ?? .zero
                let children = values[8] as? [AXUIElement] ?? []
                // Closed menus list every command in the app; only their titles are on screen.
                if role == "AXMenuBarItem" { if AX.bool(element, kAXSelectedAttribute) == true { queue += children } } else { queue += children }
                guard frame.width > 1, frame.height > 1, values[5] as? Bool != false else { continue }
                if let bounds, !role.hasPrefix("AXMenu"), !bounds.intersects(frame) { continue }
                let text = role == "AXStaticText" || role == "AXLink" ? values[3] as? String : nil
                let own = [values[1] as? String, values[2] as? String, text, values[9] as? String, values[4] as? String]
                var label = own.compactMap { $0 }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
                if label.isEmpty, interactive.contains(role) { label = childText(children) }
                label = label.filter { !$0.unicodeScalars.allSatisfy(\.properties.isDefaultIgnorableCodePoint) }
                guard !label.isEmpty, label.count <= 200 else { continue }
                if interactive.contains(role) || role == "AXStaticText" {
                    found.append(ScreenElement(element: element, label: label, role: role, frame: frame))
                }
            }
            return found
        }.value
    }

    /// Web buttons often keep their text in a child instead of a title.
    static func childText(_ children: [AXUIElement], depth: Int = 0) -> String {
        for child in children.prefix(6) {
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
        let role: String, name: String, labels: [String]
        var isRisky: Bool { labels.contains { coreIsRiskyControl(label: $0) } }
    }

    /// What a control says it is, including text inside it.
    static func identity(_ element: AXUIElement) -> Identity {
        AXUIElementSetMessagingTimeout(element, 0.3)
        let own = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute].compactMap { AX.string(element, $0) }
        let role = AX.string(element, kAXRoleAttribute) ?? ""
        let inside = isField(role) ? "" : childText(AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        let labels = (own + [inside]).filter { !$0.isEmpty }
        return Identity(role: role, name: labels.first ?? "", labels: labels)
    }

    static func name(_ element: AXUIElement) -> String {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute].lazy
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

    /// Some search fields hand the caret to a smaller field inside them.
    static func isSame(_ focus: AXUIElement, as field: AXUIElement) -> Bool {
        if CFEqual(focus, field) { return true }
        guard isField(focus), let inner = AX.frame(focus), let outer = AX.frame(field) else { return false }
        return outer.insetBy(dx: -4, dy: -4).contains(inner)
    }

    static func isField(_ role: String) -> Bool { ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role) }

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
