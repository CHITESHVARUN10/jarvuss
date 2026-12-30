import AppKit

/// Finds one described file and acts on it, using Finder to show choices.
@MainActor
struct FinderFiles {
    let search: FileSearchController
    var openFile: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var home = FileManager.default.homeDirectoryForCurrentUser

    enum Pick: Equatable { case none, one(FileSearchResult), several([FileSearchResult]) }

    /// Never guesses between equally good files unless "latest" was asked for.
    static func pick(_ results: [FileSearchResult], query: String, newest: Bool) -> Pick {
        guard !results.isEmpty else { return .none }
        if newest, let latest = results.max(by: { $0.modified < $1.modified }) {
            let ties = results.filter { $0.modified == latest.modified }
            return ties.count == 1 ? .one(latest) : .several(ties)
        }
        if results.count == 1 { return .one(results[0]) }
        let wanted = LocalSearchRequest.normalizedSpokenName(query)
        let exact = results.filter {
            let stem = $0.url.deletingPathExtension().lastPathComponent
            return !wanted.isEmpty && [stem, $0.name].contains { LocalSearchRequest.normalizedSpokenName($0) == wanted }
        }
        return exact.count == 1 ? .one(exact[0]) : .several(results)
    }

    /// Files people mean: not app internals, caches or code dependencies.
    static func isPersonal(_ url: URL, home: URL) -> Bool {
        let parts = url.pathComponents
        if url.path.hasPrefix(home.appendingPathComponent("Library").path + "/") {
            return url.path.contains("/Library/Mobile Documents/")
        }
        return !["node_modules", "DerivedData", "site-packages", "target", "Pods"].contains { parts.dropLast().contains($0) }
            && !parts.dropLast().contains { $0.hasSuffix(".app") || $0.hasSuffix(".xcframework") || $0.hasSuffix(".photoslibrary") }
    }

    func perform(_ task: FileTask) async -> ControllerResult {
        if task.usesSelection { return await performOnSelection(task) }
        let results: [FileSearchResult]
        switch await find(task.request) {
        case .failure(let error): return ControllerResult(message: error.localizedDescription, success: false)
        case .success(let found): results = found
        }
        switch Self.pick(results, query: task.request.query, newest: task.newest) {
        case .none:
            return ControllerResult(message: "I couldn’t find \(task.subject)\(place(task.request)).", success: false)
        case .one(let file):
            guard search.isComplete || task.operation == .open || task.operation == .reveal else {
                return ControllerResult(message: "I couldn’t check every file, so I left ‘\(file.name)’ alone. Add its folder or more of its name.", success: false)
            }
            return await act(task, on: [file.url])
        case .several(let files):
            show(files, request: task.request)
            let verb = task.operation == .open ? "Say “open the second one”, or add part of the name." : "Say more of its name so I change the right one."
            return ControllerResult(message: "\(files.count) files match \(task.subject)\(place(task.request)). \(verb)\n\(Self.list(files))",
                                    success: task.operation == .open || task.operation == .reveal)
        }
    }

    /// "Find my PDFs from today": the results open in a Finder window.
    func present(_ request: LocalSearchRequest) async -> ControllerResult {
        switch await find(request) {
        case .failure(let error): return ControllerResult(message: error.localizedDescription, success: false)
        case .success(let files):
            guard !files.isEmpty else { return ControllerResult(message: "No matching files\(place(request)).", success: true, verification: .verified) }
            show(files, request: request)
            let count = files.count >= 100 ? "Over 100 files match" : files.count == 1 ? "Found 1 file" : "Found \(files.count) files"
            return ControllerResult(message: "\(count)\(place(request)).\n\(Self.list(files))", success: true, verification: .verified)
        }
    }

    /// Opens a file for "open resume". The name must start the file's own
    /// name, because the user may have meant an app. Nil means no such file.
    func open(named name: String) async -> ControllerResult? {
        guard case .success(let files) = await find(LocalSearchRequest(query: name)),
              let file = files.first(where: { Self.starts($0.name, with: name) }) else { return nil }
        return await act(FileTask(operation: .open, request: LocalSearchRequest(query: name)), on: [file.url])
    }

