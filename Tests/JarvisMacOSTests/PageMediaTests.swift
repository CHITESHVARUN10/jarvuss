import JavaScriptCore
import XCTest
@testable import JarvisMacOS

final class PageMediaTests: XCTestCase {
    func testRouteOrderAndControlScope() {
        XCTAssertEqual(PageMediaRoute.order(isTarget: true), [.activeTab, .otherTabs])
        XCTAssertEqual(PageMediaRoute.order(isTarget: false), [.otherBrowser])
        XCTAssertTrue(PageMediaRoute.activeTab.useAccessibility(after: nil))
        XCTAssertTrue(PageMediaRoute.activeTab.useAccessibility(after: .controls))
        XCTAssertFalse(PageMediaRoute.otherTabs.useAccessibility(after: .controls))
        XCTAssertFalse(PageMediaRoute.otherBrowser.useAccessibility(after: .controls))
        XCTAssertTrue(PageMediaRoute.otherBrowser.useAccessibility(after: nil))
        for reply in [PageMediaReply.verified, .submitted, .ad, .noSkip] {
            XCTAssertFalse(PageMediaRoute.activeTab.useAccessibility(after: reply))
        }
    }

    func testOnlyKnownBrowsersAndFixedDialects() {
        XCTAssertNil(PageMediaBrowser(rawValue: "com.example.random"))
        for browser in PageMediaBrowser.allCases {
            let front = browser.script(.play, playingOnly: false)
            XCTAssertTrue(front.contains(browser == .safari ? "current tab of front window" : "active tab of front window"))
            XCTAssertTrue(front.contains(browser == .safari ? "do JavaScript jsCode in candidate" : "execute candidate javascript jsCode"))
            XCTAssertFalse(front.contains("repeat with"))
            let background = browser.script(.pause, playingOnly: true)
            XCTAssertTrue(background.contains("repeat with candidate in tabs"))
            for forbidden in ["activate", "URL of", "title of", "innerText", "location.href"] {
                XCTAssertFalse(background.contains(forbidden))
            }
        }
    }

    func testClampsBeforeInterpolation() {
        XCTAssertEqual(PageMediaCommand.seek(.min).bounded, .seek(-36_000))
        XCTAssertEqual(PageMediaCommand.seek(.max).bounded, .seek(36_000))
        XCTAssertEqual(PageMediaCommand.speed(-1).bounded, .speed(0.25))
        XCTAssertEqual(PageMediaCommand.speed(9).bounded, .speed(4))
        XCTAssertEqual(PageMediaCommand.speed(.nan).bounded, .speed(1))
        XCTAssertTrue(PageMediaCommand.seek(.min).javascript(playingOnly: false).contains("m.currentTime + (-36000)"))
        XCTAssertTrue(PageMediaCommand.speed(.infinity).javascript(playingOnly: false).contains("m.playbackRate = 1.0"))
    }

