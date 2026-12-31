import AppKit

/// Files, Spotlight, the web or Spotify. The words decide first, then the app in front.
enum SearchPlace: String {
    case files, spotlight, web, spotify

    static func plan(_ text: String, front: String?, isNamed: Bool) -> [PlannedAction]? {
        guard let found = coreSearchPlace(raw: text), found.place.isEmpty != isNamed else { return nil }
        let place = isNamed ? SearchPlace(rawValue: found.place) : usual(front)
        return place?.actions(found.target)
    }

    /// Where people search when they name no place. Other apps have a search field of their own.
    static func usual(_ front: String?) -> SearchPlace? {
        switch front {
        case "com.apple.finder": .files
        case "com.spotify.client": .spotify
        case let front? where DesktopController.browsers.contains(front): .web
        default: nil
        }
    }

    private func actions(_ query: String) -> [PlannedAction] {
        switch self {
        case .files:
            // "PDF files from last week" says a kind and a time too.
            let read = corePrepareCommandPlan(raw: "find \(query)").actions.map(RustPipeline.map) ?? []
            if read.count == 1, case .searchFiles = read[0] { return read }
            return [.searchFiles(LocalSearchRequest(query: query))]
        case .spotlight: return [.desktop(DesktopCommand(op: .spotlight, target: query))]
        case .web: return [.searchWeb(engine: "Google", query: query)]
        case .spotify: return [.desktop(DesktopCommand(op: .searchChats, target: query, place: "Spotify"))]
        }
    }
}
