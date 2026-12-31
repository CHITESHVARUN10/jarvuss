import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum PageMediaCommand: Equatable, Hashable {
    case seek(Int), jump(Int), share(Double), play, pause, toggle, mute, unmute, speed(Double), restart
    case next, previous, skipAd, fullscreen, exitFullscreen, captions

    var bounded: Self {
        switch self {
        case .seek(let n): return .seek(min(36_000, max(-36_000, n)))
        case .jump(let n): return .jump(min(86_400, max(0, n)))
        case .share(let n): return .share(n.isFinite ? min(1, max(0, n)) : 0)
        case .speed(let n): return .speed(n.isFinite ? min(4, max(0.25, n)) : 1)
        default: return self
        }
    }

    /// 750 is "12:30".
    static func clock(_ seconds: Int) -> String {
        seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// Commands that move along the timeline.
    var moves: Bool { switch self { case .seek, .jump, .share, .restart: true; default: false } }

    private var action: String {
        switch bounded {
        case .seek(let n): return "return seek(m.currentTime + (\(n)))"
        case .jump(let n): return "return seek(\(n))"
        case .share(let n): return "return Number.isFinite(m.duration) ? seek(m.duration * \(n)) : 'controls'"
        case .restart: return "return seek(0)"
        case .play: return "return play(true)"
        case .pause: return "return play(false)"
        case .toggle: return "return play(m.paused)"
        case .mute: return "m.muted = true; return check(m.muted)"
        case .unmute: return "m.muted = false; return check(!m.muted)"
        case .speed(let n): return "m.playbackRate = \(n); return check(m.playbackRate === \(n))"
        case .next: return "return press('.ytp-next-button, .vjs-next-button')"
        case .previous: return "return press('.ytp-prev-button, .vjs-previous-button')"
        case .skipAd:
            return """
            return press(`button.ytp-skip-ad-button, button.ytp-ad-skip-button, button.ytp-ad-skip-button-modern,
                          button.vjs-skip-ads, button[aria-label='Skip ad' i], button[aria-label='Skip ads' i]`, 'noSkip')
            """
        case .fullscreen:
            return """
            if (d.fullscreenElement?.contains(m) || m.webkitDisplayingFullscreen) return 'verified'
            if (!d.defaultView.navigator.userActivation?.isActive) return 'controls'
            if (root.querySelector('.ytp-fullscreen-button')) return press('.ytp-fullscreen-button')
            m.requestFullscreen().catch(() => {})
            return 'submitted'
            """
        case .exitFullscreen:
            return """
            if (d.fullscreenElement?.contains(m)) d.exitFullscreen().catch(() => {})
            else if (m.webkitDisplayingFullscreen) m.webkitExitFullscreen()
            else return 'controls'
            return 'submitted'
            """
        case .captions:
            return """
            if (root.querySelector('.ytp-subtitles-button')) return press('.ytp-subtitles-button')
            const tracks = [...m.textTracks].filter(t => ['captions','subtitles'].includes(t.kind))
            if (!tracks.length) return 'controls'
            const showing = tracks.find(t => t.mode === 'showing')
            const mode = showing ? 'disabled' : 'showing'
            const track = showing || tracks[0]
            track.mode = mode
            return check(track.mode === mode)
            """
        }
    }

    func javascript(playingOnly: Bool) -> String {
        """
        (() => {
          const docs = [document]
          for (const frame of document.querySelectorAll('iframe'))
            if (frame.contentDocument) docs.push(frame.contentDocument)
          const media = docs.flatMap(d => [...d.querySelectorAll('video,audio')])
          const playing = v => !v.paused && !v.ended
          const size = v => v.clientWidth * v.clientHeight
          const m = media.filter(v => playing(v) || (!\(playingOnly) &&
            (v.readyState || v.hasAttribute('src') || v.srcObject) && (v.controls || size(v) || v.currentTime)))
            .sort((a,b) => playing(b)-playing(a) || size(b)-size(a))[0]
          if (!m) return 'empty'
          const d = m.ownerDocument
          const root = m.closest('.html5-video-player, .video-js, .plyr, .vp-player, .watch-video') || m.parentElement
          const check = ok => ok ? 'verified' : 'submitted'
          function play(on) {
            if (on && m.paused) m.play().catch(() => {})
            if (!on) m.pause()
            if (on && m.paused) return 'controls'
            return check(on ? !m.paused && m.readyState >= 3 : m.paused)
          }
          function seek(t) {
            if (root.classList.contains('ad-showing')) return 'ad'
            if (!m.seekable.length && !Number.isFinite(m.duration)) return 'controls'
            const start = m.seekable.length ? m.seekable.start(0) : 0
            const end = m.seekable.length ? m.seekable.end(m.seekable.length-1) : m.duration
            t = Math.max(start, Math.min(end, t))
            m.currentTime = t
            return check(Math.abs(m.currentTime-t) < 0.1)
          }
          function press(selector, missing = 'controls') {
            const b = [...root.querySelectorAll(selector)].find(b =>
              !b.disabled && !b.closest('[hidden],[aria-disabled=true],[aria-hidden=true]') &&
              b.checkVisibility({opacityProperty:true,visibilityProperty:true}) && b.getClientRects().length)
            if (!b) return missing
            b.click()
            return 'submitted'
          }
          try { \(action) } catch { return 'controls' }
        })()
        """
    }
}

enum PageMediaBrowser: String, CaseIterable {
    case safari = "com.apple.Safari", chrome = "com.google.Chrome", brave = "com.brave.Browser"
    case edge = "com.microsoft.edgemac", arc = "company.thebrowser.Browser", vivaldi = "com.vivaldi.Vivaldi"
    case chromium = "org.chromium.Chromium"

    var setupHint: String {
        self == .safari
            ? "For this, turn on Safari → Settings → Developer → Allow JavaScript from Apple Events."
            : "For this, turn on View → Developer → Allow JavaScript from Apple Events in your browser."
    }

    func script(_ command: PageMediaCommand, playingOnly: Bool) -> String {
        let tab = self == .safari ? "current tab" : "active tab"
        let execute = self == .safari ? "do JavaScript jsCode in candidate" : "execute candidate javascript jsCode"
        let search = """
            repeat with w in windows
                repeat with candidate in tabs of w
                    try
                        set outcome to \(execute)
                        if outcome is not "empty" and outcome is not missing value then return outcome
                    end try
                end repeat
            end repeat
            return "empty"
        """
        return """
        tell application id "\(rawValue)"
            if not running then return "empty"
            if (count windows) is 0 then return "empty"
            set jsCode to "\(command.javascript(playingOnly: playingOnly))"
            \(playingOnly ? search : "set candidate to \(tab) of front window\nreturn \(execute)")
        end tell
        """
    }
}

enum PageMediaRoute {
    case activeTab, otherTabs, otherBrowser

    static func order(isTarget: Bool) -> [Self] {
        isTarget ? [.activeTab, .otherTabs] : [.otherBrowser]
    }

    // An inactive tab's controls aren't in the window's AX tree.
    func useAccessibility(after reply: PageMediaReply?) -> Bool {
        switch self {
        case .activeTab: return reply == nil || reply == .empty || reply == .controls
        case .otherTabs: return false
        case .otherBrowser: return reply == nil || reply == .empty
        }
    }
}

enum PageMediaReply: String {
    case empty, verified, submitted, controls, noSkip, ad, short

    var result: ControllerResult? {
        switch self {
        case .verified: return ControllerResult(message: "Done.", success: true, verification: .verified)
        case .submitted: return ControllerResult(message: "Sent to the player. I couldn’t check the result.", success: true)
        case .noSkip: return ControllerResult(message: "Wait for the Skip button to appear.", success: false)
        case .short: return ControllerResult(message: "The video is shorter than that.", success: false)
        case .ad: return ControllerResult(message: "Wait for the ad to finish.", success: false)
        case .controls, .empty: return nil
        }
    }
}

@MainActor
enum PageMedia {
    /// A video with a timeline is on the page in front.
    static func isInFront() async -> Bool {
        guard browserIsInFront, AXIsProcessTrusted(), let app = FrontApp.shared.target else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.3)
        guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute) else { return false }
        return await PageMediaControls.timeline(in: window) != nil
    }

    /// Leave media keys and Spotify to the caller when there is no player.
    static func perform(_ command: PageMediaCommand) async -> ControllerResult? {
        let target = FrontApp.shared.target?.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> (pid_t, PageMediaBrowser)? in
            guard let id = app.bundleIdentifier, let browser = PageMediaBrowser(rawValue: id),
                  app.activationPolicy == .regular else { return nil }
            return (app.processIdentifier, browser)
        }
        let interrupted = ControllerResult(message: "Playback command cancelled.", success: false)
        // The timeline on the page needs no permission to run scripts in the browser.
        if command.moves, let target, apps.contains(where: { $0.0 == target }) {
            if let result = await PageMediaControls.run(command.bounded, pid: target, playingOnly: false, deadline: .now + .milliseconds(400))?.result { return result }
            if Task.isCancelled { return interrupted }
        }
        let deadline = ContinuousClock.now + .milliseconds(900)
        for (pid, browser) in apps.sorted(by: { $0.0 == target && $1.0 != target }) {
            for route in PageMediaRoute.order(isTarget: pid == target) {
                if Task.isCancelled { return interrupted }
                if ContinuousClock.now >= deadline { return nil }
                let playingOnly = route != .activeTab
                let output: String?
                do {
                    output = try await MacScript.run(browser.script(command, playingOnly: playingOnly), timeout: 0.35)
                } catch SearchError.location(let reason) where reason.contains("Process timed out") {
                    // A late reply may mean the player already acted. Don't seek or toggle twice.
                    return ControllerResult(message: "Check the player. The browser didn’t respond in time.", success: false)
                } catch { output = nil }
                if Task.isCancelled { return interrupted }
                var reply = output.flatMap(PageMediaReply.init(rawValue:))
                if route.useAccessibility(after: reply) {
                    let read = { await PageMediaControls.run(command.bounded, pid: pid, playingOnly: playingOnly,
                                                             deadline: .now + .milliseconds(400)) }
                    var found = await read()
                    // The first time, wait for the browser to describe its page.
                    if found == nil, pid == target, browser != .safari, AXIsProcessTrusted(), AX.wake(pid) {
                        for _ in 0..<12 where found == nil && !Task.isCancelled {
                            try? await Task.sleep(for: .milliseconds(250))
                            found = await read()
                        }
                    }
                    reply = found ?? reply
                    if Task.isCancelled { return interrupted }
                }
                if let result = reply?.result { return result }
                if reply == .controls {
                    return ControllerResult(message: "The player has no control for that. " + browser.setupHint, success: false)
                }
            }
        }
        return nil
    }
}