    func testPlacesInAVideo() {
        XCTAssertEqual(PageMediaCommand.jump(-4).bounded, .jump(0))
        XCTAssertEqual(PageMediaCommand.share(.nan).bounded, .share(0))
        XCTAssertTrue(PageMediaCommand.jump(1200).javascript(playingOnly: false).contains("seek(1200)"))
        XCTAssertTrue(PageMediaCommand.share(0.5).javascript(playingOnly: false).contains("m.duration * 0.5"))
        XCTAssertEqual(PageMediaCommand.clock(750), "12:30")
        XCTAssertEqual(PageMediaCommand.clock(4500), "1:15:00")
        XCTAssertEqual(PageMediaControls.times("0 Minutes 2 Seconds of 10 Minutes 34 Seconds"), [2, 634])
        XCTAssertEqual(PageMediaControls.times("1:02:03 / 2:00:00"), [3723, 7200])
        XCTAssertEqual(PageMediaControls.times("elapsed time: 0:07"), [7])
        XCTAssertEqual(PageMediaControls.times("80%"), [])
        XCTAssertTrue(PageMediaControls.isTimeline("Seek slider", ""))
        XCTAssertTrue(PageMediaControls.isTimeline("", "0:01 / 3:00"))
        for name in ["Volume", "Playback speed", "Zoom"] { XCTAssertFalse(PageMediaControls.isTimeline(name, ""), name) }
        XCTAssertEqual(DesktopCommand(op: .mediaJump, target: "share", value: 500).description, "Go to 50% of the video")
        XCTAssertEqual(ActionPlanner.tabWords("go to the first app"), "go to the first tab")
        XCTAssertEqual(ActionPlanner.tabWords("go to the first app in the dock"), "go to the first app in the dock")
        XCTAssertEqual(ScreenMarks.pageName("(3) Inbox"), ScreenMarks.pageName("(12) Inbox"))
        XCTAssertNotEqual(ScreenMarks.pageName("Inbox"), ScreenMarks.pageName("Sent"))
    }

    func testRepliesAndSafeShortcuts() {
        XCTAssertEqual(PageMediaReply(rawValue: "verified")?.result?.verification, .verified)
        XCTAssertEqual(PageMediaReply(rawValue: "submitted")?.result?.verification, .submitted)
        XCTAssertEqual(PageMediaReply(rawValue: "noSkip")?.result?.success, false)
        XCTAssertNil(PageMediaReply(rawValue: "empty")?.result)
        XCTAssertNil(PageMediaReply(rawValue: "controls")?.result)
        XCTAssertNil(PageMediaReply(rawValue: "verified extra"))
        XCTAssertEqual(PageMediaCommand.button("Pause (k)"), .pause)
        XCTAssertEqual(PageMediaCommand.button("Exit full screen (f)"), .exitFullscreen)
        XCTAssertEqual(PageMediaCommand.button("Skip Ads"), .skipAd)
        XCTAssertNil(PageMediaCommand.button("Skip in 5 seconds"))
        XCTAssertEqual(PageMediaCommand.seek(-30).shortcut?.0, "j")
        XCTAssertEqual(PageMediaCommand.seek(-30).shortcut?.1, 3)
        XCTAssertEqual(PageMediaCommand.seek(10).shortcut?.0, "l")
        for command in [PageMediaCommand.play, .pause, .skipAd, .seek(7), .seek(.max), .mute, .speed(1.5)] {
            XCTAssertNil(command.shortcut)
        }
    }

