import AppKit
import ApplicationServices

@MainActor
enum DictationInsertion {
    enum Outcome: Equatable {
        case confirmed, noEditableFocus, permissionRequired, unconfirmed

        var notice: String {
            switch self {
            case .confirmed: return ""
            case .noEditableFocus: return "Focus an editable field, then copy and paste this text."
            case .permissionRequired: return "Allow Jarvis in macOS Accessibility settings to paste automatically."
            case .unconfirmed: return "Jarvis couldn’t confirm the paste. Check the destination before copying."
            }
        }
    }

    private struct Target {
        let pid: pid_t
        let field: AXUIElement

        static func focused() -> Target? {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            let application = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(application, 0.08)
            guard let element = attribute(application, kAXFocusedUIElementAttribute),
                  CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
            // The type ID above establishes the Core Foundation reference type.
            let field = element as! AXUIElement
            let role = attribute(field, kAXRoleAttribute) as? String
            guard attribute(field, kAXSubroleAttribute) as? String != "AXSecureTextField",
                  attribute(field, kAXEnabledAttribute) as? Bool != false,
                  let role, ["AXTextField", "AXTextArea", "AXComboBox"].contains(role)
                    || attribute(field, "AXEditable") as? Bool == true,
                  isSettable(field, kAXValueAttribute) || isSettable(field, kAXSelectedTextAttribute)
                    || attribute(field, "AXEditable") as? Bool == true else { return nil }
            return Target(pid: app.processIdentifier, field: field)
        }

        var text: String? { Self.attribute(field, kAXValueAttribute) as? String }

        var selection: NSRange? {
            guard let raw = Self.attribute(field, kAXSelectedTextRangeAttribute),
                  CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &range),
                  range.location >= 0, range.length >= 0 else { return nil }
            return NSRange(location: range.location, length: range.length)
        }

        static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
            return value
        }

        static func isSettable(_ element: AXUIElement, _ key: String) -> Bool {
            var result: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(element, key as CFString, &result) == .success && result.boolValue
        }
    }

    private struct PasteboardWrite {
        let count: Int
        let original: [NSPasteboardItem]
    }
    private static var pendingRestore: PasteboardWrite?

    static func insert(_ text: String) async -> Outcome {
        guard AXIsProcessTrusted(), has_event_posting_permission() else { return .permissionRequired }
        guard let target = Target.focused() else { return .noEditableFocus }
        let previous = target.text
        let selection = target.selection
        guard !Task.isCancelled, let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { return .unconfirmed }
        down.flags = .maskCommand
        up.flags = .maskCommand

        guard let current = Target.focused(), current.pid == target.pid, CFEqual(current.field, target.field) else {
            return .noEditableFocus
        }
        guard writePasteboard(text) else { return .unconfirmed }
        down.postToPid(target.pid)
        up.postToPid(target.pid)

        for delay in [20, 40, 80, 160] {
            do { try await Task.sleep(for: .milliseconds(delay)) }
            catch { return .unconfirmed }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else { return .unconfirmed }
            if Self.confirmsPaste(text, previous: previous, selection: selection,
                                  current: target.text, currentSelection: target.selection) {
                return .confirmed
            }
        }
        return .unconfirmed
    }

    static func confirmsPaste(_ text: String, previous: String?, selection: NSRange?,
                             current: String?, currentSelection: NSRange?) -> Bool {
        guard let previous, let current else { return false }
        if let selection {
            let original = previous as NSString
            guard selection.location <= original.length,
                  selection.length <= original.length - selection.location else { return false }
            let expected = original.replacingCharacters(in: selection, with: text)
            let expectedCaret = NSRange(location: selection.location + text.utf16.count, length: 0)
            return current == expected && (current != previous || (currentSelection == expectedCaret && currentSelection != selection))
        }
        // Some controls expose their value but omit the selection. A newly
        // entered value in an empty field is still attributable to this paste.
        return previous.isEmpty && current == text
    }

    private static func writePasteboard(_ text: String) -> Bool {
        let board = NSPasteboard.general
        let original: [NSPasteboardItem]
        if let pendingRestore, pendingRestore.count == board.changeCount {
            original = pendingRestore.original
        } else {
            original = (board.pasteboardItems ?? []).compactMap { item in
                let copy = NSPasteboardItem()
                for type in item.types {
                    if let data = item.data(forType: type) { copy.setData(data, forType: type) }
                }
                return copy.types.isEmpty ? nil : copy
            }
        }
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string) else { return false }
        board.clearContents()
        guard board.writeObjects([item]) else {
            board.writeObjects(original)
            return false
        }
        let count = board.changeCount
        pendingRestore = PasteboardWrite(count: count, original: original)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            guard let pendingRestore, pendingRestore.count == count else { return }
            Self.pendingRestore = nil
            guard board.changeCount == count else { return }
            board.clearContents()
            if !pendingRestore.original.isEmpty { board.writeObjects(pendingRestore.original) }
        }
        return true
    }
}