enum PageMediaControls {
    // Only inspect button names inside a player. A full ScreenReader pass would also fetch page text.
    private static let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXChildrenAttribute,
                                     "AXDOMIdentifier", "AXDOMClassList", kAXRoleDescriptionAttribute]

    static func run(_ command: PageMediaCommand, pid: pid_t,
                    playingOnly: Bool, deadline: ContinuousClock.Instant) async -> PageMediaReply? {
        guard AXIsProcessTrusted(), !Task.isCancelled else { return nil }
        let activity = UserActivity()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let window = AX.element(app, kAXFocusedWindowAttribute) ?? AX.element(app, kAXMainWindowAttribute) else { return nil }
        let end = min(deadline, .now + .milliseconds(240))
        var stack: [(AXUIElement, AXUIElement?, Bool)] = [(window, nil, false)]
        var youtube = false, playing = false, paused = false, ad = false
        var web: AXUIElement?, player: AXUIElement?
        var buttons: [PageMediaCommand: AXUIElement] = [:]
        var slider: AXUIElement?
        while let (element, area, inside) = stack.popLast(), !Task.isCancelled, ContinuousClock.now < end {
            var raw: CFArray?
            AXUIElementSetMessagingTimeout(element, 0.06)
            guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &raw) == .success,
                  let values = raw as? [AnyObject], values.count == attributes.count,
                  let role = values[0] as? String else { continue }
            if role == "AXStaticText" || role == "AXImage" || role == "AXToolbar" || ScreenReader.isField(role) { continue }
            let currentWeb = role == "AXWebArea" ? element : area
            let classes = Set(values[4] as? [String] ?? [])
            var inPlayer = inside
            if let currentWeb, !inside {
                let yt = values[3] as? String == "movie_player" || classes.contains("html5-video-player")
                inPlayer = yt || ["AXVideo", "AXAudio"].contains(role) ||
                    ["AXVideo", "AXAudio"].contains(values[1] as? String ?? "") ||
                    ["video", "audio"].contains(values[5] as? String ?? "") ||
                    !classes.isDisjoint(with: ["video-js", "plyr", "vp-player", "watch-video"])
                if inPlayer {
                    web = currentWeb
                    player = element
                    youtube = yt
                    playing = classes.contains("playing-mode")
                    paused = classes.contains("paused-mode")
                    ad = classes.contains("ad-showing")
                    stack.removeAll()
                }
            }
            if inPlayer && role == "AXSlider" && classes.contains("ytp-progress-bar") { slider = element }
            if inPlayer && ["AXButton", "AXCheckBox", "AXSwitch", "AXLink"].contains(role),
               AX.bool(element, kAXEnabledAttribute) != false,
               let frame = AX.frame(element), !frame.isEmpty {
                let name = [kAXDescriptionAttribute, kAXTitleAttribute].lazy.compactMap { AX.string(element, $0) }
                    .first { !$0.isEmpty } ?? ""
                let skip = youtube && ad && name.lowercased() == "skip" && classes.contains("ytp-skip-ad-button")
                if let action = skip ? .skipAd : PageMediaCommand.button(name),
                   action != .skipAd || (role == "AXButton" && AX.frame(window)?.intersects(frame) == true) {
                    buttons[action] = element
                }
            }
            if let children = values[2] as? [AXUIElement] {
                for child in children.reversed() { stack.append((child, currentWeb, inPlayer)) }
            }
        }
        // A player that builds everything itself still has a timeline.
        if player == nil, command.moves, !playingOnly, let bar = await timeline(in: window) { return await move(command, bar, pid: pid, window: window, activity) }
        guard let web, let player, !Task.isCancelled, !playingOnly || playing || buttons[.pause] != nil else { return nil }
        if ad, command == .restart { return .ad }
        if ad, command.moves { return .ad }
        if (command == .pause && paused) || (command == .play && playing) { return .verified }
        if let opposite = command.opposite, buttons[opposite] != nil && buttons[command] == nil { return .verified }
        let button = command == .toggle ? buttons[.pause] ?? buttons[.play] : buttons[command]
        if let button, AXUIElementPerformAction(button, kAXPressAction as CFString) == .success { return .submitted }
        if command == .skipAd { return .noSkip }
        if command.moves {
            var bar = slider
            if bar == nil { bar = await timeline(in: window) }
            if let bar, let reply = await move(command, bar, pid: pid, window: window, activity) { return reply }
        }
        if !youtube { return .controls }
        let toggle = (command == .pause && playing) || (command == .play && paused)
        let keys = toggle ? PageMediaCommand.toggle.shortcut : command.shortcut
        guard let (key, count) = keys, let (code, flags) = KeySender.parse(key),
              let source = CGEventSource(stateID: .privateState) else { return .controls }
        for _ in 0..<count {
            guard !Task.isCancelled, ContinuousClock.now < deadline, !activity.happened, !IsSecureEventInputEnabled(),
                  AX.bool(app, kAXFrontmostAttribute) == true,
                  let focus = AX.element(app, kAXFocusedUIElementAttribute),
                  CFEqual(focus, web) || CFEqual(focus, player),
                  let role = AX.string(focus, kAXRoleAttribute), ["AXWebArea", "AXGroup"].contains(role),
                  AX.bool(focus, "AXEditable") != true,
                  let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return .controls }
            down.flags = flags
            up.flags = flags
            down.postToPid(pid)
            up.postToPid(pid)
        }
        return .submitted
    }

    /// The timeline of the page in front, also when its player builds its own controls.
    static func timeline(in window: AXUIElement) async -> AXUIElement? {
        await Task.detached(priority: .userInitiated) { () -> AXUIElement? in
            var queue = [window], next = 0
            let end = ContinuousClock.now + .milliseconds(700)
            while next < queue.count, next < 6000, ContinuousClock.now < end {
                let element = queue[next]
                next += 1
                AXUIElementSetMessagingTimeout(element, 0.1)
                let role = AX.string(element, kAXRoleAttribute) ?? ""
                if role == "AXSlider" {
                    let name = [kAXDescriptionAttribute, kAXTitleAttribute].compactMap { AX.string(element, $0) }.joined(separator: " ")
                    if isTimeline(name, AX.string(element, kAXValueDescriptionAttribute) ?? ""), let frame = AX.frame(element), frame.width > 80 { return element }
                    continue
                }
                if !["AXStaticText", "AXImage", "AXToolbar", "AXMenuBar"].contains(role) { queue += AX.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
            }
            return nil
        }.value
    }

    nonisolated static func isTimeline(_ name: String, _ value: String) -> Bool {
        if name.range(of: #"(?i)\b(volume|speed|brightness|zoom)\b"#, options: .regularExpression) != nil { return false }
        return name.range(of: #"(?i)\b(seek|time ?line|progress|scrubber|scrub|time|position)\b"#, options: .regularExpression) != nil || times(value).count == 2
    }

    /// "0 Minutes 2 Seconds of 10 Minutes 34 Seconds" and "0:02 / 10:34" hold two times, in seconds.
    nonisolated static func times(_ text: String) -> [Double] {
        text.components(separatedBy: " of ").flatMap { $0.components(separatedBy: "/") }.compactMap { part in
            if let clock = part.firstMatch(of: #/(?:(\d+):)?(\d{1,2}):(\d{2})/#) { return (Double(clock.1 ?? "0") ?? 0) * 3600 + (Double(clock.2) ?? 0) * 60 + (Double(clock.3) ?? 0) }
            var total = 0.0, found = false
            for match in part.matches(of: #/(?i)(\d+(?:\.\d+)?)\s*(hour|minute|second)/#) {
                found = true
                total += (Double(match.1) ?? 0) * (match.2.lowercased() == "hour" ? 3600 : match.2.lowercased() == "minute" ? 60 : 1)
            }
            return found ? total : nil
        }
    }

    /// Jarvis's own cursor clicks the place on the timeline, then small steps make it exact. The user's pointer stays put.
    private static func move(_ command: PageMediaCommand, _ bar: AXUIElement, pid: pid_t, window: AXUIElement, _ activity: UserActivity) async -> PageMediaReply? {
        AXUIElementSetMessagingTimeout(bar, 0.4)
        func number(_ key: String) -> Double? { (AX.value(bar, key) as? NSNumber)?.doubleValue }
        func at() -> Double? { number(kAXValueAttribute) }
        guard let low = number(kAXMinValueAttribute), let high = number(kAXMaxValueAttribute), high > low, let start = at() else { return nil }
        // Some players count in seconds, others in shares or milliseconds. The words beside the value tell.
        let words = times(AX.string(bar, kAXValueDescriptionAttribute) ?? ""), length = words.count == 2 && words[1] > 0 ? words[1] : high - low
        let unit = (high - low) / length
        let target: Double
        switch command {
        case .seek(let n): target = start + Double(n) * unit
        case .jump(let n):
            guard Double(n) <= length + 1 else { return .short }
            target = low + Double(n) * unit
        case .share(let n): target = low + (high - low) * n
        default: target = low
        }
        // The very end would start the next video.
        let goal = min(max(low, target), high - min(2 * unit, (high - low) * 0.01))
        func far() -> Double { ((at() ?? start) - goal) / unit }
        func settled(_ within: Double) async -> Bool {
            for _ in 0..<20 { if abs(far()) <= within { return true }; try? await Task.sleep(for: .milliseconds(50)) }
            return false
        }
        // Short steps need no click where the player takes them five seconds at a time.
        let steps = abs(goal - start) / unit
        if steps > 60, let frame = AX.frame(bar), let box = AX.frame(window), let app = NSRunningApplication(processIdentifier: pid), frame.width > 80 {
            let point = CGPoint(x: frame.minX + frame.width * (goal - low) / (high - low), y: frame.midY)
            if box.contains(point), !activity.happened, !Task.isCancelled {
                if await LiveControl.shared.isActive { _ = await JarvisCursor.shared.glide(to: point, activity: activity) }
                guard !activity.happened, !Task.isCancelled else { return .submitted }
                // One point of the line can be several seconds long.
                let near = max(3, length / frame.width * 1.5)
                if await PageScroller.click(app, at: point, in: box) {
                    for _ in 0..<20 where abs((at() ?? start) - start) < unit { try? await Task.sleep(for: .milliseconds(25)) }
                    // Some lines are shorter than their control, so the first click lands a little beside the goal.
                    let off = far(), again = CGPoint(x: min(max(frame.minX, point.x - off * unit / (high - low) * frame.width), frame.maxX), y: point.y)
                    if abs(off) > near, abs(off) < length * 0.1, !activity.happened, !Task.isCancelled, await PageScroller.click(app, at: again, in: box) {
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                }
                await JarvisCursor.shared.fade(after: 0.9)
            }
        }
        for _ in 0..<150 where abs(far()) > 3 {
            guard !activity.happened, !Task.isCancelled else { return .submitted }
            let before = far(), action = before < 0 ? kAXIncrementAction : kAXDecrementAction
            guard AX.actions(bar).contains(action), AXUIElementPerformAction(bar, action as CFString) == .success else { break }
            for _ in 0..<8 where abs(far() - before) < 0.5 { try? await Task.sleep(for: .milliseconds(25)) }
            // A step that goes past the goal cannot get closer.
            if abs(far()) >= abs(before) { break }
        }
        if await settled(6) { return .verified }
        return at().map { abs($0 - start) > unit } == true ? .submitted : nil
    }
}

extension PageMediaCommand {
    static func button(_ label: String) -> Self? {
        let name = label.lowercased().components(separatedBy: " (")[0].trimmingCharacters(in: .whitespaces)
        switch name {
        case "play", "resume": return .play
        case "pause": return .pause
        case "mute": return .mute
        case "unmute": return .unmute
        case "next", "next video": return .next
        case "previous", "previous video": return .previous
        case "replay", "restart": return .restart
        case "skip ad", "skip ads", "skip advertisement": return .skipAd
        case "fullscreen", "full screen", "enter full screen": return .fullscreen
        case "exit fullscreen", "exit full screen": return .exitFullscreen
        case "captions", "subtitles/closed captions", "closed captions": return .captions
        default: return nil
        }
    }

    var opposite: Self? {
        switch self {
        case .play: return .pause
        case .pause: return .play
        case .mute: return .unmute
        case .unmute: return .mute
        case .fullscreen: return .exitFullscreen
        case .exitFullscreen: return .fullscreen
        default: return nil
        }
    }

    // Never approximate a requested seek or turn a state-specific command into a blind toggle.
    var shortcut: (String, Int)? {
        switch bounded {
        case .seek(let n) where n != 0 && abs(n) <= 120 && n.isMultiple(of: 10):
            return (n < 0 ? "j" : "l", abs(n) / 10)
        case .toggle: return ("k", 1)
        case .next: return ("shift+n", 1)
        case .previous: return ("shift+p", 1)
        case .captions: return ("c", 1)
        case .restart: return ("0", 1)
        default: return nil
        }
    }
}
