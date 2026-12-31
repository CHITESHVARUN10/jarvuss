import AppKit
import ApplicationServices

/// The window that asks which file to open, upload or save. While one is in
/// front, "yes" means its Open button and "go to Downloads" means its own list,
/// so no assistant has to work that out.
@MainActor
enum FilePanel {
    @MainActor struct Panel {
        let app: NSRunningApplication, element: AXUIElement
        /// The folder shown, as the menu above the list names it.
        var folder: String { FilePanel.part("where popup", of: element).flatMap { AX.string($0, kAXValueAttribute) } ?? "" }
    }

    /// Everything the words ask of the file window in front, or nil when none is open.
    static func plan(_ text: String) -> [PlannedAction]? {
        let steps = coreFilePanelCommand(raw: text)
        guard !steps.isEmpty, current() != nil else { return nil }
        return RustPipeline.map(steps)
    }

    static func current() -> Panel? {
        guard AXIsProcessTrusted(), let app = FrontApp.shared.window else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.25)
        if isPanel(window) { return Panel(app: app, element: window) }
        // Some apps hang it from their window instead.
        let sheet = (AX.value(window, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(40).first { AX.string($0, kAXRoleAttribute) == kAXSheetRole && isPanel($0) }
        return sheet.map { Panel(app: app, element: $0) }
    }

    private static func isPanel(_ element: AXUIElement) -> Bool { ["open-panel", "save-panel"].contains(AX.string(element, kAXIdentifierAttribute) ?? "") }

    /// What the assistant is told, without any names of files.
    static func summary() -> String? {
        guard let panel = current() else { return nil }
        let ready = part("OKButton", of: panel.element).flatMap { AX.bool($0, kAXEnabledAttribute) } == true
        return "File window: open in front, showing a folder\(ready ? ", and its Open button can be pressed" : ", nothing chosen yet"). Work inside it. Never use Finder for it."
    }

    static func perform(_ command: DesktopCommand) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let panel = current() else { return failed("No file window is open.") }
        return switch command.op {
        case .panelAccept: await press("OKButton", in: panel)
        case .panelCancel: await press("CancelButton", in: panel)
        default: await go(to: command.target, in: panel)
        }
    }

    // MARK: - Buttons

    /// Puts the cursor on the button that comes next, so an answer needs no more looking.
    static func getReady() async {
        guard let panel = current(), let button = part("OKButton", of: panel.element), let frame = AX.frame(button) else { return }
        if await JarvisCursor.shared.glide(to: CGPoint(x: frame.midX, y: frame.midY), activity: UserActivity()) { JarvisCursor.shared.stay() }
    }