    // Execute the actual generated code against local objects. No Apple events or web view.
    private func player() throws -> JSContext {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "Script error") }
        js.evaluateScript("""
            const root = {classList: {contains: () => false}, querySelector: () => null, querySelectorAll: () => []}
            const video = {
              clientWidth: 500, clientHeight: 300, paused: true, readyState: 4, currentTime: 40,
              seekable: {length: 1, start: () => 2, end: () => 80}, closest: () => root,
              play() { this.paused = false; return Promise.resolve() }, pause() { this.paused = true },
              textTracks: [{kind: 'captions', mode: 'disabled'}]
            }
            const document = {querySelectorAll: s => s === 'iframe' ? [] : [video]}
            video.ownerDocument = document
            """)
        return js
    }

    func testActiveTabAndBackgroundSelection() throws {
        let js = try player()
        let background = PageMediaCommand.pause.javascript(playingOnly: true)
        XCTAssertEqual(js.evaluateScript(background).toString(), "empty")
        XCTAssertEqual(js.evaluateScript(PageMediaCommand.play.javascript(playingOnly: false)).toString(), "verified")
        XCTAssertEqual(js.evaluateScript(background).toString(), "verified")
        XCTAssertTrue(js.evaluateScript("video.paused").toBool())
        js.evaluateScript("const audio = {...video, paused:false, clientWidth:0}; document.querySelectorAll = s => s === 'iframe' ? [] : [video,audio]")
        XCTAssertEqual(js.evaluateScript(background).toString(), "verified")
        XCTAssertTrue(js.evaluateScript("audio.paused").toBool())
    }

    func testReadbackAndSeekBounds() throws {
        let js = try player()
        for command in [PageMediaCommand.seek(-30), .speed(1.5), .mute, .captions, .toggle] {
            XCTAssertEqual(js.evaluateScript(command.javascript(playingOnly: false)).toString(), "verified")
        }
        XCTAssertTrue(js.evaluateScript("video.currentTime === 10 && video.playbackRate === 1.5 && video.muted && video.textTracks[0].mode === 'showing'").toBool())
        js.evaluateScript(PageMediaCommand.seek(300).javascript(playingOnly: false))
        XCTAssertEqual(js.evaluateScript("video.currentTime").toInt32(), 80)
        js.evaluateScript(PageMediaCommand.restart.javascript(playingOnly: false))
        XCTAssertEqual(js.evaluateScript("video.currentTime").toInt32(), 2)
        js.evaluateScript("Object.defineProperty(video,'playbackRate',{value:1,writable:false})")
        XCTAssertEqual(js.evaluateScript(PageMediaCommand.speed(2).javascript(playingOnly: false)).toString(), "submitted")
    }

    func testFullscreenNeedsActivationAndButtonDispatchIsUnverified() throws {
        let js = try player()
        js.evaluateScript("""
            const activation = {isActive:false}
            document.defaultView = {navigator:{userActivation:activation}}
            let requests = 0
            video.requestFullscreen = () => { requests++; return Promise.resolve() }
            document.exitFullscreen = () => { requests++; return Promise.resolve() }
            """)
        let enter = PageMediaCommand.fullscreen.javascript(playingOnly: false)
        XCTAssertEqual(js.evaluateScript(enter).toString(), "controls")
        js.evaluateScript("activation.isActive = true")
        XCTAssertEqual(js.evaluateScript(enter).toString(), "submitted")
        js.evaluateScript("document.fullscreenElement = {contains: m => m === video}")
        XCTAssertEqual(js.evaluateScript(enter).toString(), "verified")
        XCTAssertEqual(js.evaluateScript(PageMediaCommand.exitFullscreen.javascript(playingOnly: false)).toString(), "submitted")
        XCTAssertEqual(js.evaluateScript("requests").toInt32(), 2)
        for command in [PageMediaCommand.next, .previous] {
            XCTAssertEqual(js.evaluateScript(command.javascript(playingOnly: false)).toString(), "controls")
        }
    }

    func testAdSkipNeedsAnEnabledVisibleButtonAndNeverSeeks() throws {
        let js = try player()
        let skip = PageMediaCommand.skipAd.javascript(playingOnly: false)
        XCTAssertEqual(js.evaluateScript(skip).toString(), "noSkip")
        js.evaluateScript("""
            let clicks = 0
            const button = {disabled:true, closest:()=>null, checkVisibility:()=>true, getClientRects:()=>[1], click:()=>clicks++}
            root.querySelectorAll = s => s.includes('.ytp-skip-ad-button') ? [button] : []
            root.classList.contains = s => s === 'ad-showing'
            """)
        XCTAssertEqual(js.evaluateScript(skip).toString(), "noSkip")
        js.evaluateScript("button.disabled = false; button.checkVisibility = () => false")
        XCTAssertEqual(js.evaluateScript(skip).toString(), "noSkip")
        js.evaluateScript("button.checkVisibility = () => true")
        XCTAssertEqual(js.evaluateScript(skip).toString(), "submitted")
        XCTAssertEqual(js.evaluateScript(PageMediaCommand.seek(60).javascript(playingOnly: false)).toString(), "ad")
        XCTAssertTrue(js.evaluateScript("clicks === 1 && video.currentTime === 40").toBool())
    }
}