    static func starts(_ file: String, with name: String) -> Bool {
        func words(_ text: String) -> [Substring] { text.lowercased().split { !$0.isLetter && !$0.isNumber } }
        let wanted = words(name)
        return !wanted.isEmpty && words(file).starts(with: wanted)
    }

    static func list(_ files: [FileSearchResult]) -> String {
        files.prefix(5).enumerated().map { "\($0.offset + 1). \($0.element.name) — \($0.element.url.deletingLastPathComponent().lastPathComponent)" }
            .joined(separator: "\n") + (files.count > 5 ? "\n…and \(files.count - 5) more" : "")
    }

    // MARK: - Finding

    private func find(_ request: LocalSearchRequest) async -> Result<[FileSearchResult], Error> {
        do {
            var roots: [URL]
            do { roots = try search.locations.resolve(request.scopes) }
            catch { roots = try await folders(named: request.scopes, original: error) }
            if roots.isEmpty { roots = [home] }
            let result = await search.search(request, showsResults: false, roots: roots)
            try Task.checkCancellation()
            guard search.draft == request else { throw CancellationError() }
            guard result.success || !search.results.isEmpty else { throw SearchError.location(result.message) }
            search.keep { Self.isPersonal($0.url, home: home) }
            return .success(search.results)
        } catch is CancellationError { return .failure(SearchError.location("Search cancelled."))
        } catch { return .failure(error) }
    }

    /// "The college folder" may be anywhere, so ask Spotlight for it by name.
    private func folders(named scopes: [String], original: Error) async throws -> [URL] {
        var found: [URL] = []
        for scope in scopes {
            if let known = try? search.locations.resolve([scope]) { found += known; continue }
            let matches = try await search.engine.search(LocalSearchRequest(query: scope, kind: .folder), roots: [home]).results
                .filter { Self.isPersonal($0.url, home: home) }
            let exact = matches.filter { FileSearchLocationStore.normalize($0.name) == FileSearchLocationStore.normalize(scope) }
            guard !exact.isEmpty else { throw original }
            found += exact.prefix(8).map(\.url)
        }
        return found
    }

    private func place(_ request: LocalSearchRequest) -> String {
        request.scopes.isEmpty ? "" : " in \(request.scopes.map { $0.capitalized }.joined(separator: " or "))"
    }

    // MARK: - Acting