    private static func press(_ id: String, in panel: Panel) async -> ControllerResult {
        guard let button = part(id, of: panel.element), let frame = AX.frame(button) else { return failed("I can’t find that button in the file window.") }
        let name = AX.string(button, kAXTitleAttribute) ?? "Open", accepts = id == "OKButton"
        guard AX.bool(button, kAXEnabledAttribute) != false else { return failed("Select a file first, then I can press \(name).") }
        let count = accepts ? chosen(in: panel) : 0, folder = panel.folder
        guard await JarvisCursor.shared.glide(to: CGPoint(x: frame.midX, y: frame.midY), activity: UserActivity()) else { return failed("Stopped, because you took over.") }
        defer { JarvisCursor.shared.fade() }
        guard !Task.isCancelled, AX.bool(button, kAXEnabledAttribute) != false else { return failed("The file window changed, so I stopped.") }
        JarvisCursor.shared.press()
        let status = AXUIElementPerformAction(button, kAXPressAction as CFString)
        guard status == .success || status == .cannotComplete || status == .invalidUIElement else { return failed("The file window didn’t accept the click.") }
        for _ in 0..<60 {
            if current().map({ !CFEqual($0.element, panel.element) }) ?? true {
                if accepts { UndoJournal.shared.cannotUndo("opening the files") }
                return done(accepts ? "Opened \(count > 1 ? "the \(count) files" : "the file")." : "Closed the file window.")
            }
            if accepts, !folder.isEmpty, panel.folder != folder { return done("Opened \(panel.folder).") }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return .unchecked("Pressed \(name), but the file window is still open.")
    }

    private static func chosen(in panel: Panel) -> Int {
        guard let list = first(in: panel.element, where: { AX.string($0, kAXIdentifierAttribute) == "ListView" }) else { return 0 }
        return (AX.value(list, kAXSelectedRowsAttribute) as? [AXUIElement])?.count ?? 0
    }

    // MARK: - Folders

    private static func go(to name: String, in panel: Panel) async -> ControllerResult {
        let before = panel.folder
        func arrived(at folder: String?) async -> Bool {
            for _ in 0..<30 {
                let now = panel.folder
                if folder.map({ same($0, now) }) ?? (now != before && !now.isEmpty) {
                    // The list follows a moment after the name.
                    try? await Task.sleep(for: .milliseconds(180))
                    return true
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return false
        }
        if name == "back" {
            guard let button = first(in: panel.element, where: { AX.string($0, kAXSubroleAttribute) == "AXSegment" }), AX.bool(button, kAXEnabledAttribute) != false,
                  AXUIElementPerformAction(button, kAXPressAction as CFString) == .success, await arrived(at: nil) else { return failed("There is no folder to go back to.") }
            return done("Back in \(panel.folder).")
        }
        if same(name, before) { return done("\(before) is already open here.") }
        if let row = sidebar(name, in: panel.element) {
            if let frame = AX.frame(row.element), !frame.isEmpty { guard await JarvisCursor.shared.glide(to: CGPoint(x: frame.midX, y: frame.midY), activity: UserActivity()) else { return failed("Stopped, because you took over.") } }
            defer { JarvisCursor.shared.fade() }
            JarvisCursor.shared.press()
            // The first try can get lost while the window is still loading.
            for _ in 0..<2 {
                AXUIElementSetAttributeValue(row.list, kAXSelectedRowsAttribute as CFString, [row.element] as CFArray)
                if await arrived(at: row.name) { return done("Showing \(row.name).") }
            }
        }
        let path = known[name] ?? FolderFinder.find(name)?.path
        if let path {
            guard await type(path, in: panel) else { return failed("The file window didn’t open ‘\(name)’.") }
            let folder = FileManager.default.displayName(atPath: (path as NSString).expandingTildeInPath)
            return await arrived(at: folder) ? done("Showing \(folder).") : failed("The file window didn’t open ‘\(name)’.")
        }
        guard await ListPicker.enter(name, in: panel.app), await arrived(at: nil) else { return failed("I can’t find a folder called ‘\(name)’ here.") }
        return done("Showing \(panel.folder).")
    }

    private static let known = ["downloads": "~/Downloads", "documents": "~/Documents", "desktop": "~/Desktop", "pictures": "~/Pictures", "movies": "~/Movies", "music": "~/Music", "home": "~", "applications": "/Applications"]

    static func same(_ spoken: String, _ shown: String) -> Bool {
        func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        return !shown.isEmpty && plain(spoken) == plain(shown)
    }

    /// A folder at the side, such as Downloads or one the user put there.
    private static func sidebar(_ name: String, in panel: AXUIElement) -> (element: AXUIElement, list: AXUIElement, name: String)? {
        guard let list = first(in: panel, where: { AX.string($0, kAXRoleAttribute) == "AXOutline" && AX.string($0, kAXIdentifierAttribute) != "ListView" }) else { return nil }
        let rows = (AX.value(list, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(80).filter { AX.string($0, kAXRoleAttribute) == "AXRow" }
        return rows.lazy.map { ($0, list, ScreenReader.childText([$0])) }.first { same(name, $0.2) }
    }

    /// "Go to folder" reaches places the side list does not show.
    private static func type(_ path: String, in panel: Panel) async -> Bool {
        guard await FrontApp.shared.activateTarget() == panel.app, await KeySender.press("cmd+shift+g") else { return false }
        let root = AXUIElementCreateApplication(panel.app.processIdentifier)
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(40))
            guard let field = AX.element(root, kAXFocusedUIElementAttribute), ScreenReader.isField(field), AX.string(field, kAXSubroleAttribute) != "AXSearchField" else { continue }
            guard FrontApp.shared.hasKeys(panel.app), !Task.isCancelled, await KeySender.press("cmd+a"), KeySender.write(path) else { return false }
            for _ in 0..<20 where AX.string(field, kAXValueAttribute)?.hasPrefix(path) != true { try? await Task.sleep(for: .milliseconds(25)) }
            guard AX.string(field, kAXValueAttribute)?.hasPrefix(path) == true, FrontApp.shared.hasKeys(panel.app) else { return false }
            return await KeySender.press("return")
        }
        return false
    }

    // MARK: - Parts

    private static func part(_ id: String, of panel: AXUIElement) -> AXUIElement? { first(in: panel) { AX.string($0, kAXIdentifierAttribute) == id } }

    /// Looks around the lists, never through every file in them.
    private static func first(in panel: AXUIElement, where fits: (AXUIElement) -> Bool) -> AXUIElement? {
        var queue = [panel], next = 0
        while next < queue.count, next < 300 {
            let item = queue[next]
            next += 1
            AXUIElementSetMessagingTimeout(item, 0.25)
            if next > 1, fits(item) { return item }
            guard !["AXOutline", "AXTable", "AXList", "AXBrowser", "AXGrid", "AXScrollBar"].contains(AX.string(item, kAXRoleAttribute) ?? "") else { continue }
            queue += AX.value(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        return nil
    }

    private static func done(_ message: String) -> ControllerResult { ControllerResult(message: message, success: true, verification: .verified) }
    private static func failed(_ message: String) -> ControllerResult { ControllerResult(message: message, success: false) }
}
