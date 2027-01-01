import Foundation

/// Direct Mac actions. Raw values are the identifiers Rust produces.
enum DesktopOp: String, CaseIterable {
    case watchStart = "watch.start", watchList = "watch.list", watchStop = "watch.stop"
    case routineRecord = "routine.record", routineStop = "routine.stop", routineSave = "routine.save"
    case noteAdd = "notes.add", noteList = "notes.list", noteForget = "notes.forget"
    case showDesktop = "system.show_desktop", missionControl = "system.mission_control", lock = "system.lock"
    case sleep = "system.sleep", displaySleep = "system.display_sleep"
    case darkOn = "system.dark_on", darkOff = "system.dark_off", darkToggle = "system.dark_toggle"
    case wifiOn = "system.wifi_on", wifiOff = "system.wifi_off"
    case bluetoothOn = "system.bluetooth_on", bluetoothOff = "system.bluetooth_off", focus = "system.focus"
    case emptyTrash = "system.empty_trash", restart = "system.restart", shutdown = "system.shutdown"
    case logout = "system.logout", eject = "system.eject"
    case screenshot = "screenshot.full", screenshotWindow = "screenshot.window"
    case screenshotSelection = "screenshot.selection", screenRecording = "screenshot.record"
    case quitAll = "app.quit_all", forceQuit = "app.force_quit", hide = "app.hide", hideOthers = "app.hide_others"
    case runningApps = "info.apps", tabList = "info.tabs", storage = "info.storage", memory = "info.memory", ipAddress = "info.ip", calculate = "info.calculate"
    case dragWindow = "window.drag", dragItem = "ui.drag"
    case openLink = "link.open", markControls = "mark.controls"
    case closeNamedTab = "tab.close_named", closeOtherTabs = "tab.close_others", closePanel = "ui.close"
    case markNumber = "mark.number", markOutline = "mark.outline", openEntry = "entry.open", startTyping = "type.start"
    case topLeft = "window.top_left", topRight = "window.top_right", bottomLeft = "window.bottom_left", bottomRight = "window.bottom_right"
    case newTab = "tab.new", closeTab = "tab.close", reopenTab = "tab.reopen", nextTab = "tab.next", previousTab = "tab.previous"
    case newWindow = "window.new", nextWindow = "window.next", closeWindow = "window.close", restoreWindow = "window.restore"
    case minimize = "window.minimize", maximize = "window.maximize", center = "window.center", nextDisplay = "window.next_display"
    case fullscreen = "window.fullscreen", exitFullscreen = "window.exit_fullscreen"
    case left = "window.left", right = "window.right", top = "window.top", bottom = "window.bottom"
    case back = "nav.back", forward = "nav.forward", reload = "nav.reload"
    case scrollUp = "scroll.up", scrollDown = "scroll.down", scrollLeft = "scroll.left", scrollRight = "scroll.right"
    case scrollAgain = "scroll.again", scrollStart = "scroll.start", scrollStop = "scroll.stop"
    case mediaSeek = "media.seek", mediaJump = "media.jump", mediaSpeed = "media.speed", mediaPlay = "media.play", mediaPause = "media.pause"
    case mediaMute = "media.mute", mediaUnmute = "media.unmute", mediaRestart = "media.restart", skipAd = "media.skip_ad"
    case mediaNext = "media.next", mediaPrevious = "media.previous", mediaFullscreen = "media.fullscreen", captions = "media.captions"
    case threadOpen = "thread.open", threadNew = "thread.new", threadNext = "thread.next", threadPrevious = "thread.previous", threadList = "thread.list"
    case threadSearch = "thread.search", threadWrite = "thread.write", threadStop = "thread.stop", threadSettle = "thread.settle"
    case threadSnooze = "thread.snooze", threadPin = "thread.pin", t3Key = "t3.key"
    case agentOpen = "t3.agent", agentList = "t3.agents", agentStop = "t3.agent_stop", t3Press = "t3.press", t3Copy = "t3.copy", t3Find = "t3.find", t3Git = "t3.git"
    case openChat = "chat.open", searchChats = "chat.search", playMessage = "chat.play", pauseMessage = "chat.pause"
    case scrollTop = "scroll.top", scrollBottom = "scroll.bottom", pageDown = "scroll.page_down", pageUp = "scroll.page_up"
    case copy = "edit.copy", cut = "edit.cut", paste = "edit.paste", undo = "edit.undo", redo = "edit.redo"
    case selectAll = "edit.select_all", save = "edit.save", printPage = "edit.print"
    case zoomIn = "view.zoom_in", zoomOut = "view.zoom_out", zoomReset = "view.zoom_reset"
    case panelAccept = "panel.accept", panelCancel = "panel.cancel", panelFolder = "panel.folder"
    case selectItems = "list.select", openItems = "list.open", spotlight = "system.spotlight"
    case fillForm = "form.fill"
    case typeText = "type.text", pressKey = "key.press"
    case click = "ui.click", clickPointer = "ui.click_pointer", point = "ui.point", moveCursor = "cursor.move"
    case setTimer = "timer.set", cancelTimer = "timer.cancel"
    case createFile = "file.create", createFolder = "folder.create", rename = "file.rename"
    case controlOn = "control.on", controlOff = "control.off", useAgent = "agent.use", clearMarks = "mark.clear", newConversation = "agent.reset"
    case assistantOn = "agent.on", assistantOff = "agent.off", assistantPause = "agent.pause"

