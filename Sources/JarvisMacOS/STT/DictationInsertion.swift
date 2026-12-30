import AppKit
import ApplicationServices
import Carbon.HIToolbox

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

    /// How a paste was judged. Written to `dictation_verify.jsonl` so a
    /// false copy card can be traced to the app and the evidence that failed.
    enum Evidence: String {
        case exact, folded, fragment, grew, caret, count, notified, assumed
        case unchanged, mismatched, focusLost, noEvents, postFailed, sentBlind
    }

    /// Per-AX-call ceiling. The default is six seconds per call, and focused
    /// elements do not inherit an application's timeout — a busy editor could
    /// stall the verification loop for seconds.
    nonisolated private static let axTimeout: Float = 0.1
    /// Above this many characters the field is read through a window around
    /// the caret instead of copying a terminal scrollback on every check.
    private static let fullReadLimit = 200_000
    private static let budget: Duration = .milliseconds(900)
    private static let checkpoints: [Duration] = [15, 40, 90, 160, 260, 400, 600, 900].map { .milliseconds($0) }

    private struct Target {
        enum Kind { case text, other }
        let pid: pid_t
        let field: AXUIElement
        let kind: Kind
        let role: String

        static func focused() -> Target? {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            let application = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(application, DictationInsertion.axTimeout)
            guard let element = attribute(application, kAXFocusedUIElementAttribute),
                  CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
            // The type ID above establishes the Core Foundation reference type.
            let field = element as! AXUIElement
            AXUIElementSetMessagingTimeout(field, DictationInsertion.axTimeout)
            let role = attribute(field, kAXRoleAttribute) as? String ?? ""
            guard !ScreenReader.protected(role, subrole: attribute(field, kAXSubroleAttribute) as? String,
                                          content: attribute(field, "AXProtectedContent") as? Bool),
                  attribute(field, kAXEnabledAttribute) as? Bool != false else { return nil }
            let editable = attribute(field, "AXEditable") as? Bool == true
            let textRole = ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) || editable
            let settable = isSettable(field, kAXValueAttribute) || isSettable(field, kAXSelectedTextAttribute)
            // Terminals, canvases and custom editors often expose a focused
            // element without a text role, yet accept ⌘V. Paste there too and
            // let the change events decide whether it landed.
            let kind: Kind = textRole && (settable || editable) ? .text : .other
            return Target(pid: app.processIdentifier, field: field, kind: kind, role: role)
        }

        var count: Int? {
            guard let value = Self.attribute(field, kAXNumberOfCharactersAttribute) as? Int, value >= 0 else { return nil }
            return value
        }

        var text: String? {
            let value = Self.attribute(field, kAXValueAttribute)
            if let text = value as? String { return text }
            if let text = value as? NSAttributedString { return text.string }
            guard let length = count else { return nil }
            return length == 0 ? "" : string(in: CFRange(location: 0, length: length))
        }

        /// Some editors expose text only through the range API; very large
        /// fields are read in a window to keep each check cheap.
        func string(in range: CFRange) -> String? {
            var range = range
            guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
            var result: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(
                field, kAXStringForRangeParameterizedAttribute as CFString, parameter, &result
            ) == .success else { return nil }
            if let text = result as? String { return text }
            return (result as? NSAttributedString)?.string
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

    /// What the field looked like at one moment. `windowStart` is set when
    /// only part of a very large field was read.
    struct Snapshot: Equatable {
        var count: Int?
        var selection: NSRange?
        var text: String?
        var windowStart = 0

        var isBlind: Bool { count == nil && selection == nil && text == nil }
    }

    private static func snapshot(_ target: Target, window anchor: Snapshot?, pasteLength: Int) -> Snapshot {
        let count = target.count
        let selection = target.selection
        var snap = Snapshot(count: count, selection: selection)
        if let count, count > fullReadLimit {
            // Read the same window before and after: from a little before the
            // caret to past where the pasted text should end.
            let caret = (anchor?.selection ?? selection)?.location ?? max(0, count - pasteLength)
            let start = anchor?.windowStart ?? max(0, caret - 256)
            let length = max(0, min(count - start, (caret - start) + pasteLength + 512))
            snap.windowStart = start
            snap.text = target.string(in: CFRange(location: start, length: length))
        } else {
            snap.text = target.text
        }
        return snap
    }

    /// Counts AX value and selection changes in the target app. The callback
    /// runs on the main run loop, which keeps spinning while the verification
    /// loop sleeps, so a paste is confirmed within a tick of the editor
    /// applying it instead of at the next fixed checkpoint.
    private final class ChangeObserver {
        private let observer: AXObserver
        private let app: AXUIElement
        private(set) var changes = 0
        private static let names = [kAXValueChangedNotification, kAXSelectedTextChangedNotification]

        init?(pid: pid_t) {
            var created: AXObserver?
            guard AXObserverCreate(pid, { _, _, _, refcon in
                guard let refcon else { return }
                MainActor.assumeIsolated {
                    Unmanaged<ChangeObserver>.fromOpaque(refcon).takeUnretainedValue().changes += 1
                }
            }, &created) == .success, let created else { return nil }
            observer = created
            app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, DictationInsertion.axTimeout)
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            let added = Self.names.filter { AXObserverAddNotification(created, app, $0 as CFString, refcon) == .success }
            guard !added.isEmpty else { return nil }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        }

        func invalidate() {
            for name in Self.names { AXObserverRemoveNotification(observer, app, name as CFString) }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
    }

    // MARK: - Waking Chromium and Electron apps

    /// Chromium and Electron build their accessibility tree only after an
    /// assistive client asks for it. Until then they report no focused element
    /// even while the user is typing. The tree takes about two seconds to
    /// appear, so it is requested when recording starts.
    private static let manualAccessibility = "AXManualAccessibility"
    private static let enhancedInterface = "AXEnhancedUserInterface"
    private static let wakeBudget: Duration = .milliseconds(3500)
    private static var enhancedPIDs: Set<pid_t> = []

    /// Asks the frontmost app for its accessibility tree if it reports no
    /// focused element. Apps that already report one are left alone.
    static func prepareFrontmostApp() {
        guard AXIsProcessTrusted(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else { return }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, axTimeout)
        guard Target.attribute(application, kAXFocusedUIElementAttribute) == nil else { return }
        // Electron's switch has no visible side effects, so it stays on and
        // later dictations need no wait.
        if AXUIElementSetAttributeValue(application, manualAccessibility as CFString, kCFBooleanTrue) == .success { return }
        // Browsers only offer the VoiceOver switch, which can disturb window
        // managers. It is turned off again by `releaseWokenApps`. Chromium
        // returns an error for this call even when it takes effect.
        guard !enhancedPIDs.contains(pid),
              Target.attribute(application, enhancedInterface) as? Bool != true else { return }
        AXUIElementSetAttributeValue(application, enhancedInterface as CFString, kCFBooleanTrue)
        enhancedPIDs.insert(pid)
    }

    static func releaseWokenApps() {
        for pid in enhancedPIDs {
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, axTimeout)
            AXUIElementSetAttributeValue(application, enhancedInterface as CFString, kCFBooleanFalse)
        }
        enhancedPIDs = []
    }

    /// The focused element, waiting for an app that is still building its tree.
    private static func awaitTarget() async -> Target? {
        if let target = Target.focused() { return target }
        let deadline = ContinuousClock.now + wakeBudget
        let own = ProcessInfo.processInfo.processIdentifier
        var lastPID: pid_t?
        while ContinuousClock.now < deadline {
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if pid != lastPID {
                // The words were meant for the app the wait began in, unless that was Jarvis.
                if let lastPID, lastPID != own { return nil }
                lastPID = pid
                prepareFrontmostApp()
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
            if let target = Target.focused() { return target }
        }
        return nil
    }

    /// The app reported no focused element at all. Send ⌘V anyway: the paste
    /// usually lands, and the copy card stays up because nothing can prove it.
    /// Never used when the app did report an element that cannot take text,
    /// or while a password field has secure input on.
    private static func pasteBlind(_ text: String, meantFor original: pid_t?, _ started: ContinuousClock.Instant) -> Outcome {
        guard !Task.isCancelled, !IsSecureEventInputEnabled(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier,
              original == pid || original == ProcessInfo.processInfo.processIdentifier else { return .noEditableFocus }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, axTimeout)
        guard Target.attribute(application, kAXFocusedUIElementAttribute) == nil,
              let (down, up) = pasteKeystroke(), writePasteboard(text) else { return .noEditableFocus }
        down.postToPid(pid)
        up.postToPid(pid)
        return finish(.unconfirmed, .sentBlind, Target(pid: pid, field: application, kind: .other, role: ""), started)
    }

    private static func pasteKeystroke() -> (down: CGEvent, up: CGEvent)? {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return (down, up)
    }

    private struct PasteboardWrite {
        let count: Int
        let original: [NSPasteboardItem]
    }
    private static var pendingRestore: PasteboardWrite?

    static func insert(_ text: String) async -> Outcome {
        let started = ContinuousClock.now
        guard AXIsProcessTrusted(), has_event_posting_permission() else { return .permissionRequired }
        let original = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let target = await awaitTarget() else { return pasteBlind(text, meantFor: original, started) }
        let pasteLength = text.utf16.count
        let before = snapshot(target, window: nil, pasteLength: pasteLength)
        guard !Task.isCancelled, let (down, up) = pasteKeystroke() else {
            return finish(.unconfirmed, .postFailed, target, started)
        }

        guard let current = Target.focused(), current.pid == target.pid, CFEqual(current.field, target.field) else {
            return .noEditableFocus
        }
        let observer = ChangeObserver(pid: target.pid)
        defer { observer?.invalidate() }
        guard writePasteboard(text) else { return finish(.unconfirmed, .postFailed, target, started) }
        down.postToPid(target.pid)
        up.postToPid(target.pid)
        let posted = ContinuousClock.now

        var seen = 0
        var notified = false
        var changed = false
        var next = 0
        while true {
            let elapsed = ContinuousClock.now - posted
            guard elapsed < budget else { break }
            let events = observer?.changes ?? 0
            let due = next < checkpoints.count && elapsed >= checkpoints[next]
            if events != seen || due {
                if events != seen { seen = events; notified = true }
                while next < checkpoints.count && elapsed >= checkpoints[next] { next += 1 }
                let after = snapshot(target, window: before, pasteLength: pasteLength)
                switch judge(text, before: before, after: after, notified: notified) {
                case .some(let evidence): return finish(.confirmed, evidence, target, started)
                case .none: changed = changed || after != before
                }
                // Custom-drawn editors expose no text to compare; a change
                // event after ⌘V is the only signal and needs no more waiting.
                if notified && before.isBlind && after.isBlind {
                    return finish(.confirmed, .notified, target, started)
                }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else {
                    return finish(.unconfirmed, .focusLost, target, started)
                }
            }
            do { try await Task.sleep(for: .milliseconds(6)) }
            catch { return .unconfirmed }
        }

        // Nothing matched within the budget. Only show the copy card when the
        // field could be read and plainly did not take the text. A change
        // event after ⌘V in a field whose text visibly changed is the paste.
        if notified && changed { return finish(.confirmed, .notified, target, started) }
        if target.kind == .text && before.isBlind {
            // A text field that hides its contents and selection gives no
            // evidence either way; the keystroke reached it, so trust it.
            return finish(.confirmed, .assumed, target, started)
        }
        let evidence: Evidence = changed ? .mismatched : (observer == nil ? .noEvents : .unchanged)
        return finish(.unconfirmed, evidence, target, started)
    }

    /// Decides whether `after` shows the pasted text. Returns the strongest
    /// evidence found, or nil when this snapshot does not settle it.
    static func judge(_ text: String, before: Snapshot, after: Snapshot, notified: Bool) -> Evidence? {
        let length = text.utf16.count
        if let previous = before.text, let current = after.text, previous != current {
            let selection = before.selection.map {
                NSRange(location: $0.location - before.windowStart, length: $0.length)
            }
            if confirmsPaste(text, previous: previous, selection: selection, current: current, currentSelection: nil) {
                return .exact
            }
            let pasted = folded(text), was = folded(previous), now = folded(current)
            if !pasted.isEmpty, containsInsertion(pasted, before: was, after: now) { return .folded }
            // Editors that reflow or scroll the field (terminal prompts,
            // chat composers) still show the end of what was pasted near
            // the caret. A run of 24 to 32 letters that was not there before is
            // not a coincidence.
            if pasted.utf16.count >= 24 {
                let tail = String(pasted.suffix(32)), head = String(pasted.prefix(32))
                for fragment in [tail, head] where now.contains(fragment) && !was.contains(fragment) {
                    return .fragment
                }
            }
            // After a change event: the field grew by most of the pasted text.
            if notified, pasted.utf16.count >= 8,
               now.utf16.count - was.utf16.count >= pasted.utf16.count * 3 / 4 {
                return .grew
            }
        }
        if let caret = before.selection, let moved = after.selection,
           moved.length == 0, moved.location == caret.location + length, caret != moved {
            return .caret
        }
        if before.text == nil, let was = before.count, let now = after.count,
           now - was == length - (before.selection?.length ?? 0) {
            return .count
        }
        return nil
    }

    /// Letters and digits only. Editors restyle quotes, collapse spaces,
    /// turn lines into bullets and wrap long lines; the words survive.
    static func folded(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// True when `after` equals `before` with `inserted` placed somewhere,
    /// allowing the insertion to overlap a matching prefix or suffix.
    private static func containsInsertion(_ inserted: String, before: String, after: String) -> Bool {
        let added = after.utf16.count - before.utf16.count
        guard added == inserted.utf16.count, added > 0 else { return false }
        let prefixLength = zip(before.utf16, after.utf16).prefix { $0 == $1 }.count
        let suffixLength = zip(before.utf16.reversed(), after.utf16.reversed()).prefix { $0 == $1 }.count
        let firstInsertion = before.utf16.count - suffixLength
        guard firstInsertion <= prefixLength else { return false }
        let window = NSRange(location: firstInsertion, length: prefixLength - firstInsertion + added)
        return (after as NSString).range(of: inserted, options: .literal, range: window).location != NSNotFound
    }

    @discardableResult
    private static func finish(_ outcome: Outcome, _ evidence: Evidence, _ target: Target,
                               _ started: ContinuousClock.Instant) -> Outcome {
        let elapsed = ContinuousClock.now - started
        let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        let app = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier ?? "unknown"
        DictationDevLog.append([
            "outcome": outcome == .confirmed ? "confirmed" : "unconfirmed",
            "evidence": evidence.rawValue, "app": app, "role": target.role,
            "kind": target.kind == .text ? "text" : "other", "verify_ms": ms,
        ], fileName: "dictation_verify.jsonl")
        return outcome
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
        return candidates.contains { containsInsertion($0, before: before, after: value) }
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
        // Clipboard history apps skip what is only there for a moment.
        for mark in ["org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"] { item.setData(Data(), forType: .init(mark)) }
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