    private func act(_ task: FileTask, on urls: [URL]) async -> ControllerResult {
        guard let first = urls.first else { return ControllerResult(message: "Select a file in Finder first.", success: false) }
        let name = urls.count == 1 ? "‘\(first.lastPathComponent)’" : "\(urls.count) items"
        switch task.operation {
        case .open:
            let folder = (try? first.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if folder { return openFile(first) ? opened(name) : ControllerResult(message: "macOS couldn’t open \(name).", success: false) }
            guard let index = search.results.firstIndex(where: { $0.url == first }) else { return ControllerResult(message: "\(name) is no longer available.", success: false) }
            // The shared path refuses scripts and apps found by a file search.
            return search.act(FileResultSelection(operation: .open, index: index + 1))
        case .reveal:
            if search.presentsUI { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            return ControllerResult(message: "Showing \(name) in Finder.", success: true)
        case .trash:
            guard await ActionConfirmation.shared.ask("Move \(name) to the Trash?", detail: Self.location(first, home: home), action: "Move to Trash") else {
                return ControllerResult(message: "Kept \(name).", success: false)
            }
            do {
                var trashed: [(now: URL, before: URL)] = []
                defer { if !trashed.isEmpty { UndoJournal.shared.moved(trashed, "moving \(name) to the Trash") } }
                for url in urls {
                    var place: NSURL?
                    try FileManager.default.trashItem(at: url, resultingItemURL: &place)
                    if let place { trashed.append((place as URL, url)) }
                }
                return ControllerResult(message: "Moved \(name) to the Trash. You can still put it back.", success: true, verification: .verified)
            } catch { return ControllerResult(message: "Couldn’t move \(name) to the Trash: \(error.localizedDescription)", success: false) }
        case .move:
            do {
                guard let folder = try search.locations.resolve([task.destination]).first else { throw SearchError.unavailable }
                for url in urls {
                    let target = folder.appendingPathComponent(url.lastPathComponent)
                    if target.standardizedFileURL == url.standardizedFileURL {
                        return ControllerResult(message: "\(name) is already in \(folder.lastPathComponent).", success: true, verification: .verified)
                    }
                    guard !FileManager.default.fileExists(atPath: target.path) else {
                        return ControllerResult(message: "\(folder.lastPathComponent) already has a file named ‘\(url.lastPathComponent)’, so I left both alone.", success: false)
                    }
                }
                var moved: [(now: URL, before: URL)] = []
                defer { if !moved.isEmpty { UndoJournal.shared.moved(moved, "moving \(name)") } }
                for url in urls {
                    let target = folder.appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.moveItem(at: url, to: target)
                    moved.append((target, url))
                }
                return ControllerResult(message: "Moved \(name) to \(folder.lastPathComponent).", success: true, verification: .verified)
            } catch { return ControllerResult(message: "Couldn’t move \(name): \(error.localizedDescription)", success: false) }
        }
    }

    private func opened(_ name: String) -> ControllerResult { ControllerResult(message: "Opened \(name).", success: true) }

    static func location(_ url: URL, home: URL) -> String {
        let folder = url.deletingLastPathComponent().path
        return "In " + (folder.hasPrefix(home.path) ? "~" + folder.dropFirst(home.path.count) : folder)
    }

    // MARK: - Finder

    static let selectionScript = """
    tell application "Finder"
        set picked to (get selection)
        set output to ""
        repeat with selectedItem in picked
            set output to output & POSIX path of (selectedItem as alias) & "//" & linefeed
        end repeat
        return output & (count of picked)
    end tell
    """

    static func selection() async throws -> [URL] {
        guard let urls = parseSelection(try await MacScript.run(selectionScript)) else {
            throw SearchError.location("I couldn’t read the Finder selection.")
        }
        return urls
    }

    /// No path contains "//", so names with spaces or line breaks survive.
    static func parseSelection(_ output: String) -> [URL]? {
        var parts = output.components(separatedBy: "//\n")
        guard let count = parts.popLast().flatMap(Int.init), count == parts.count, parts.allSatisfy({ $0.hasPrefix("/") }) else { return nil }
        return parts.map { URL(fileURLWithPath: $0) }
    }

    private func performOnSelection(_ task: FileTask) async -> ControllerResult {
        do {
            let urls = try await Self.selection()
            guard !urls.isEmpty else { return ControllerResult(message: "Select a file in Finder first.", success: false) }
            return await act(task, on: urls)
        } catch { return ControllerResult(message: error.localizedDescription, success: false) }
    }

    static func rename(to spoken: String) async -> ControllerResult {
        do {
            let urls = try await selection()
            guard urls.count == 1, let url = urls.first else {
                return ControllerResult(message: urls.isEmpty ? "Select a file in Finder first." : "Select just one file to rename.", success: false)
            }
            let name = newName(spoken, for: url)
            guard let name else { return ControllerResult(message: "That name can’t be used for a file.", success: false) }
            let target = url.deletingLastPathComponent().appendingPathComponent(name)
            // Changing only capitals is the same file on most Macs.
            guard target.path.lowercased() == url.path.lowercased() || !FileManager.default.fileExists(atPath: target.path) else {
                return ControllerResult(message: "This folder already has ‘\(name)’.", success: false)
            }
            try FileManager.default.moveItem(at: url, to: target)
            UndoJournal.shared.moved([(target, url)], "renaming ‘\(url.lastPathComponent)’")
            return ControllerResult(message: "Renamed ‘\(url.lastPathComponent)’ to ‘\(name)’.", success: true, verification: .verified)
        } catch { return ControllerResult(message: error.localizedDescription, success: false) }
    }

    /// Keeps the file's extension unless a new one was spoken.
    static func newName(_ spoken: String, for url: URL) -> String? {
        let name = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"), !name.contains("\0") else { return nil }
        let ending = url.pathExtension
        return ending.isEmpty || !(name as NSString).pathExtension.isEmpty ? name : "\(name).\(ending)"
    }

    /// Files from one folder are selected there. Anything wider opens as a
    /// Finder search, which stays live and can be sorted or refined.
    private func show(_ files: [FileSearchResult], request: LocalSearchRequest) {
        guard search.presentsUI else { return }
        let folders = Set(files.map { $0.url.deletingLastPathComponent().path })
        if folders.count == 1, files.count <= 30 {
            NSWorkspace.shared.activateFileViewerSelecting(files.map(\.url))
            return
        }
        guard let saved = try? Self.savedSearch(request, roots: (try? search.locations.resolve(request.scopes)).flatMap { $0.isEmpty ? nil : $0 } ?? [home]),
              NSWorkspace.shared.open(saved) else {
            NSWorkspace.shared.activateFileViewerSelecting(files.prefix(1).map(\.url))
            return
        }
    }

    static func savedSearch(_ request: LocalSearchRequest, roots: [URL], now: Date = Date(), directory: URL? = nil) throws -> URL {
        let folder = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Jarvis/Searches", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for url in old where url.pathExtension == "savedSearch" {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(date) > 86_400 { try? FileManager.default.removeItem(at: url) }
        }
        let query = request.finderQuery(now: now)
        let scopes = roots.map(\.path)
        let values: [String: Any] = [
            "CompatibleVersion": 1, "RawQuery": query,
            "RawQueryDict": ["FinderFilesOnly": true, "UserFilesOnly": true, "RawQuery": query, "SearchScopes": scopes],
            "SearchCriteria": ["CurrentFolderPath": scopes, "FXScopeArrayOfPaths": scopes],
        ]
        var title = FileTask(operation: .open, request: request).subject.filter { !"‘’/:".contains($0) }
        title = title.prefix(1).uppercased() + title.dropFirst().prefix(60)
        let url = folder.appendingPathComponent("\(title).savedSearch")
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: url, options: .atomic)
        return url
    }
}