    /// Handled by T3 Code's own controls.
    var isThread: Bool { rawValue.hasPrefix("thread.") || rawValue.hasPrefix("t3.") }

    /// The keys apps already use for this action.
    var shortcut: String? {
        switch self {
        case .newTab: "cmd+t"
        case .closeTab: "cmd+w"
        case .reopenTab: "cmd+shift+t"
        case .nextTab: "ctrl+tab"
        case .previousTab: "ctrl+shift+tab"
        case .newWindow: "cmd+n"
        case .nextWindow: "cmd+`"
        case .back: "cmd+["
        case .forward: "cmd+]"
        case .reload: "cmd+r"
        case .scrollTop: "cmd+up"
        case .scrollBottom: "cmd+down"
        case .pageUp: "pageup"
        case .pageDown: "pagedown"
        case .copy: "cmd+c"
        case .cut: "cmd+x"
        case .paste: "cmd+v"
        case .undo: "cmd+z"
        case .redo: "cmd+shift+z"
        case .selectAll: "cmd+a"
        case .save: "cmd+s"
        case .printPage: "cmd+p"
        case .zoomIn: "cmd+="
        case .zoomOut: "cmd+-"
        case .zoomReset: "cmd+0"
        default: nil
        }
    }

    var title: String {
        switch self {
        case .watchStart: "Start watching"
        case .watchList: "List watches"
        case .watchStop: "Stop watching"
        case .routineRecord: "Record commands"
        case .routineStop: "Stop recording"
        case .routineSave: "Save routine"
        case .noteAdd: "Save app note"
        case .noteList: "List app notes"
        case .noteForget: "Forget app notes"
        case .showDesktop: "Show the desktop"
        case .missionControl: "Open Mission Control"
        case .lock: "Lock the screen"
        case .sleep: "Put the Mac to sleep"
        case .displaySleep: "Turn off the display"
        case .darkOn: "Turn on dark mode"
        case .darkOff: "Turn off dark mode"
        case .darkToggle: "Switch light or dark mode"
        case .wifiOn: "Turn on Wi-Fi"
        case .wifiOff: "Turn off Wi-Fi"
        case .bluetoothOn: "Turn on Bluetooth"
        case .bluetoothOff: "Turn off Bluetooth"
        case .focus: "Open Focus settings"
        case .emptyTrash: "Empty the Trash"
        case .restart: "Restart the Mac"
        case .shutdown: "Shut down the Mac"
        case .logout: "Log out"
        case .eject: "Eject external drives"
        case .screenshot: "Take a screenshot"
        case .screenshotWindow: "Take a screenshot of the window"
        case .screenshotSelection: "Take a screenshot of an area"
        case .screenRecording: "Open screen recording"
        case .quitAll: "Quit all apps"
        case .forceQuit: "Force quit"
        case .hide: "Hide"
        case .hideOthers: "Hide other apps"
        case .runningApps: "List open apps"
        case .tabList: "List the tabs"
        case .closeNamedTab: "Close the tab"
        case .closeOtherTabs: "Close the other tabs"
        case .closePanel: "Close the panel"
        case .markNumber: "Number the"
        case .markOutline: "Outline the"
        case .openEntry: "Open the"
        case .openLink: "Open the link"
        case .dragWindow: "Drag the window"
        case .dragItem: "Drag"
        case .markControls: "Show numbers"
        case .startTyping: "Type what you say"
        case .topLeft: "Move to the top left"
        case .topRight: "Move to the top right"
        case .bottomLeft: "Move to the bottom left"
        case .bottomRight: "Move to the bottom right"
        case .assistantPause: "Pause listening"
        case .storage: "Check storage"
        case .memory: "Check memory"
        case .ipAddress: "Find the IP address"
        case .calculate: "Calculate"
        case .newTab: "Open a new tab"
        case .closeTab: "Close the tab"
        case .reopenTab: "Reopen the last tab"
        case .nextTab: "Go to the next tab"
        case .previousTab: "Go to the previous tab"
        case .newWindow: "Open a new window"
        case .nextWindow: "Go to the next window"
        case .closeWindow: "Close the window"
        case .restoreWindow: "Bring back the window"
        case .minimize: "Minimize"
        case .maximize: "Fill the screen"
        case .center: "Center the window"
        case .nextDisplay: "Move to the other display"
        case .fullscreen: "Enter full screen"
        case .exitFullscreen: "Leave full screen"
        case .left: "Move to the left half"
        case .right: "Move to the right half"
        case .top: "Move to the top half"
        case .bottom: "Move to the bottom half"
        case .back: "Go back"
        case .forward: "Go forward"
        case .reload: "Reload"
        case .scrollUp: "Scroll up"
        case .scrollDown: "Scroll down"
        case .scrollLeft: "Scroll left"
        case .scrollRight: "Scroll right"
        case .scrollAgain: "Scroll more"
        case .scrollStart: "Keep scrolling"
        case .scrollStop: "Stop scrolling"
        case .mediaSeek: "Skip in the video"
        case .mediaJump: "Go to a place in the video"
        case .mediaSpeed: "Change the playback speed"
        case .mediaPlay: "Play the video"
        case .mediaPause: "Pause the video"
        case .mediaMute: "Mute the video"
        case .mediaUnmute: "Unmute the video"
        case .mediaRestart: "Restart the video"
        case .skipAd: "Skip the ad"
        case .mediaNext: "Next video"
        case .mediaPrevious: "Previous video"
        case .mediaFullscreen: "Make the video full screen"
        case .captions: "Switch captions"
        case .threadOpen: "Open the thread"
        case .threadNew: "Start a new thread"
        case .threadNext: "Go to the next thread"
        case .threadPrevious: "Go to the previous thread"
        case .threadList: "List the threads"
        case .threadSearch: "Search threads for"
        case .threadWrite: "Write to the thread"
        case .threadStop: "Stop the thread"
        case .threadSettle: "Settle the thread"
        case .threadSnooze: "Snooze the thread"
        case .threadPin: "Pin the thread"
        case .t3Key: "Use T3 Code"
        case .agentOpen: "Open the sub-agent"
        case .agentList: "List the sub-agents"
        case .agentStop: "Stop the sub-agent"
        case .t3Press: "Press"
        case .t3Copy: "Copy the last answer"
        case .t3Find: "Find in the thread"
        case .t3Git: "Use Git in T3 Code"
        case .openChat: "Open the chat with"
        case .searchChats: "Search chats for"
        case .playMessage: "Play the voice message"
        case .pauseMessage: "Pause the voice message"
        case .scrollTop: "Scroll to the top"
        case .scrollBottom: "Scroll to the bottom"
        case .pageDown: "Page down"
        case .pageUp: "Page up"
        case .copy: "Copy"
        case .cut: "Cut"
        case .paste: "Paste"
        case .undo: "Undo"
        case .redo: "Redo"
        case .selectAll: "Select all"
        case .save: "Save"
        case .printPage: "Print"
        case .zoomIn: "Zoom in"
        case .zoomOut: "Zoom out"
        case .zoomReset: "Reset zoom"
        case .selectItems: "Select"
        case .openItems: "Open"
        case .spotlight: "Open Spotlight"
        case .fillForm: "Fill in"
        case .typeText: "Type"
        case .pressKey: "Press"
        case .click: "Click"
        case .clickPointer: "Click what you’re pointing at"
        case .point: "Point to"
        case .moveCursor: "Move the cursor"
        case .panelAccept: "Press Open in the file window"
        case .panelCancel: "Close the file window"
        case .panelFolder: "Show the folder"
        case .setTimer: "Set a timer"
        case .cancelTimer: "Cancel the timer"
        case .createFile: "Create file"
        case .createFolder: "Create folder"
        case .rename: "Rename the selected file to"
        case .controlOn: "Turn on Live control"
        case .controlOff: "Turn off Live control"
        case .useAgent: "Use"
        case .clearMarks: "Clear the marks"
        case .newConversation: "Start a new conversation"
        case .assistantOn: "Turn on assistant mode"
        case .assistantOff: "Turn off assistant mode"
        }
    }
}

