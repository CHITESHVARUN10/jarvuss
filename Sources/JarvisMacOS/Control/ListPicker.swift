import AppKit
import ApplicationServices
import UniformTypeIdentifiers

/// Selects one or more files or rows in the list in front, such as Finder or
/// the box that asks what to upload. The user's pointer and keys stay free.
@MainActor
enum ListPicker {
    enum Change: Int { case replace, add, remove }

    struct Row: @unchecked Sendable {
        let element: AXUIElement, list: AXUIElement, attribute: String
        let name: String, isFile: Bool, isVisible: Bool, frame: CGRect
        /// The heading it stands under, such as "Images" in Finder.
        var section = ""
        var url: URL? { ListPicker.address(element) }
    }

    nonisolated private static func address(_ element: AXUIElement, _ depth: Int = 0) -> URL? {
        if let url = AX.value(element, kAXURLAttribute) as? URL { return url }
        guard depth < 4 else { return nil }
        return (AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(4).lazy.compactMap { address($0, depth + 1) }.first
    }

    static func select(_ spoken: [String], kind: String, _ change: Change) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = FrontApp.shared.target else { return failed("Open the list with your files first.") }
        let rows = await rows(in: app), title = app.localizedName ?? "this app"
        guard !rows.isEmpty else { return failed("I can’t find a list of files in \(title).") }
        switch match(spoken, kind, rows) {
        case .failure(let problem): return failed(problem.text)
        case .success(let wanted):
            let result = await set(wanted, change, in: app)
            // The next step is nearly always Open, so the cursor already waits there.
            if result.success, change != .remove, FilePanel.current() != nil {
                Task { await FilePanel.getReady() }
                return ControllerResult(message: "\(result.message) Say “yes” to open \(wanted.count == 1 ? "it" : "them").", success: true, verification: .verified)
            }
            return result
        }
    }

    /// Goes into a folder of the list in a file window.
    static func enter(_ name: String, in app: NSRunningApplication) async -> Bool {
        let rows = await rows(in: app).filter(\.isFile)
        guard case .success(let found) = match([name], "folder", rows), found.count == 1, let folder = found.first, let item = opener(folder.element) else { return false }
        // It can report an error although the folder opens, so the caller looks at what is shown.
        AXUIElementPerformAction(item, "AXOpen" as CFString)
        return true
    }

