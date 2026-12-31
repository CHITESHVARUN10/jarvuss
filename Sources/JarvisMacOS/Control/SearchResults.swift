import AppKit

/// The results on a page of a search engine. The logo, the row with Images and Videos,
/// advertisements, the box at the side and the small links under a result are links too,
/// but nobody means them by "the first link".
@MainActor
enum SearchResults {
    static func visible(in app: NSRunningApplication, page: URL) async -> [LinkOpener.Link] {
        pick(from: await LinkOpener.visible(in: app, written: false), page: page)
    }

    nonisolated static func pick(from links: [LinkOpener.Link], page: URL) -> [LinkOpener.Link] {
        let engine = site(page)
        // Images, Videos, News: a row of short links.
        func isInRow(_ link: LinkOpener.Link) -> Bool {
            link.item.frame.width < 160 && links.count { $0.item.frame.width < 160 && abs($0.item.frame.midY - link.item.frame.midY) < 4 } > 2
        }
        let pool = links.filter { link in
            guard !isInRow(link), link.item.role == "AXLink", link.item.frame.height >= 14, !isAdvertisement(link.url) else { return false }
            guard site(link.url) != engine || !isOwn(link.url, page) else { return false }
            return link.headline?.contains(where: \.isLetter) == true
        }
        // Results share one left edge, and together they take the most room.
        func edge(_ link: LinkOpener.Link) -> [LinkOpener.Link] { pool.filter { abs($0.item.frame.minX - link.item.frame.minX) <= 6 } }
        func room(_ column: [LinkOpener.Link]) -> CGFloat { column.reduce(0) { $0 + $1.item.frame.width * min($1.item.frame.height, 80) } }
        guard let column = pool.map(edge).max(by: { room($0) < room($1) }) else { return [] }
        var results: [LinkOpener.Link] = []
        // The links under a result have no address in their names when results do.
        let whole = column.filter { $0.name.contains("://") || $0.item.frame.height >= 50 }
        let titles = whole.isEmpty ? column : column.filter { link in link.item.frame.height >= 24 || whole.contains { CFEqual($0.item.element, link.item.element) && $0.item.frame == link.item.frame } }
        for link in titles.sorted(by: { $0.item.frame.minY < $1.item.frame.minY }) where results.last.map({ $0.url != link.url && $0.item.frame.maxY <= link.item.frame.minY + 4 }) ?? true { results.append(link) }
        let notes = links.filter { $0.item.role != "AXLink" && isNote($0.name) }, paid = links.filter { isAdvertisement($0.url) }
        let ends = notes.filter { $0.name.lowercased().hasPrefix("hide") }.map(\.item.frame.midY), starts = notes.map(\.item.frame.midY).filter { !ends.contains($0) }
        return results.enumerated().filter { index, link in
            let box = link.item.frame, above = index > 0 ? results[index - 1].item.frame.maxY : -.infinity, below = index + 1 < results.count ? results[index + 1].item.frame.minY - 40 : .infinity
            // "Sponsored" stands over an advertisement, or over a group of them that can be hidden.
            // An advertisement between the note and this result is the one it speaks of.
            if starts.contains(where: { start in start > above && start < box.maxY && !ends.contains { $0 > start && $0 < box.minY } && !paid.contains { $0.item.frame.minY > start && $0.item.frame.maxY < box.minY } }) { return false }
            if starts.contains(where: { start in start < box.minY && ends.contains { $0 > box.maxY && start < $0 } }) { return false }
            return !paid.contains { $0.item.frame.minY >= box.minY && $0.item.frame.minY < min(box.maxY + 60, below) }
        }.map(\.element)
    }

    /// Words that mark an advertisement, or the end of a group of them.
    nonisolated static func isNote(_ text: String) -> Bool {
        text.count < 40 && text.range(of: #"(?i)^\W*(?:hide )?(?:sponsored(?: (?:results?|links?|products?))?|ads?|advertisements?|promoted)\W*$"#, options: .regularExpression) != nil
    }

    /// Waits for a page that is still loading.
    static func open(_ place: Int, in app: NSRunningApplication, page: URL) async -> ControllerResult {
        var found: [LinkOpener.Link] = []
        for attempt in 0..<6 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(400)) }
            guard !Task.isCancelled, FrontApp.shared.target == app else { return ControllerResult(message: "Stopped.", success: false) }
            let links = await LinkOpener.visible(in: app, written: false)
            found = pick(from: links, page: page)
            // Advertisements alone mean the page is there, with its results further down.
            if found.count >= max(1, place) || attempt > 0 && found.isEmpty && links.contains(where: { isAdvertisement($0.url) }) { break }
        }
        // Advertisements can fill the first screen.
        for _ in 0..<3 where found.isEmpty {
            guard !Task.isCancelled, FrontApp.shared.target == app else { return ControllerResult(message: "Stopped.", success: false) }
            // A busy page may tell of its move too late, so only a look shows whether it went anywhere.
            let moved = await DesktopController.shared.perform(DesktopCommand(op: .scrollDown, value: 2))
            if moved.message.hasPrefix("Stopped") { return moved }
            // The page glides, and its links are only in place when it has stopped.
            for _ in 0..<3 where found.isEmpty {
                try? await Task.sleep(for: .milliseconds(400))
                found = await visible(in: app, page: page)
            }
        }
        let index = place < 0 ? found.count - 1 : place - 1
        guard found.indices.contains(index) else {
            return ControllerResult(message: found.isEmpty ? "I can’t find a result on this page." : "I can’t find result \(place). I see \(found.count).", success: false)
        }
        var link = found[index]
        for _ in 0..<3 {
            let result = await LiveControl.shared.press(item(link), in: app)
            // Advertisements that unfold push the results down. Nothing was clicked then, so the same result is looked up again.
            guard !result.success, result.message.contains("changed, so I didn’t click"), !Task.isCancelled else { return result }
            try? await Task.sleep(for: .milliseconds(400))
            let now = await visible(in: app, page: page)
            guard FrontApp.shared.target == app, let same = now.first(where: { $0.url == link.url || $0.headline == link.headline }) else { return result }
            link = same
        }
        return await LiveControl.shared.press(item(link), in: app)
    }

    nonisolated static func item(_ link: LinkOpener.Link) -> ScreenElement {
        ScreenElement(element: link.item.element, label: link.headline ?? link.name, role: link.item.role, frame: link.item.frame, isEntry: true)
    }

    /// Only the engine's own address: a search for Google One leads to one.google.com.
    nonisolated private static func site(_ url: URL) -> String {
        (url.host() ?? "").lowercased().replacingOccurrences(of: #"^www\."#, with: "", options: .regularExpression)
    }

    /// Many engines send every result through an address of their own, and change it now and then.
    /// So only their start page, other searches and kinds of results are known to be no result.
    nonisolated static func isOwn(_ url: URL, _ page: URL) -> Bool {
        let path = url.path().lowercased()
        return ["", "/", page.path().lowercased()].contains(path)
            || path.range(of: #"^/(search|images|videos?|news|maps|shop|shopping|ask|chat|goggles|copilotsearch|webhp|preferences|settings|advanced_search|finance|travel)\b"#, options: .regularExpression) != nil
    }

    nonisolated static func isAdvertisement(_ url: URL) -> Bool {
        url.path().hasSuffix("/aclk") || url.path() == "/y.js" || url.path().hasPrefix("/a/redirect") || url.host()?.contains("googleadservices") == true
    }
}