extension LocalSearchRequest {
    /// The same filters as `predicate`, in the text form Finder stores.
    func finderQuery(now: Date = Date(), calendar: Calendar = .current) -> String {
        func literal(_ text: String) -> String { text.reduce(into: "") { if "\"\\*?".contains($1) { $0.append("\\") }; $0.append($1) } }
        var terms: [String] = []
        if mode == .content {
            terms += query.split(whereSeparator: \.isWhitespace).map { "(kMDItemTextContent == \"*\(literal(String($0)))*\"cd)" }
        } else {
            terms += nameTokens.map { words in "(" + words.map { "kMDItemFSName == \"*\(literal($0))*\"cd" }.joined(separator: " || ") + ")" }
        }
        if !kind.contentTypes.isEmpty {
            terms.append("(" + kind.contentTypes.map { "kMDItemContentTypeTree == \"\($0)\"" }.joined(separator: " || ") + ")")
        } else { terms.append("(kMDItemContentType != \"public.folder\")") }
        if let interval = date.interval(now: now, calendar: calendar) {
            let field = added ? "kMDItemDateAdded" : "kMDItemFSContentChangeDate"
            let format = ISO8601DateFormatter()
            terms.append("(\(field) >= $time.iso(\(format.string(from: interval.start))) && \(field) < $time.iso(\(format.string(from: interval.end))))")
        }
        if minimumBytes > 0 { terms.append("(kMDItemFSSize >= \(minimumBytes))") }
        if maximumBytes > 0 { terms.append("(kMDItemFSSize <= \(maximumBytes))") }
        return terms.joined(separator: " && ")
    }
}
