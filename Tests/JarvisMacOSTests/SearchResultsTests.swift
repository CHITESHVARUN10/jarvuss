import ApplicationServices
import XCTest
@testable import JarvisMacOS

/// Which links count as results, with places taken from the real pages.
final class SearchResultsTests: XCTestCase {
    private func link(_ name: String, _ url: String, _ x: Double, _ y: Double, _ width: Double, _ height: Double, around: Bool = false, titled: Bool = true) -> LinkOpener.Link {
        LinkOpener.Link(url: URL(string: url)!, name: name, item: ScreenElement(element: AXUIElementCreateSystemWide(), label: name, role: "AXLink", frame: CGRect(x: x, y: y, width: width, height: height)), isAround: around, headline: titled && !name.isEmpty ? ScreenReader.resultTitle(name) ?? name : nil)
    }
    private func first(_ links: [LinkOpener.Link], _ page: String) -> [String] { SearchResults.pick(from: links, page: URL(string: page)!).map(\.name) }

    func testBrave() {
        let links = [link("Brave logo", "https://search.brave.com/", 46, 308, 28, 32), link("Images", "https://search.brave.com/images?q=a", 248, 362, 81, 36),
                     link("🌐 Spotify https://open.spotify.com Spotify - Web Player", "https://search.brave.com/go/v1#A", 149, 425, 648, 68), link("", "https://open.spotify.com", 234, 443, 99, 14),
                     link("Spotify", "https://en.wikipedia.org/wiki/Spotify", 870, 450, 67, 26), link("Spotify https://spotify.com › in-en › premium Spotify Premium", "https://spotify.com/premium", 149, 560, 640, 68)]
        XCTAssertEqual(first(links, "https://search.brave.com/search?q=a"), [links[2].name, links[5].name])
        XCTAssertEqual(ScreenReader.resultTitle(links[5].name), "Spotify Premium")
        XCTAssertNil(ScreenReader.resultTitle("Listen to music"))
        XCTAssertNil(ScreenReader.resultTitle("Paint Online https://first.test › paint"), "Google writes the address last")
    }

    func testDuckDuckGoBingAndGoogle() {
        let duck = [link("DuckDuckGo home", "https://duckduckgo.com/", 26, 156, 86, 48), link("Spotify", "https://en.wikipedia.org/wiki/Spotify", 852, 291, 74, 32),
                    link("https://open.spotify.com", "https://open.spotify.com/", 172, 313, 149, 18, titled: false), link("Spotify - Web Player", "https://open.spotify.com/", 132, 342, 628, 27),
                    link("Log in", "https://accounts.spotify.com/", 147, 421, 300, 63), link("Spotify on the App Store", "https://apps.apple.com/a", 132, 600, 400, 27)]
        XCTAssertEqual(first(duck, "https://duckduckgo.com/?q=a"), ["Spotify - Web Player", "Spotify on the App Store"])
        let bing = [link("Back to Bing search", "https://www.bing.com/?FORM=Z", 53, 169, 32, 32), link("Shopping", "https://www.bing.com/ck/a?a", 260, 223, 76, 30),
                    link("Install now", "https://www.bing.com/aclk?ld=1", 88, 382, 417, 26), link("Spotify", "https://www.bing.com/ck/a?b", 88, 600, 390, 26)]
        let row = ["Web", "Shopping", "Images", "Videos"].enumerated().map { link($1, "https://www.bing.com/ck/a?\($0)", 260 + Double($0) * 80, 223, 70, 30) }
        XCTAssertEqual(first(row + [bing[2]], "https://www.bing.com/search?q=a"), [], "Only advertisements and the row of kinds are in view")
        XCTAssertEqual(first(bing, "https://www.bing.com/search?q=a"), ["Spotify"])
        let google = [link("New Year", "https://doodle.test/", 180, 40, 90, 30, titled: false), link("Google", "https://www.google.com/webhp", 30, 100, 90, 30), link("Google One - Get Google One", "https://one.google.com/", 180, 300, 500, 60),
                      link("Google One plans", "https://www.google.com/goto?url=CAES", 180, 500, 500, 60), link("Images for google one", "https://www.google.com/search?q=google+one&udm=2", 180, 700, 500, 60)]
        XCTAssertEqual(first(google, "https://www.google.com/search?q=google+one"), ["Google One - Get Google One", "Google One plans"])
    }