    /// Opens files or folders that can be seen, the way a double-click does.
    static func open(_ spoken: [String], kind: String) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = FrontApp.shared.target else { return failed("Open the list with your files first.") }
        let rows = await rows(in: app).filter(\.isFile)
        guard !rows.isEmpty else { return failed("I can’t find a list of files in \(app.localizedName ?? "this app").") }
        switch match(spoken, kind, rows) {
        case .failure(let problem): return failed(problem.text)
        case .success(let wanted): return await open(wanted, in: app)
        }
    }

    /// "Open the BP logo" while Finder shows that file. Nil when no file there clearly fits.
    static func openShown(_ name: String, kind: String = "") async -> ControllerResult? {
        guard AXIsProcessTrusted(), let app = FrontApp.shared.target, app.bundleIdentifier == "com.apple.finder" else { return nil }
        let bare = name.replacingOccurrences(of: #"(?i)^((the|that|this|my|a|an) )+|( (file|document|folder))+$"#, with: "", options: .regularExpression)
        let rows = await rows(in: app).filter { $0.isFile && $0.isVisible }
        let isKind = kinds[bare.lowercased()], wanted = bare.isEmpty || isKind != nil ? "only" : bare
        guard !(bare.isEmpty && kind.isEmpty), case .success(let found) = match([wanted], isKind ?? kind, rows) else { return nil }
        return await open(found, in: app)
    }
    private static let kinds = ["image": "image", "picture": "image", "photo": "image", "video": "video", "movie": "video", "pdf": "pdf",
                                "jpg": "jpg", "jpeg": "jpg", "png": "png", "csv": "csv"]

    static func open(_ rows: [Row], in app: NSRunningApplication) async -> ControllerResult {
        guard let first = rows.first, rows.count <= 10 else { return failed("Please open ten files or fewer at once.") }
        var activity = UserActivity()
        guard FrontApp.shared.target == app, await JarvisCursor.shared.glide(to: CGPoint(x: first.frame.midX, y: first.frame.midY), activity: activity) else { return failed("Stopped, because you took over.") }
        defer { JarvisCursor.shared.fade() }
        let names = rows.prefix(3).map { "‘\($0.name.prefix(40))’" }.joined(separator: ", ")
        let more = rows.count > 3 ? " and \(rows.count - 3) more" : ""
        // A script or app does something as soon as it is opened. Without an address there is no telling.
        let risky = rows.filter { $0.url.map(FileSearchController.runsCode) ?? true }
        if !risky.isEmpty {
            guard await ActionConfirmation.shared.ask("Open \(names)\(more)?", detail: warning(risky.map(\.name)), action: "Open") else { return failed("Didn’t open it.") }
            activity = UserActivity()
        }
        guard rows.allSatisfy(isSame), FrontApp.shared.target == app, !activity.happened, !Task.isCancelled else { return failed("The list changed, so I stopped.") }
        let check = await EffectCheck(app)
        JarvisCursor.shared.press()
        var refused = false
        for row in rows {
            guard let item = opener(row.element) else { return failed("\(app.localizedName ?? "This app") doesn’t let me open ‘\(row.name.prefix(40))’.") }
            // Finder reports an error in list view although the file opens, so what appears decides.
            if AXUIElementPerformAction(item, "AXOpen" as CFString) != .success { refused = true }
        }
        // Another app comes to the front, or a folder takes the place of the list.
        var opened = false
        for _ in 0..<40 where !opened {
            opened = NSWorkspace.shared.frontmostApplication != app
            if !opened { opened = await check.changed(within: .milliseconds(50)) }
        }
        guard opened || !refused else { return failed("\(names) didn’t open.") }
        guard opened else { return .unchecked("Asked to open \(names), but nothing has appeared yet.") }
        return ControllerResult(message: "Opened \(names)\(more).", success: true, verification: .verified)
    }

    /// Names every file that can start something, so none hides behind "and 4 more".
    nonisolated static func warning(_ names: [String]) -> String {
        "\(names.map { "‘\($0.count > 60 ? "\($0.prefix(40))…\($0.suffix(15))" : $0)’" }.joined(separator: ", ")) can run a program."
    }

    /// Lists reuse their rows, so one can stand for another file a moment later.
    private static func isSame(_ row: Row) -> Bool { (file(row.element) ?? ScreenReader.childText([row.element])) == row.name }

    nonisolated private static func opener(_ element: AXUIElement, _ depth: Int = 0) -> AXUIElement? {
        if AX.actions(element).contains("AXOpen") { return element }
        guard depth < 4 else { return nil }
        return (AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(6).lazy.compactMap { opener($0, depth + 1) }.first
    }

    struct Problem: Error { let text: String }

    private static func match(_ spoken: [String], _ kind: String, _ rows: [Row]) -> Result<[Row], Problem> {
        var wanted: [Int] = []
        for item in spoken {
            // "#1@images" is the first one under that heading.
            let parts = item.split(separator: "@", maxSplits: 1).map(String.init), name = parts.first ?? "", heading = parts.count > 1 ? parts[1] : ""
            let part = heading.isEmpty ? Array(rows.indices) : rows.indices.filter { isUnder(heading, rows[$0].section) }
            guard !part.isEmpty else { return .failure(Problem(text: "I can’t find a section called ‘\(heading)’ here.")) }
            let pool = part.map { (name: rows[$0].name, isVisible: rows[$0].isVisible) }
            let found = find(name, kind: kind, in: pool)
            let place = heading.isEmpty ? "in this list" : "under \(rows[part[0]].section)"
            guard !found.isEmpty else {
                if name == "only", pool.contains(where: { fits($0.name, kind) }) { return .failure(Problem(text: "There is more than one \(kind.isEmpty ? "file" : kind) \(place). Say which, such as “the first one”.")) }
                let what = name.hasPrefix("#") ? "number \(name.dropFirst())\(kind.isEmpty ? "" : " of the \(kind)s")" : name == "only" || name == "all" ? "any \(kind.isEmpty ? "file" : kind)" : "‘\(name)’"
                return .failure(Problem(text: "I can’t find \(what) \(place)."))
            }
            wanted += found.map { part[$0] }.filter { !wanted.contains($0) }
        }
        return .success(wanted.map { rows[$0] })
    }

    /// "Movie" means the heading "Movies", and "pictures" means "Images".
    nonisolated static func isUnder(_ spoken: String, _ heading: String) -> Bool {
        func plain(_ text: String) -> String {
            let words = text.lowercased().split(separator: " ").map { $0.count > 3 && $0.hasSuffix("s") ? String($0.dropLast()) : String($0) }.joined(separator: " ")
            return ["picture": "image", "photo": "image", "video": "movie", "pdf": "pdf document", "pdfs": "pdf document", "doc": "document", "directory": "folder", "audio": "music", "others": "other"][words] ?? words
        }
        return !heading.isEmpty && plain(spoken) == plain(heading)
    }

    /// Selects rows found earlier and checks that the list agrees.
    static func set(_ rows: [Row], _ change: Change, in app: NSRunningApplication) async -> ControllerResult {
        guard let first = rows.first else { return failed("There is nothing to select.") }
        guard rows.allSatisfy({ CFEqual($0.list, first.list) }) else { return failed("Those are in different lists.") }
        guard FrontApp.shared.target == app, await JarvisCursor.shared.glide(to: CGPoint(x: first.frame.midX, y: first.frame.midY), activity: UserActivity()) else { return failed("Stopped, because you took over.") }
        defer { JarvisCursor.shared.fade() }
        let before = selection(first)
        func has(_ list: [AXUIElement], _ row: Row) -> Bool { list.contains { CFEqual($0, row.element) } }
        let wanted: [AXUIElement] = switch change {
        case .replace: rows.map(\.element)
        case .add: before + rows.filter { !has(before, $0) }.map(\.element)
        case .remove: before.filter { old in !rows.contains { CFEqual($0.element, old) } }
        }
        guard rows.allSatisfy(isSame), FrontApp.shared.target == app, !Task.isCancelled else { return failed("The list changed, so I stopped.") }
        JarvisCursor.shared.press()
        guard AXUIElementSetAttributeValue(first.list, first.attribute as CFString, wanted as CFArray) == .success else { return failed("This list didn’t accept the selection.") }
        for _ in 0..<20 {
            let now = selection(first)
            if now.count == wanted.count, rows.allSatisfy({ has(now, $0) == (change != .remove) }) {
                let list = first.list, attribute = first.attribute
                UndoJournal.shared.record("selecting", minor: true) { AXUIElementSetAttributeValue(list, attribute as CFString, before as CFArray) == .success }
                let names = rows.prefix(4).map { String($0.name.prefix(40)) }.joined(separator: ", ")
                return ControllerResult(message: "\(change == .remove ? "Unselected" : "Selected") \(rows.count > 4 ? "\(rows.count) items" : names).", success: true, verification: .verified)
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return failed(rows.count > 1 && selection(first).count == 1 ? "This list lets you choose only one." : "The selection didn’t change.")
    }

    private static func failed(_ message: String) -> ControllerResult { ControllerResult(message: message, success: false) }
    private static func selection(_ row: Row) -> [AXUIElement] { AX.value(row.list, row.attribute) as? [AXUIElement] ?? [] }

    // MARK: - Finding

    /// The list an element belongs to and the part of it that can be selected.
    nonisolated static func row(_ element: AXUIElement) -> Row? {
        var item = element
        for _ in 0..<8 {
            guard let parent = AX.element(item, kAXParentAttribute) else { return nil }
            if let attribute = attribute(parent) {
                let file = file(item)
                return Row(element: item, list: parent, attribute: attribute, name: file ?? ScreenReader.childText([item]), isFile: file != nil, isVisible: true, frame: AX.frame(item) ?? .zero)
            }
            item = parent
        }
        return nil
    }

    nonisolated private static func attribute(_ list: AXUIElement) -> String? {
        [kAXSelectedRowsAttribute, kAXSelectedChildrenAttribute].first {
            var canSet = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(list, $0 as CFString, &canSet) == .success && canSet.boolValue
        }
    }

    nonisolated private static func file(_ element: AXUIElement, _ depth: Int = 0) -> String? {
        if let name = AX.string(element, kAXFilenameAttribute), !name.isEmpty { return name }
        guard depth < 4 else { return nil }
        for child in (AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(4) {
            if let name = file(child, depth + 1) { return name }
        }
        return nil
    }

    /// The rows of the largest list in the window, files before anything else, from the top.
    private static func rows(in app: NSRunningApplication) async -> [Row] {
        let pid = app.processIdentifier
        return await Task.detached(priority: .userInitiated) {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.4)
            guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute) else { return [] }
            var queue: [(element: AXUIElement, view: CGRect)] = [(window, AX.frame(window) ?? .zero)], next = 0, lists: [[Row]] = []
            let deadline = ContinuousClock.now + .milliseconds(2500)
            while next < queue.count, next < 1500, ContinuousClock.now < deadline {
                var (element, view) = queue[next]
                next += 1
                AXUIElementSetMessagingTimeout(element, 0.3)
                let role = AX.string(element, kAXRoleAttribute) ?? ""
                guard !["AXWebArea", "AXToolbar", "AXMenuBar"].contains(role) else { continue }
                if role == "AXScrollArea", let frame = AX.frame(element) { view = view.intersection(frame) }
                let children = AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
                if ["AXOutline", "AXTable", "AXList", "AXGrid"].contains(role), let attribute = attribute(element) {
                    var found: [Row] = []
                    for child in children where ContinuousClock.now < deadline {
                        guard let frame = AX.frame(child), frame.height > 4, AX.string(child, kAXRoleAttribute) != "AXColumn" else { continue }
                        let file = file(child), name = file ?? ScreenReader.childText([child])
                        // The middle has to show, or the row is under the edge.
                        if !name.isEmpty { found.append(Row(element: child, list: element, attribute: attribute, name: name, isFile: file != nil, isVisible: view.contains(CGPoint(x: view.midX, y: frame.midY)) && view.intersects(frame), frame: frame)) }
                    }
                    // Icons can come in any order.
                    // Finder puts the files of each heading in a list of their own.
                    if AX.string(element, kAXSubroleAttribute) == "AXCollectionList" {
                        let parts = children.filter { AX.string($0, kAXSubroleAttribute) == "AXSectionList" }
                        if !parts.isEmpty { found = [] }
                        for part in parts where ContinuousClock.now < deadline {
                            let heading = ScreenReader.name(part)
                            for child in AX.value(part, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                                guard let frame = AX.frame(child), frame.height > 4, let name = file(child) else { continue }
                                found.append(Row(element: child, list: element, attribute: attribute, name: name, isFile: true, isVisible: view.contains(CGPoint(x: frame.midX, y: frame.midY)), frame: frame, section: heading))
                            }
                        }
                    }
                    found.sort { abs($0.frame.minY - $1.frame.minY) > min($0.frame.height, $1.frame.height) * 0.5 ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX }
                    // In a plain list the heading is a row between the files.
                    if found.contains(where: \.isFile) {
                        var heading = ""
                        for index in found.indices { if !found[index].isFile { heading = found[index].name } else if found[index].section.isEmpty { found[index].section = heading } }
                    }
                    if !found.isEmpty { lists.append(found); continue }
                }
                queue += children.map { ($0, view) }
            }
            func files(_ list: [Row]) -> Int { list.count(where: \.isFile) }
            return lists.max { (files($0), $0.count) < (files($1), $1.count) } ?? []
        }.value
    }

    /// Which rows one spoken part means: "#2", "#-1", "all" or a name.
    nonisolated static func find(_ spoken: String, kind: String, in rows: [(name: String, isVisible: Bool)]) -> [Int] {
        let fitting = rows.indices.filter { fits(rows[$0].name, kind) }
        if spoken == "all" { return fitting }
        if spoken == "only" {
            let seen = fitting.filter { rows[$0].isVisible }
            return seen.count == 1 ? seen : fitting.count == 1 ? fitting : []
        }
        if spoken.hasPrefix("#"), let place = Int(spoken.dropFirst()) {
            // People count what they see.
            let seen = fitting.filter { rows[$0].isVisible }, index = place < 0 ? seen.count + place : place - 1
            return seen.indices.contains(index) ? [seen[index]] : []
        }
        let said = split(spoken)
        let pool = fitting.filter { said.kind.isEmpty || split(rows[$0].name).kind == said.kind }
        for test in [{ $0 == said.stem }, { $0.hasPrefix(said.stem) }, { $0.contains(said.stem) }] as [(String) -> Bool] {
            let found = pool.filter { test(split(rows[$0].name).stem) }
            if found.count == 1 { return found }
            let seen = found.filter { rows[$0].isVisible }
            if seen.count == 1 { return seen }
            if found.count > 1 { return [] }
        }
        // Speech spells names its own way: "party" for "pati".
        let near = pool.map { (index: $0, distance: distance(said.stem, split(rows[$0].name).stem)) }.sorted { $0.distance < $1.distance }
        guard let best = near.first, said.stem.count > 2, Double(best.distance) <= Double(said.stem.count) * 0.4,
              near.count == 1 || near[1].distance > best.distance else { return [] }
        return [best.index]
    }

    nonisolated private static func split(_ name: String) -> (stem: String, kind: String) {
        let whole = name.lowercased(), ending = (whole as NSString).pathExtension
        let kind = ending.count <= 5 && !ending.contains(" ") ? ending : ""
        let stem = (kind.isEmpty ? whole : String(whole.dropLast(kind.count + 1))).filter { $0.isLetter || $0.isNumber }
        return (stem, kind == "jpeg" ? "jpg" : kind)
    }

    nonisolated static func fits(_ name: String, _ kind: String) -> Bool {
        let type = UTType(filenameExtension: (name as NSString).pathExtension)
        return switch kind {
        case "image": type?.conforms(to: .image) == true
        case "screenshot": type?.conforms(to: .image) == true && name.lowercased().contains("screenshot")
        case "video": type?.conforms(to: .audiovisualContent) == true && type?.conforms(to: .audio) == false
        case "pdf": type?.conforms(to: .pdf) == true
        case "folder": (name as NSString).pathExtension.isEmpty
        case "document": type.map { type in [.text, .pdf, .spreadsheet, .presentation, .compositeContent].contains { type.conforms(to: $0) } } == true
        case "spreadsheet": type.map { $0.conforms(to: .spreadsheet) || $0.conforms(to: .commaSeparatedText) } == true
        case "presentation": type?.conforms(to: .presentation) == true
        case "audio": type?.conforms(to: .audio) == true
        case "", "file", "mail", "note": true
        // "The first JPG" names the ending.
        default: split(name).kind == (kind == "jpeg" ? "jpg" : kind)
        }
    }

    nonisolated static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var corner = row[0]
            row[0] = i + 1
            for (j, y) in b.enumerated() {
                let cost = min(row[j + 1] + 1, row[j] + 1, corner + (x == y ? 0 : 1))
                (corner, row[j + 1]) = (row[j + 1], cost)
            }
        }
        return row[b.count]
    }
}