struct DesktopCommand: Equatable, CustomStringConvertible {
    let op: DesktopOp
    var target = ""
    var place = ""
    var value = 0

    var description: String {
        if op == .mediaJump { return target == "share" ? "Go to \(value / 10)% of the video" : "Go to \(PageMediaCommand.clock(value)) in the video" }
        if op == .mediaSeek { return "\(value < 0 ? "Go back" : "Skip") \(abs(value)) seconds" }
        if [.selectItems, .openItems].contains(op) {
            let items = target.split(separator: "|").map { item in
                let parts = item.split(separator: "@", maxSplits: 1).map(String.init), name = parts.first ?? ""
                return (name == "only" ? "the \(place.isEmpty ? "file" : place)" : name.hasPrefix("#") ? "\(place.isEmpty ? "file" : place) \(name.dropFirst())" : name) + (parts.count > 1 ? " under \(parts[1])" : "")
            }
            return "\(op == .openItems ? "Open" : value == 2 ? "Unselect" : "Select") \(items.joined(separator: ", "))"
        }
        if op == .moveCursor { return value > 0 ? "Move the cursor \(target)" : "Move the cursor to the \(target)\(place == "window" ? " of the window" : "")" }
        if op == .t3Git {
            return switch target {
            case "menu": "Open the menu beside the commit button"
            case "commit": "Open the commit window"
            case "fill": "Put your message in the commit window"
            case "send": "Commit with your message"
            case "send_push": "Commit with your message and push"
            case "commit_push": "Commit and push"
            default: "Push"
            }
        }
        if op == .playMessage { return target == "#me" ? "Play the voice message you sent" : target.isEmpty ? op.title : "\(op.title) from ‘\(target)’" }
        if op == .pauseMessage { return target.isEmpty ? op.title : "Continue the voice message" }
        if op.isThread {
            let name = target.hasPrefix("#") ? "that is \(target.dropFirst() == "running" ? "running" : "waiting")" : target.isEmpty || op == .t3Key ? "" : "‘\(target)’"
            return [op.title, name, value > 0 && op == .threadOpen ? "number \(value)" : "", place.isEmpty ? "" : "in ‘\(place)’"].filter { !$0.isEmpty }.joined(separator: " ")
        }
        if op == .fillForm {
            return switch value {
            case 1: "Tick ‘\(place)’"
            case 2: "Untick ‘\(place)’"
            case 3: "Choose \(target.hasPrefix("#") ? "option \(target.dropFirst())" : "‘\(target)’")"
            case 4: "Clear ‘\(place)’"
            case 5: "Enter a code"
            default: "Set ‘\(place)’ to ‘\(target)’"
            }
        }
        if op == .openLink { return "Open \(target.isEmpty || target == "this" ? "the link" : "the link ‘\(target)’")\(place.isEmpty ? "" : " in \(place)")" }
        if op == .openEntry, target.isEmpty { return "Click number \(value)" }
        if op == .openEntry { return "Open \(target) \(value < 0 ? "at the end" : "\(value)")" }
        if [.markNumber, .markOutline].contains(op) { return "\(op.title) \(target.isEmpty ? "things on the page" : target)" }
        if op == .spotlight, !target.isEmpty { return "Search Spotlight for ‘\(target)’" }
        if op == .searchChats, place == "Spotify" { return "Search Spotify for ‘\(target)’" }
        return target.isEmpty ? op.title : "\(op.title) ‘\(target)’"
    }
}