    func testAdvertisementsWithTheSameAddressesAsResults() {
        func note(_ text: String, _ y: Double) -> LinkOpener.Link {
            LinkOpener.Link(url: URL(string: "about:blank")!, name: text, item: ScreenElement(element: AXUIElementCreateSystemWide(), label: text, role: "AXStaticText", frame: CGRect(x: 126, y: y, width: 80, height: 16)))
        }
        let page = "https://www.google.com/search?q=a", go = "https://www.google.com/goto?url="
        let offer = link("Music for Everyone", go + "1", 126, 414, 422, 32), more = link("Read more", "https://www.google.com/aclk?a", 589, 471, 86, 22, titled: false)
        let web = link("Web Player https://open.test", go + "2", 126, 639, 536, 71), small = link("Music", go + "3", 127, 791, 53, 22), second = link("Encyclopedia https://wiki.test", go + "4", 126, 900, 536, 71)
        XCTAssertEqual(first([offer, more, web, small, second], page), [web.name, second.name])
        XCTAssertEqual(first([note("Sponsored result", 360), offer, web, small, second], page), [web.name, second.name])
        let other = link("Another offer", go + "5", 126, 520, 422, 32)
        XCTAssertEqual(first([note("Sponsored results", 360), offer, other, note("Hide sponsored results", 600), web, second], page), [web.name, second.name])
        XCTAssertFalse(SearchResults.isNote("Ads and how they work"))
        // Bing writes the note under the headline of the advertisement, above the first result.
        let bing = [link("Another player", "https://www.bing.com/aclk?ld=1", 88, 217, 468, 22), note("Sponsored", 248), link("Get it", "https://www.bing.com/aclk?ld=2", 104, 321, 285, 28),
                    link("Web Player", "https://www.bing.com/ck/a?1", 88, 559, 637, 23), link("Music", "https://www.bing.com/ck/a?2", 88, 819, 62, 23)]
        XCTAssertEqual(first(bing, "https://www.bing.com/search?q=a"), ["Web Player", "Music"])
    }

    func testTheFirstLinkOfAnyOtherPageIsInItsContent() {
        let links = [link("Logo", "https://news.test/", 10, 10, 60, 30), link("Sport", "https://news.test/sport", 100, 10, 60, 30, around: true), link("The story", "https://news.test/story", 100, 200, 400, 30)]
        XCTAssertEqual(LinkOpener.content(links, of: URL(string: "https://news.test/today")).first?.name, "The story")
        XCTAssertEqual(LinkOpener.content([links[0]], of: URL(string: "https://news.test/")).count, 1)
    }

    @MainActor func testWordsForWhatJustOpened() {
        for text in ["open account", "account", "click on my accounts", "open account in the panel", "go to the account page"] { XCTAssertEqual(JustOpened.goal(text), ["account"], text) }
        for text in ["open", "yes", "open it", "open Safari and play music"] { XCTAssertNil(JustOpened.goal(text), text) }
        func item(_ label: String, _ y: Double) -> ScreenElement { ScreenElement(element: AXUIElementCreateSystemWide(), label: label, role: "AXMenuItem", frame: CGRect(x: 0, y: y, width: 100, height: 20)) }
        let menu = [item("Account opens in a new tab", 0), item("Profile", 30), item("Settings", 60), item("Copilot settings", 90)]
        XCTAssertEqual(JustOpened.pick(["account"], from: menu)?.label, menu[0].label)
        XCTAssertEqual(JustOpened.pick(JustOpened.goal("open settings")!, from: menu)?.label, "Settings")
        XCTAssertNil(JustOpened.pick(["keynote"], from: menu))
        for text in ["open my profile", "I would like to see the songs I heard lately, that is behind my picture"] { XCTAssertTrue(JustOpened.leadsOn(text), text) }
        for text in ["open my profile picture", "click on profile", "open the user menu", "I'd like to see the menu"] { XCTAssertFalse(JustOpened.leadsOn(text), text) }
    }

    @MainActor func testAccountIsNotKeynote() {
        let apps = SpokenAppMatcher(names: ["Keynote", "Google Chrome", "Spotify"])
        XCTAssertNil(apps.match("account"))
        XCTAssertEqual(apps.match("groom"), "Google Chrome")
        XCTAssertEqual(apps.match("key note"), "Keynote")
        for text in ["the third one", "third one", "option 2", "the second account"] { XCTAssertTrue(ActionPlanner.isChoice(text), text) }
        for text in ["open Safari", "the third video", "one more time"] { XCTAssertFalse(ActionPlanner.isChoice(text), text) }
    }
}
