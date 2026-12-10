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

        var text: String? {
            let value = Self.attribute(field, kAXValueAttribute)
            if let text = value as? String { return text }
            if let text = value as? NSAttributedString { return text.string }
            guard let length = Self.attribute(field, kAXNumberOfCharactersAttribute) as? Int,
                  length >= 0 else { return nil }
            if length == 0 { return "" }
            // Some editors expose text only through the range API.
            var range = CFRange(location: 0, length: length)
            guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
            var result: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(
                field, kAXStringForRangeParameterizedAttribute as CFString, parameter, &result
            ) == .success else { return nil }
            return result as? String
        }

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

        // Wait for an editor's asynchronous paste handler and AX readback
        // while returning as soon as the destination confirms insertion.
        for delay in [20, 40, 80, 160, 240, 360] {
            do { try await Task.sleep(for: .milliseconds(delay)) }
            catch { return .unconfirmed }
            if Self.confirmsPaste(text, previous: previous, selection: selection,
                                  current: target.text, currentSelection: target.selection) {
                return .confirmed
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else { return .unconfirmed }
        }
        return .unconfirmed
    }

    static func confirmsPaste(_ text: String, previous: String?, selection: NSRange?,
                             current: String?, currentSelection: NSRange?) -> Bool {
        guard !text.isEmpty, let previous, let current else { return false }
        let original = previous as NSString
        let validSelection = selection.flatMap { range in
            range.location >= 0 && range.location <= original.length &&
                range.length >= 0 && range.length <= original.length - range.location ? range : nil
        }
        if let selection = validSelection {
            let expected = original.replacingCharacters(in: selection, with: text)
            let expectedCaret = NSRange(location: selection.location + text.utf16.count, length: 0)
            if current == expected {
                return current != previous || (currentSelection == expectedCaret && currentSelection != selection)
            }
        }
        guard current != previous else { return false }

        let value = normalizedReadback(current)
        let pasted = normalizedReadback(text)
        // Rich text editors can expose each pasted line as a paragraph.
        let paragraphs = pasted.replacingOccurrences(of: "\n", with: "\n\n")
        let candidates = paragraphs == pasted ? [pasted] : [pasted, paragraphs]
        if let selection = validSelection {
            let prefix = normalizedReadback(original.substring(to: selection.location))
            let suffix = normalizedReadback(original.substring(from: selection.location + selection.length))
            if candidates.contains(where: { value == prefix + $0 + suffix }) { return true }
        }

        // Web and rich text controls can omit the selection. Confirm an
        // insertion if removing the pasted text reconstructs the prior value.
        let before = normalizedReadback(previous)
        let addedLength = value.utf16.count - before.utf16.count
        let matchingLengths = candidates.filter { $0.utf16.count == addedLength }
        guard !matchingLengths.isEmpty else { return false }
        let prefixLength = zip(before.utf16, value.utf16).prefix { $0 == $1 }.count
        let suffixLength = zip(before.utf16.reversed(), value.utf16.reversed()).prefix { $0 == $1 }.count
        let firstInsertion = before.utf16.count - suffixLength
        guard firstInsertion <= prefixLength else { return false }
        let possibleInsertions = NSRange(location: firstInsertion, length: prefixLength - firstInsertion + addedLength)
        return matchingLengths.contains {
            (value as NSString).range(of: $0, options: .literal, range: possibleInsertions).location != NSNotFound
        }
    }

    private static func normalizedReadback(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
            .replacingOccurrences(of: "\u{00a0}", with: " ")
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