enum FileOperation: String { case open, reveal, move, trash }

struct FileTask: Equatable, CustomStringConvertible {
    let operation: FileOperation
    let request: LocalSearchRequest
    var newest = false
    var destination = ""

    /// The files selected in Finder rather than a search.
    var usesSelection = false

    var subject: String {
        if usesSelection { return "the selected file" }
        let kind = request.kind == .any ? "file" : request.kind == .pdf ? "PDF" : request.kind.rawValue
        let name = request.query.isEmpty ? (newest ? "newest \(kind)" : kind) : "‘\(request.query)’"
        return request.date == .any ? name : "\(name) from \(request.date.label.lowercased())"
    }

    var description: String {
        switch operation {
        case .open: "Open \(subject)"
        case .reveal: "Show \(subject) in Finder"
        case .move: "Move \(subject) to \(destination.capitalized)"
        case .trash: "Move \(subject) to the Trash"
        }
    }
}

extension PlannedAction {
    var actsOnScreen: Bool {
        switch self {
        case .desktop, .fileTask, .app: true
        default: false
        }
    }
}

extension AppCommandRequest: CustomStringConvertible {
    var description: String {
        let title = switch op {
        case "reminders.add": "Remind you"
        case "reminders.list", "reminders.overdue": "Check reminders"
        case "calendar.add": "Add to calendar"
        case "calendar.list", "calendar.free", "calendar.week": "Check calendar"
        case "notes.create": "Make a note"
        case "notes.find", "notes.open": "Find note"
        case "tabs.find": "Find tab"
        case "safari.reading": "Add to Reading List"
        case "maps.directions": "Directions to"
        case "maps.nearby", "maps.search": "Search Maps for"
        case "mail.draft": "Draft an email to"
        case "slides.start": "Start the presentation"
        case "slides.next": "Next slide"
        case "slides.previous": "Previous slide"
        case "code.line": "Go to line"
        case "docker.list": "List running containers"
        default: op
        }
        return target.isEmpty ? title : "\(title) ‘\(target)’"
    }
}
