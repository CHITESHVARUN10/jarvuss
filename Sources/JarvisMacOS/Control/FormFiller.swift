import AppKit
import ApplicationServices

/// Fills in the form in front: text, numbers, dates, boxes, switches and lists.
/// In a list the real choice is picked, because words typed there are often dropped.
/// Everything happens on this Mac without a model.
@MainActor
enum FormFiller {
    enum Kind { case text, choice, combo, toggle, radio, slider, date, datePart }
    struct Field: @unchecked Sendable {
        let element: AXUIElement, kind: Kind, label: String, group: String, frame: CGRect
        var parts: [AXUIElement] = []
        var isWeb = false
    }
    struct Choice: @unchecked Sendable { let element: AXUIElement, label: String, frame: CGRect }
    /// What a step asks for, as Rust numbers it.
    enum Wish: Int { case set, tick, untick, option, clear, code }

    private static var last: (pid: pid_t, title: String, at: ContinuousClock.Instant, fields: [Field])?

    // MARK: - Understanding

    /// The steps these words mean, or nil when one of them is not about this form.
    static func plan(_ text: String, instead: [PlannedAction]?) async -> [PlannedAction]? {
        guard LiveControl.shared.isActive, AXIsProcessTrusted(), let app = FrontApp.shared.target, !DesktopController.isTerminal(app), !T3Code.isT3(app),
              canReplace(instead) else { return nil }
        var steps = commands(text)
        // "The one by the river" describes a choice, which takes understanding.
        guard !steps.contains(where: { $0.target.range(of: #"^(the|that|this|whichever|whatever) (one|option|choice|entry)s?\b.*\w \w"#, options: [.regularExpression, .caseInsensitive]) != nil }) else { return nil }
        guard !steps.isEmpty, !steps.contains(where: { $0.value == Wish.code.rawValue }) else { return nil }
        // "Click on India" is an ordinary click unless a list is open.
        if steps.count == 1, steps[0].place.isEmpty {
            let lists = await openChoices(app, quick: instead?.isEmpty == false)
            if !lists.isEmpty { return pick(steps[0].target, from: lists) == nil ? nil : steps.map { .desktop($0) } }
            if let instead, !instead.isEmpty { return nil }
        }
        let fields = await read(app)
        guard !fields.isEmpty else { return nil }
        steps = steps.flatMap { split($0, fields) }
        guard steps.allSatisfy({ find($0, in: fields) != nil }) else { return nil }
        return steps.map { .desktop($0) }
    }

    /// A code from a message, which is handled apart so that nothing keeps it.
    static func code(_ text: String) -> DesktopCommand? { commands(text).first { $0.value == Wish.code.rawValue } }

    private static func commands(_ text: String) -> [DesktopCommand] {
        RustPipeline.map(coreFormCommand(raw: text)).compactMap { if case .desktop(let command) = $0 { command } else { nil } }
    }

    /// Volume, Wi-Fi, windows and the like keep their own meaning.
    nonisolated static func canReplace(_ actions: [PlannedAction]?) -> Bool {
        guard let actions, !actions.isEmpty else { return true }
        return actions.allSatisfy {
            switch $0 {
            case .openApp, .searchWeb, .aiQuery, .fileQuery, .searchFiles: true
            case .desktop(let command): [.click, .selectItems, .openItems].contains(command.op) || command.op == .typeText && command.place.isEmpty
            default: false
            }
        }
    }

    /// "Date of birth" can be three fields: month, day and year.
    private static func split(_ step: DesktopCommand, _ fields: [Field]) -> [DesktopCommand] {
        guard step.value == Wish.set.rawValue, let date = coreSpokenDate(text: step.target) else { return [step] }
        if let field = find(step, in: fields), field.first?.kind != .datePart, field.first?.kind != .choice { return [step] }
        let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
        let parts = [("month", months[Int(date.month) - 1]), ("day", "\(date.day)"), ("year", "\(date.year)")].map { DesktopCommand(op: .fillForm, target: $0.1, place: $0.0) }
        return parts.allSatisfy { find($0, in: fields) != nil } ? parts : [step]
    }

    /// The field a step is about. A group of radio buttons comes back as all of them.
    static func find(_ step: DesktopCommand, in fields: [Field]) -> [Field]? {
        let wish = Wish(rawValue: step.value) ?? .set
        let pool: [Field] = switch wish {
        case .tick: fields.filter { [.toggle, .radio].contains($0.kind) }
        case .untick: fields.filter { $0.kind == .toggle }
        case .clear: fields.filter { [.text, .combo].contains($0.kind) }
        default: fields.filter { $0.kind != .radio }
        }
        if wish == .option {
            let radios = fields.filter { $0.kind == .radio }
            if step.target.hasPrefix("#"), let number = Int(step.target.dropFirst()) {
                guard Set(radios.map(\.group)).count == 1, let index = place(number, of: radios.count) else { return nil }
                return [radios[index]]
            }
            return best(step.target, radios + fields.filter { $0.kind == .toggle }).map { [$0] }
        }
        var groups: [String] = []
        if wish == .set { for field in fields where field.kind == .radio && !field.group.isEmpty && !groups.contains(field.group) { groups.append(field.group) } }
        let found = coreMatchFields(spoken: step.place, labels: pool.map(\.label) + groups).map(Int.init)
        guard let first = found.first else { return nil }
        if first >= pool.count { return fields.filter { $0.kind == .radio && $0.group == groups[first - pool.count] } }
        return [preferred(found.filter { $0 < pool.count }.map { pool[$0] })]
    }

    private static func best(_ name: String, _ pool: [Field]) -> Field? {
        let found = coreMatchFields(spoken: name, labels: pool.map(\.label)).map { pool[Int($0)] }
        return found.isEmpty ? nil : preferred(found)
    }

    /// Two fields can share a name, such as the city for billing and for delivery.
    private static func preferred(_ found: [Field]) -> Field {
        guard found.count > 1 else { return found[0] }
        return found.first { AX.bool($0.element, kAXFocusedAttribute) == true } ?? found.first { [.text, .combo].contains($0.kind) && (AX.string($0.element, kAXValueAttribute) ?? "").isEmpty } ?? found[0]
    }

    private static func place(_ number: Int, of count: Int) -> Int? {
        let index = number < 0 ? count + number : number - 1
        return (0..<count).contains(index) ? index : nil
    }

    private static func pick(_ name: String, from choices: [Choice]) -> Choice? {
        if name.hasPrefix("#"), let number = Int(name.dropFirst()) { return place(number, of: choices.count).map { choices[$0] } }
        let found = coreMatchOption(spoken: name, options: choices.map(\.label))
        return found.count == 1 ? choices[Int(found[0])] : nil
    }

    // MARK: - Doing

    /// The assistant's step: a field by name, or by the control it saw, and what belongs in it.
    static func fill(_ name: String, _ element: AXUIElement?, with value: String) async -> ControllerResult {
        let wish: Wish = switch value.lowercased() {
        case "": .clear
        case "on", "yes", "ticked", "checked", "selected", "true": .tick
        case "off", "no", "unticked", "unchecked", "false": .untick
        default: .set
        }
        guard let element, let app = await FrontApp.shared.activateTarget() else { return await perform(DesktopCommand(op: .fillForm, target: value, place: name, value: wish.rawValue)) }
        guard let field = await read(app).first(where: { CFEqual($0.element, element) }) else { return failed("That is not a field to fill in. Use @click.") }
        return await fill(field, with: value, wish, app, UserActivity())
    }

    static func perform(_ command: DesktopCommand) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard LiveControl.shared.isActive else { return failed("Live control is off. Say “turn on Live control”, or turn it on in Settings.") }
        guard let app = await FrontApp.shared.activateTarget(), !DesktopController.isTerminal(app) else { return failed("Open the form first.") }
        let activity = UserActivity(), wish = Wish(rawValue: command.value) ?? .set
        if wish == .code { return await enter(code: command.target, app, activity) }
        if wish == .option {
            let open = await openChoices(app)
            if let choice = pick(command.target, from: open) {
                guard await point(at: choice.frame, activity) else { return stopped }
                return await press(choice, app) ? done("Chose ‘\(choice.label.prefix(60))’.") : failed("The list didn’t take ‘\(choice.label.prefix(60))’.")
            }
        }
        var found = find(command, in: await read(app, fresh: false))
        if found == nil { found = find(command, in: await read(app)) }
        let name = command.place.isEmpty ? command.target : command.place
        guard var field = found?.first else { return failed("I can’t find ‘\(name.prefix(60))’ in this form.") }
        var value = command.target
        if field.kind == .radio, wish == .set {
            guard let radio = best(value, found!) else { return failed("‘\(field.group.prefix(60))’ has no ‘\(value.prefix(60))’. It offers \(list(found!.map(\.label))).") }
            (field, value) = (radio, "")
        }
        return await fill(field, with: value, wish, app, activity)
    }

    /// One field, one value. The assistant's own step comes here too.
    static func fill(_ field: Field, with value: String, _ wish: Wish, _ app: NSRunningApplication, _ activity: UserActivity) async -> ControllerResult {
        guard !isSecret(field.label) else { return failed("Please enter passwords and card numbers yourself.") }
        AXUIElementPerformAction(field.element, "AXScrollToVisible" as CFString)
        guard await point(at: AX.frame(field.element) ?? field.frame, activity), !activity.happened, !Task.isCancelled, FrontApp.shared.hasKeys(app) else { return stopped }
        defer { JarvisCursor.shared.fade() }
        let name = "‘\(field.label.prefix(50))’"
        switch field.kind {
        case .toggle, .radio:
            let wanted = wish != .untick && !(wish == .set && value.range(of: #"(?i)^(no|off|false|untick(ed)?|uncheck(ed)?)$"#, options: .regularExpression) != nil)
            func state() -> Bool { (AX.value(field.element, kAXValueAttribute) as? Int ?? 0) != 0 }
            if state() == wanted { return done("\(name) is already \(wanted ? "on" : "off").") }
            let before = UndoJournal.switchState(field.element)
            AXUIElementPerformAction(field.element, kAXPressAction as CFString)
            guard await wait(1.2, { state() == wanted }) else { return failed("\(name) didn’t change.") }
            UndoJournal.shared.pressed(field.element, label: field.label, before: before)
            return done(field.kind == .radio ? "Chose \(name)." : "\(name) is \(wanted ? "on" : "off").")
        case .slider:
            guard let goal = amount(value, field.element) else { return failed("Say a number for \(name).") }
            let old = AX.value(field.element, kAXValueAttribute) as? Double
            guard await slide(field.element, to: goal, activity) else { return failed("\(name) didn’t reach \(value).") }
            if let old { UndoJournal.shared.record("changing \(name)") { await slide(field.element, to: old, UserActivity()) } }
            return done("\(name) is \(value).")
        case .date:
            guard let date = coreSpokenDate(text: value) else { return failed("Say the day, month and year for \(name).") }
            for (word, digits, number) in [("day", String(format: "%02d", date.day), Int(date.day)), ("month", String(format: "%02d", date.month), Int(date.month)), ("year", String(date.year), Int(date.year))] {
                guard let part = field.parts.first(where: { ScreenReader.name($0).lowercased().contains(word) }), await focus(part, app, activity), await keys(digits),
                      await wait(1, { AX.value(part, kAXValueAttribute) as? Int == number }) else { return failed("\(name) didn’t take the \(word).") }
            }
            return done("\(name) is \(value).")
        case .datePart: return failed("Say the whole date.")
        case .choice, .combo:
            let old = shown(field.element)
            let result = await choose(value, in: field, app, activity)
            if result.success, !old.isEmpty { UndoJournal.shared.record("choosing in \(name)") { await choose(old, in: field, app, UserActivity()).success } }
            return result
        case .text:
            let old = AX.string(field.element, kAXValueAttribute) ?? "", words = wish == .clear ? "" : tidy(value, for: field)
            guard await write(words, into: field, app, activity) else { return activity.happened ? stopped : failed("\(name) didn’t take the text.") }
            UndoJournal.shared.record("filling in \(name)") { await write(old, into: field, app, UserActivity()) }
            return done(words.isEmpty ? "Cleared \(name)." : "Filled in \(name).")
        }
    }

    // MARK: - Lists

    private static func choose(_ value: String, in field: Field, _ app: NSRunningApplication, _ activity: UserActivity) async -> ControllerResult {
        let name = "‘\(field.label.prefix(50))’"
        if same(shown(field.element), value) { return done("\(name) is already \(value).") }
        var typed = false
        if field.kind == .combo {
            _ = await focus(field.element, app, activity)
            typed = await write(value, into: field, app, activity)
        }
        guard !activity.happened, !Task.isCancelled else { return stopped }
        if !typed { AXUIElementPerformAction(field.element, kAXPressAction as CFString) }
        var choices: [Choice] = [], choice: Choice?, seen = 0, since = ContinuousClock.now, again = false
        let began = since
        let deadline = ContinuousClock.now + .milliseconds(2600)
        // A search field fills its list a moment after the typing.
        while choice == nil, ContinuousClock.now < deadline, !Task.isCancelled {
            choices = await self.choices(of: field, app)
            choice = pick(value, from: choices)
            if choice == nil {
                // A list that is just opening shows only what was chosen before.
                if choices.count != seen { (seen, since) = (choices.count, .now) }
                if !choices.isEmpty, since.duration(to: .now) > .milliseconds(typed ? 900 : 400) { break }
                // A page that is still busy may miss the first press.
                if !typed, !again, choices.isEmpty, began.duration(to: .now) > .milliseconds(800), !activity.happened {
                    again = true
                    _ = await focus(field.element, app, activity)
                    AXUIElementPerformAction(field.element, kAXPressAction as CFString)
                }
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
        // Such a field finds "Riverbank Engineering College" by "Riverbank", not by "the Riverbank school".
        if choice == nil, typed, choices.isEmpty {
            for word in searchWords(value) where choices.isEmpty {
                guard !activity.happened, !Task.isCancelled, await write(word, into: field, app, activity) else { break }
                let end = ContinuousClock.now + .milliseconds(900)
                while choices.isEmpty, ContinuousClock.now < end, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(60))
                    choices = await self.choices(of: field, app)
                }
                choice = pick(value, from: choices)
            }
            if choice == nil, !activity.happened, !Task.isCancelled {
                _ = await write(value, into: field, app, activity)
                if !choices.isEmpty { return failed("Typed ‘\(value.prefix(50))’, but \(name) has no such choice. It offers \(list(choices.map(\.label))).") }
            }
        }
        guard !activity.happened, !Task.isCancelled else { return stopped }
        guard let choice else {
            // A field with a list of suggestions also takes other words.
            if typed, choices.isEmpty { return done("Typed ‘\(value.prefix(50))’ in \(name). No list opened.") }
            if !typed, !choices.isEmpty { await dismiss(field, choices, app) }
            return failed(choices.isEmpty ? "The list of \(name) didn’t open." : "\(name) has no ‘\(value.prefix(50))’. It offers \(list(choices.map(\.label))).")
        }
        AXUIElementPerformAction(choice.element, "AXScrollToVisible" as CFString)
        guard await press(choice, app) else { return failed("\(name) didn’t take ‘\(choice.label.prefix(50))’.") }
        if await wait(1, { same(shown(field.element), choice.label) }) { return done("\(name) is \(choice.label.prefix(60)).") }
        return .unchecked("Chose ‘\(choice.label.prefix(60))’ in \(name).")
    }

    /// The words of a name worth searching for on their own, the longest first.
    nonisolated static func searchWords(_ value: String) -> [String] {
        let words = value.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard words.count > 1 else { return [] }
        let plain: Set<String> = ["the", "and", "for", "near", "school", "college", "university", "company", "street", "city"]
        return Array(words.filter { $0.count > 3 && !plain.contains($0.lowercased()) }.sorted { $0.count > $1.count }.prefix(3))
    }

    private static func press(_ choice: Choice, _ app: NSRunningApplication) async -> Bool {
        guard FrontApp.shared.hasKeys(app) else { return false }
        let error = AXUIElementPerformAction(choice.element, kAXPressAction as CFString)
        if error == .success || error == .cannotComplete { return true }
        guard let window = window(app), let bounds = AX.frame(window), let frame = AX.frame(choice.element) else { return false }
        return await PageScroller.click(app, at: CGPoint(x: frame.midX, y: frame.midY), in: bounds)
    }

    /// Closes a list again when it does not have the choice.
    private static func dismiss(_ field: Field, _ choices: [Choice], _ app: NSRunningApplication) async {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard FrontApp.shared.hasKeys(app), let focus = AX.element(root, kAXFocusedUIElementAttribute) else { return }
        if AX.string(focus, kAXRoleAttribute)?.hasPrefix("AXMenu") == true || AX.bool(field.element, kAXExpandedAttribute) == true { _ = await KeySender.press("escape") }
    }

    /// What a list shows as chosen now.
    private static func shown(_ element: AXUIElement) -> String {
        for key in [kAXValueAttribute, kAXTitleAttribute] { if let text = AX.string(element, key), !text.isEmpty { return text } }
        return ScreenReader.childText(AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
    }

    nonisolated static func same(_ shown: String, _ wanted: String) -> Bool {
        func bare(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        // A custom button repeats its own label: "State Kerala".
        return !bare(wanted).isEmpty && (bare(shown) == bare(wanted) || shown.lowercased().hasSuffix(" " + wanted.lowercased()))
    }

    private static func choices(of field: Field, _ app: NSRunningApplication) async -> [Choice] {
        let own = await Task.detached { lists(under: field.element, depth: 3).flatMap(options) }.value
        return own.isEmpty ? await openChoices(app, near: AX.frame(field.element)) : own
    }

    /// The choices of the list that is open now: the one with the focus, or one that a page drew itself.
    private static func openChoices(_ app: NSRunningApplication, near field: CGRect? = nil, quick: Bool = false) async -> [Choice] {
        let pid = app.processIdentifier
        return await Task.detached(priority: .userInitiated) {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.4)
            var current = AX.element(root, kAXFocusedUIElementAttribute)
            for _ in 0..<5 {
                guard let element = current else { break }
                if isList(element) { let found = options(element); if !found.isEmpty { return found } }
                current = AX.element(element, kAXParentAttribute)
            }
            guard !quick, let window = AX.element(root, kAXFocusedWindowAttribute), let bounds = AX.frame(window) else { return [] }
            var queue = [window], next = 0, found: [(frame: CGRect, items: [Choice])] = []
            let deadline = ContinuousClock.now + .milliseconds(900)
            while next < queue.count, next < 6000, ContinuousClock.now < deadline {
                let element = queue[next]
                next += 1
                AXUIElementSetMessagingTimeout(element, 0.3)
                if isList(element), let frame = AX.frame(element), frame.height > 8, bounds.intersects(frame) {
                    let items = options(element)
                    if !items.isEmpty { found.append((frame, items)) }
                    continue
                }
                queue += AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            }
            guard let field else { return found.last?.items ?? [] }
            func gap(_ frame: CGRect) -> CGFloat { max(0, frame.minY - field.maxY, field.minY - frame.maxY) + max(0, frame.minX - field.maxX, field.minX - frame.maxX) }
            return found.filter { gap($0.frame) < 60 }.min { gap($0.frame) < gap($1.frame) }?.items ?? []
        }.value
    }

    nonisolated private static func lists(under element: AXUIElement, depth: Int) -> [AXUIElement] {
        guard depth > 0 else { return [] }
        return (AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(12).flatMap { isList($0) ? [$0] : lists(under: $0, depth: depth - 1) }
    }

    /// A bulleted list on a page is only text. A list to choose from is not a "content list".
    nonisolated private static func isList(_ element: AXUIElement) -> Bool {
        let role = AX.string(element, kAXRoleAttribute)
        return role == kAXMenuRole || role == kAXListRole && !["AXContentList", "AXDefinitionList", "AXDescriptionList", "AXSectionList", "AXCollectionList"].contains(AX.string(element, kAXSubroleAttribute) ?? "")
    }

    nonisolated private static func options(_ list: AXUIElement) -> [Choice] {
        var found: [Choice] = [], stack = (AX.value(list, kAXChildrenAttribute) as? [AXUIElement] ?? []).reversed() as [AXUIElement], seen = 0
        let names = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute, kAXChildrenAttribute, kAXEnabledAttribute, kAXPositionAttribute, kAXSizeAttribute]
        while let item = stack.popLast(), seen < 1200 {
            seen += 1
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(item, names as CFArray, [], &raw) == .success, let values = raw as? [AnyObject], values.count == names.count,
                  values[4] as? Bool != false else { continue }
            let children = values[3] as? [AXUIElement] ?? []
            let own = values[0...2].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            let presses = AX.actions(item).contains(kAXPressAction)
            // A heading inside the list holds the choices below it.
            if !presses, own == nil || children.count > 1 { stack += children.reversed(); continue }
            guard let label = own ?? Optional(ScreenReader.childText(children)), !label.isEmpty else { continue }
            let frame = AX.point(values[5]).flatMap { at in AX.size(values[6]).map { CGRect(origin: at, size: $0) } } ?? .zero
            found.append(Choice(element: item, label: label, frame: frame))
        }
        return found
    }

    // MARK: - Typing

    /// "Sam at example dot com" and "nine eight seven" as the field wants them.
    static func tidy(_ value: String, for field: Field) -> String {
        let label = field.label.lowercased()
        func names(_ pattern: String) -> Bool { label.range(of: #"\b(\#(pattern))\b"#, options: .regularExpression) != nil }
        if names("e-?mail|email address") || value.range(of: #"(?i)^\S+( \S+){0,3} at \S+( \S+)? dot \w+$"#, options: .regularExpression) != nil {
            return value.lowercased().replacingOccurrences(of: #"\s+at(?: the rate(?: of)?)?\s+"#, with: "@", options: .regularExpression)
                .replacingOccurrences(of: #"\s+dot\s+"#, with: ".", options: .regularExpression).replacingOccurrences(of: #"\s+underscore\s+"#, with: "_", options: .regularExpression).filter { $0 != " " }
        }
        if AX.string(field.element, kAXRoleAttribute) == "AXIncrementor" || names("phone|mobile|telephone|contact number|day|year|age|zip|post(al)? ?code|pin ?code|quantity|qty|number of \\w+|amount|price|\\w+ number") {
            if Double(value) != nil { return value }
            let digits = coreSpokenDigits(text: value.replacingOccurrences(of: #"(?i)^\+|\b(rupees?|dollars?|percent|euros?)\b|[$₹€%()]"#, with: "", options: .regularExpression))
            if !digits.isEmpty { return (value.hasPrefix("+") ? "+" : "") + digits }
        }
        if let date = coreSpokenDate(text: value), names("date|birthday|dob|birth") || label.contains("yyyy") {
            let hint = (AX.string(field.element, "AXPlaceholderValue") ?? "").lowercased()
            let (day, month) = (String(format: "%02d", date.day), String(format: "%02d", date.month))
            if hint.hasPrefix("mm") { return "\(month)/\(day)/\(date.year)" }
            if hint.hasPrefix("yyyy") { return "\(date.year)-\(month)-\(day)" }
            if hint.hasPrefix("dd") { return "\(day)\(hint.contains("-") ? "-" : hint.contains(".") ? "." : "/")\(month)\(hint.contains("-") ? "-" : hint.contains(".") ? "." : "/")\(date.year)" }
        }
        return value
    }

    /// Replaces what is in the field and checks that it arrived.
    private static func write(_ text: String, into field: Field, _ app: NSRunningApplication, _ activity: UserActivity) async -> Bool {
        func arrived() -> Bool { (AX.string(field.element, kAXValueAttribute) ?? AX.value(field.element, kAXValueAttribute).map { "\($0)" } ?? "") == text }
        guard await focus(field.element, app, activity) else { return false }
        if arrived() { return true }
        // Pages hear about a value that is set this way. Apps often do not.
        if field.isWeb, AXUIElementSetAttributeValue(field.element, kAXValueAttribute as CFString, text as CFString) == .success, await wait(0.35, arrived) { return true }
        guard field.kind == .text || AX.string(field.element, kAXSelectedTextAttribute) != nil, await focus(field.element, app, activity), await KeySender.press("cmd+a") else { return false }
        if text.isEmpty { _ = await KeySender.press("delete") } else {
            var rest = Substring(text)
            while !rest.isEmpty {
                guard !activity.happened, !Task.isCancelled, FrontApp.shared.hasKeys(app), KeySender.write(String(rest.prefix(12))) else { return false }
                rest = rest.dropFirst(12)
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        // Some fields add spaces or a country code of their own.
        return await wait(1) { arrived() || !text.isEmpty && (AX.string(field.element, kAXValueAttribute) ?? "").filter { $0.isLetter || $0.isNumber }.contains(text.filter { $0.isLetter || $0.isNumber }) }
    }

    // MARK: - Codes

    /// Boxes for one digit each, side by side.
    nonisolated static func boxes(_ fields: [Field]) -> [Field] {
        let small = fields.filter { $0.kind == .text && $0.frame.width < 90 && $0.frame.width > 8 }.sorted { ($0.frame.midY, $0.frame.minX) < ($1.frame.midY, $1.frame.minX) }
        var row: [Field] = []
        for field in small {
            if let last = row.last, abs(last.frame.midY - field.frame.midY) < 6, abs(last.frame.width - field.frame.width) < 4, field.frame.minX - last.frame.maxX < 60 { row.append(field) }
            else if row.count >= 4 { break } else { row = [field] }
        }
        return (4...8).contains(row.count) ? row : []
    }

    private static func enter(code: String, _ app: NSRunningApplication, _ first: UserActivity) async -> ControllerResult {
        var activity = first
        let fields = await read(app), boxes = boxes(fields)
        let single = boxes.isEmpty ? best("verification code", fields.filter { $0.kind == .text }) : nil
        guard let target = boxes.first ?? single else { return failed("I can’t find a box for the code.") }
        guard boxes.isEmpty || boxes.count == code.count else { return failed("I heard \(code.count) digits, and this page asks for \(boxes.count).") }
        // Many pages sign in at the last digit, and digits are easily misheard.
        guard await ActionConfirmation.shared.ask("Enter the code \(code)?", detail: "In \(app.localizedName ?? "this app"). The page may go on by itself.", action: "Enter") else { return failed("Didn’t enter the code.") }
        activity = UserActivity()
        guard await point(at: target.frame, activity), await focus(target.element, app, activity) else { return stopped }
        defer { JarvisCursor.shared.fade() }
        if boxes.isEmpty { return await write(code, into: target, app, activity) ? done("Entered the code.") : failed("The field didn’t take the code.") }
        for (box, digit) in zip(boxes, code) {
            // The page moves on by itself, or Jarvis does.
            guard await focus(box.element, app, activity), KeySender.write(String(digit)) else { return stopped }
            _ = await wait(0.4) { AX.string(box.element, kAXValueAttribute) == String(digit) }
        }
        let typed = boxes.compactMap { AX.string($0.element, kAXValueAttribute) }.joined()
        // The boxes may be gone, because the page accepted the code.
        return typed == code || AX.string(target.element, kAXRoleAttribute) == nil ? done("Entered the code.") : .unchecked("Entered the code, but I couldn’t check it.")
    }

    // MARK: - Numbers

    private static func amount(_ value: String, _ slider: AXUIElement) -> Double? {
        let low = AX.value(slider, kAXMinValueAttribute) as? Double ?? 0, high = AX.value(slider, kAXMaxValueAttribute) as? Double ?? 100
        if value.range(of: #"(?i)\b(max|maximum|full|highest)\b"#, options: .regularExpression) != nil { return high }
        if value.range(of: #"(?i)\b(min|minimum|lowest)\b"#, options: .regularExpression) != nil { return low }
        let bare = value.replacingOccurrences(of: #"(?i)[%$₹€]|\b(percent|rupees?|dollars?)\b"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        guard let number = Double(bare) ?? Double(coreSpokenDigits(text: bare)), number >= low, number <= high else { return nil }
        return number
    }

    /// Pages ignore a value that is set, so the slider is moved step by step.
    private static func slide(_ slider: AXUIElement, to goal: Double, _ activity: UserActivity) async -> Bool {
        func now() -> Double? { AX.value(slider, kAXValueAttribute) as? Double }
        guard let start = now() else { return false }
        if abs(start - goal) < 0.0001 { return true }
        if AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, goal as CFNumber) == .success, await wait(0.12, { now().map { abs($0 - goal) < 0.0001 } ?? false }) { return true }
        var at = now() ?? start
        for _ in 0..<500 {
            guard !activity.happened, !Task.isCancelled else { return false }
            AXUIElementPerformAction(slider, (goal > at ? kAXIncrementAction : kAXDecrementAction) as CFString)
            var next = at
            for _ in 0..<25 { next = now() ?? at; if next != at { break }; try? await Task.sleep(for: .milliseconds(4)) }
            if next == at { return false }
            // The nearest step is as close as this slider gets.
            if abs(next - goal) < 0.0001 || (next > goal) != (at > goal) { return abs(next - goal) <= abs(next - at) }
            at = next
        }
        return false
    }

    // MARK: - Reading

    private static let kinds: [String: Kind] = ["AXTextField": .text, "AXTextArea": .text, "AXSearchField": .text, "AXIncrementor": .text, "AXComboBox": .combo, "AXPopUpButton": .choice, "AXMenuButton": .choice,
                                                "AXCheckBox": .toggle, "AXSwitch": .toggle, "AXRadioButton": .radio, "AXSlider": .slider, "AXDateField": .date, "AXDateTimeArea": .date]

    /// The form's fields in the order of the page, with the names people see beside them.
    static func read(_ app: NSRunningApplication, fresh: Bool = true) async -> [Field] {
        let pid = app.processIdentifier, title = window(app).flatMap { AX.string($0, kAXTitleAttribute) } ?? ""
        if !fresh, let last, last.pid == pid, last.at.duration(to: .now) < .seconds(4), last.fields.first.map({ AX.string($0.element, kAXRoleAttribute) != nil }) ?? false { return last.fields }
        let woken = AX.wake(pid)
        var fields = await scan(pid)
        for _ in 0..<(woken ? 6 : 0) where fields.isEmpty { try? await Task.sleep(for: .milliseconds(300)); fields = await scan(pid) }
        last = (pid, title, .now, fields)
        return fields
    }

    private static func scan(_ pid: pid_t) async -> [Field] {
        let kinds = kinds
        return await Task.detached(priority: .userInitiated) {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.4)
            guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute) else { return [Field]() }
            let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXValueAttribute, kAXChildrenAttribute,
                         kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, "AXProtectedContent", kAXTitleUIElementAttribute, "AXDOMIdentifier"]
            var stack = [(item: window, group: "", inPage: false)], seen = 0, texts: [(String, CGRect)] = [], found: [(field: Field, hint: String)] = []
            let deadline = ContinuousClock.now + .milliseconds(1500)
            while let (item, group, inPage) = stack.popLast(), seen < 6000, ContinuousClock.now < deadline {
                seen += 1
                AXUIElementSetMessagingTimeout(item, 0.3)
                var raw: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(item, names as CFArray, [], &raw) == .success, let all = raw as? [AnyObject], all.count == names.count, let role = all[0] as? String else { continue }
                func text(_ index: Int) -> String { (all[index] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
                let children = all[6] as? [AXUIElement] ?? [], name = text(2).isEmpty ? text(3) : text(2)
                let frame = AX.point(all[7]).flatMap { at in AX.size(all[8]).map { CGRect(origin: at, size: $0) } } ?? .zero
                if role == "AXStaticText" { let words = text(5).isEmpty ? name : text(5); if !words.isEmpty, words.count < 80 { texts.append((words, frame)) }; continue }
                if ScreenReader.protected(role, subrole: all[1] as? String, content: all[10] as? Bool) { continue }
                guard let kind = kinds[role], role != "AXMenuButton" || inPage else {
                    let title = role == "AXRadioGroup" || role == "AXGroup" ? name : ""
                    stack += children.reversed().map { ($0, title.isEmpty ? group : title, inPage || role == "AXWebArea") }
                    continue
                }
                guard all[9] as? Bool != false else { continue }
                var label = name
                if label.isEmpty, CFGetTypeID(all[11]) == AXUIElementGetTypeID() { label = ScreenReader.name(all[11] as! AXUIElement) }
                if kind == .choice || kind == .toggle || kind == .radio, label.isEmpty { label = kind == .choice ? "" : ScreenReader.childText(children) }
                // The three parts of a date are inside it.
                var parts: [AXUIElement] = []
                if kind == .date { var inner = children; while let next = inner.popLast(), parts.count < 6 { if AX.string(next, kAXRoleAttribute) == "AXIncrementor" { parts.append(next) } else { inner += AX.value(next, kAXChildrenAttribute) as? [AXUIElement] ?? [] } } }
                let isWeb = inPage && !(all[12] is AXError) && CFGetTypeID(all[12]) != AXValueGetTypeID()
                found.append((Field(element: item, kind: kind, label: label, group: group, frame: frame, parts: parts, isWeb: isWeb), text(4)))
            }
            return found.map { item in
                guard item.field.label.isEmpty else { return item.field }
                let near = beside(item.field.frame, item.field.kind, texts)
                return Field(element: item.field.element, kind: item.field.kind, label: near.isEmpty ? item.hint : near, group: item.field.group, frame: item.field.frame, parts: item.field.parts, isWeb: item.field.isWeb)
            }
        }.value
    }

    /// The words that stand above or beside a field whose page does not name it.
    nonisolated static func beside(_ field: CGRect, _ kind: Kind, _ texts: [(String, CGRect)]) -> String {
        let rated = texts.compactMap { words, box -> (String, CGFloat)? in
            let level = abs(box.midY - field.midY) < 14
            if kind == .toggle || kind == .radio { let gap = box.minX - field.maxX; return level && gap > -4 && gap < 30 ? (words, gap) : nil }
            let above = field.minY - box.maxY, left = field.minX - box.maxX
            if above > -4, above < 26, abs(box.minX - field.minX) < 24 { return (words, above) }
            return level && left > -4 && left < 160 ? (words, left + 10) : nil
        }
        return rated.min { $0.1 < $1.1 }?.0 ?? ""
    }

    // MARK: - Small things

    /// A postal "PIN code" is no secret.
    nonisolated static func isSecret(_ label: String) -> Bool {
        label.range(of: #"(?i)\b(password|passcode|passphrase|cvv|cvc|(card|account) (number|no)|security code|pin(?! ?code)|secret|api key)\b"#, options: .regularExpression) != nil
    }

    private static func window(_ app: NSRunningApplication) -> AXUIElement? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.4)
        return AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)
    }

    private static func point(at frame: CGRect, _ activity: UserActivity) async -> Bool {
        guard frame.height > 2 else { return !activity.happened }
        guard await JarvisCursor.shared.glide(to: CGPoint(x: frame.midX, y: frame.midY), activity: activity) else { return false }
        JarvisCursor.shared.press()
        return true
    }

    /// Date fields count key presses, so every digit is one.
    private static func keys(_ digits: String) async -> Bool {
        for digit in digits {
            guard KeySender.write(String(digit)) else { return false }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return true
    }

    private static func focus(_ element: AXUIElement, _ app: NSRunningApplication, _ activity: UserActivity) async -> Bool {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        func isThere() -> Bool { AX.element(root, kAXFocusedUIElementAttribute).map { CFEqual($0, element) || ScreenReader.isSame($0, as: element) } ?? false }
        guard !activity.happened, !Task.isCancelled else { return false }
        if !isThere() { AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) }
        return await wait(0.8, isThere) && FrontApp.shared.hasKeys(app) && !activity.happened
    }

    private static func wait(_ seconds: Double, _ check: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !check() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    private static func list(_ names: [String]) -> String { names.prefix(4).map { String($0.prefix(30)) }.joined(separator: ", ") + (names.count > 4 ? " and \(names.count - 4) more" : "") }
    private static var stopped: ControllerResult { failed("Stopped, because you took over.") }
    private static func failed(_ message: String) -> ControllerResult { ControllerResult(message: message, success: false) }
    private static func done(_ message: String) -> ControllerResult { ControllerResult(message: message, success: true, verification: .verified) }
}
