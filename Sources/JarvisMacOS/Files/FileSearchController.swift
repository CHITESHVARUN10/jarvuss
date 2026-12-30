import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct FilePreviewTarget: Identifiable {
    var id: String { url.path }
    let url: URL
}

@MainActor
final class FileSearchController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = FileSearchController()
    @Published var draft = LocalSearchRequest()
    @Published private(set) var results: [FileSearchResult] = []
    @Published private(set) var searching = false
    @Published private(set) var status = ""
    @Published var selectedID: String?
    @Published var preview: FilePreviewTarget? {
        didSet { updatePreviewWindow() }
    }
    @Published private(set) var hasContext = false
    let engine: FileSearching
    let locations: FileSearchLocationStore
    let presentsUI: Bool
    /// The last search saw every match, so a single result really is the only one.
    private(set) var isComplete = false
    private let openFile: (URL) -> Bool
    private let revealFile: (URL) -> Void
    let now: () -> Date
    private var contextDate: Date?
    private var generation = UUID()
    private var task: Task<FileSearchSnapshot, Error>?
    private var panel: NSPanel?
    private var previewPanel: NSPanel?
    var presentResultsInDesktop: (() -> Bool)?
    private var fileWindowObserver: AnyCancellable?
    private var fileWebView: DesktopWebView?
    private var fileWindowReady = false

    init(engine: FileSearching? = nil, locations: FileSearchLocationStore? = nil,
         presentsUI: Bool = true, openFile: ((URL) -> Bool)? = nil,
         revealFile: ((URL) -> Void)? = nil, now: @escaping () -> Date = Date.init) {
        self.engine = engine ?? SpotlightFileSearch(); self.locations = locations ?? .shared; self.presentsUI = presentsUI; self.now = now
        self.openFile = openFile ?? { NSWorkspace.shared.open($0) }
        self.revealFile = revealFile ?? { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    }

    @discardableResult
    func search(_ request: LocalSearchRequest, showsResults: Bool = true, roots chosen: [URL]? = nil) async -> ControllerResult {
        task?.cancel()
        let id = UUID(); generation = id
        let started = Date()
        CrashDiagnostics.shared.record("file_search_started", fields: ["id": id.uuidString, "kind": request.kind.rawValue,
            "mode": request.mode.rawValue, "date": request.date.rawValue, "scope_count": String(request.scopes.count),
            "query_characters": String(request.query.count)])
        isComplete = false; draft = request; results = []; selectedID = nil; preview = nil
        hasContext = true; contextDate = nil; searching = true
        status = "Searching your files…"
        if showsResults { presentResults() }
        defer { if generation == id { searching = false; task = nil } }
        do {
            let roots = try chosen ?? locations.resolve(request.scopes)
            let engine = self.engine
            let work = Task { try await engine.search(request, roots: roots) }
            task = work
            let snapshot = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: { work.cancel() }
            guard generation == id, !Task.isCancelled else { throw CancellationError() }
            results = snapshot.results
            isComplete = !snapshot.timedOut && !snapshot.limited
            selectedID = results.first?.id
            contextDate = now()
            let noun = results.count == 1 ? "result" : "results"
            status = snapshot.timedOut ? "Search timed out. Showing \(results.count) results collected so far; try a narrower search."
                : snapshot.limited ? "Showing the first \(results.count) results. Refine your search to see other matches."
                : results.isEmpty ? "No matching files. Check the location, search words, and folder access. Document contents also require Spotlight indexing."
                : "\(results.count) \(noun). Select a file, or say ‘open the second one’ with ⌘⇧A."
            CrashDiagnostics.shared.record("file_search_finished", fields: ["id": id.uuidString, "results": String(results.count),
                "timed_out": String(snapshot.timedOut), "milliseconds": String(Int(Date().timeIntervalSince(started) * 1000))])
            return ControllerResult(message: status, success: !snapshot.timedOut)
        } catch {
            guard generation == id else { return ControllerResult(message: "Search replaced by a newer request.", success: false) }
            status = error is CancellationError ? "Search cancelled." : error.localizedDescription
            CrashDiagnostics.shared.record("file_search_failed", fields: ["id": id.uuidString,
                "error_domain": (error as NSError).domain, "error_code": String((error as NSError).code)])
            return ControllerResult(message: status, success: false)
        }
    }

    @discardableResult
    /// A file is a document, never a route to running a script or app. Terminal
    /// settings and link files can start a command too.
    nonisolated static func runsCode(_ url: URL) -> Bool {
        let endings: Set<String> = ["app", "command", "tool", "sh", "bash", "zsh", "fish", "scpt", "scptd", "applescript", "workflow", "action", "shortcut",
                                    "terminal", "jar", "webloc", "url", "inetloc", "fileloc"]
        let url = url.resolvingSymlinksInPath()
        let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        return endings.contains(url.pathExtension.lowercased()) || [.executable, .application, .script].contains { type?.conforms(to: $0) == true }
    }

    func act(_ selection: FileResultSelection) -> ControllerResult {
        guard (0...100).contains(selection.index) else { return fail("Choose a numbered result from this list.") }
        guard hasContext, !searching, let contextDate, now().timeIntervalSince(contextDate) < 600 else {
            return fail("Find a file first. File selections expire after 10 minutes or when the results window is closed.")
        }
        let target: FileSearchResult?
        if selection.index == 0 { target = results.first { $0.id == selectedID } }
        else { target = results.indices.contains(selection.index - 1) ? results[selection.index - 1] : nil }
        guard let target else { return fail("That result is not in this list. Choose one of the numbered files.") }
        guard FileManager.default.fileExists(atPath: target.url.path) else {
            return fail("‘\(target.name)’ is no longer available. Connect its drive or search again.")
        }
        selectedID = target.id
        switch selection.operation {
        case .open:
            guard !Self.runsCode(target.url) else {
                return fail("Use Preview or Show in Finder for executable files and shortcuts.")
            }
            guard openFile(target.url) else { return fail("macOS could not open ‘\(target.name)’. Try Preview or Show in Finder.") }
            close()
            status = "Opened \(target.name)."
        case .preview:
            presentResults()
            preview = FilePreviewTarget(url: target.url)
            status = "Previewing \(target.name)."
        case .reveal:
            revealFile(target.url)
            status = "Showing \(target.name) in Finder."
        }
        return ControllerResult(message: status, success: true, verification: .verified)
    }

    /// Drops results a caller doesn't want, so "the second one" matches what it listed.
    func keep(_ wanted: (FileSearchResult) -> Bool) {
        results = results.filter(wanted)
        selectedID = results.first?.id
    }

    func cancel() {
        generation = UUID(); task?.cancel(); task = nil; searching = false
        status = "Search cancelled."
    }

    func close() {
        cancel(); hasContext = false; contextDate = nil; results = []; selectedID = nil; preview = nil
        panel?.orderOut(nil)
    }

    func dismissPreview() { preview = nil }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === previewPanel { dismissPreview() }
        else { close() }
    }

    private func updatePreviewWindow() {
        guard presentsUI else { return }
        guard let preview else {
            previewPanel?.orderOut(nil)
            previewPanel?.contentView = nil
            return
        }
        let preferred = previewPanel?.frame.size ?? NSSize(width: 860, height: 680)
        if previewPanel == nil {
            let window = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.becomesKeyOnlyIfNeeded = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.delegate = self
            previewPanel = window
        }
        guard let window = previewPanel, let screen = panel?.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        window.title = "Jarvis · Preview"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(NoirPalette.base)
        let frame = FileSearchWindowLayout.centeredPreview(in: screen.visibleFrame, preferred: preferred)
        window.contentMinSize = NSSize(width: min(480, frame.width), height: min(360, frame.height))
        window.contentView = NSHostingView(rootView: FileSearchPreviewView(target: preview, onClose: { [weak self] in
            self?.dismissPreview()
        }).preferredColorScheme(.dark))
        window.setFrame(frame, display: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func fail(_ message: String) -> ControllerResult {
        status = message
        return ControllerResult(message: message, success: false)
    }

    private func presentResults() {
        guard presentsUI else { return }
        if panel?.isKeyWindow == true { present(); return }
        if presentResultsInDesktop?() == true { panel?.orderOut(nil) }
        else { present() }
    }

    func showAdvancedSearch() {
        present()
        panel?.makeKeyAndOrderFront(nil)
    }

    private func present() {
        guard presentsUI else { return }
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 560),
                styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
            window.title = "Jarvis · File search"
            window.titlebarAppearsTransparent = true
            window.backgroundColor = NSColor(NoirPalette.base)
            window.contentMinSize = NSSize(width: 660, height: 420)
            window.isReleasedWhenClosed = false; window.hidesOnDeactivate = false
            window.becomesKeyOnlyIfNeeded = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.delegate = self
            let web = DesktopWebView(document: "search-panel")
            web.handle = { [weak self] action, args in
                try await self?.handleDesktopSearch(action, args)
            }
            web.onLoad = { [weak self] in
                guard let self else { return }
                self.fileWindowReady = true
                self.initializeFilePanel()
            }
            window.contentView = web
            window.center()
            panel = window
            fileWebView = web
            fileWindowObserver = objectWillChange.debounce(for: .milliseconds(35), scheduler: DispatchQueue.main)
                .sink { [weak self] in
                    guard let self, self.fileWindowReady, self.panel?.isVisible == true else { return }
                    self.fileWebView?.deliver("search", self.desktopSearchValues)
                }
        }
        let visible = panel?.isVisible == true
        panel?.orderFrontRegardless()
        if fileWindowReady {
            if visible { fileWebView?.deliver("request", desktopDraft) }
            else { initializeFilePanel() }
        }
    }

    private func initializeFilePanel() {
        guard panel?.isVisible == true else { return }
        let standard = ["Downloads", "Desktop", "Documents"].map { ["name": $0, "path": $0] }
        let custom = locations.locations.map { ["name": $0.name, "path": $0.path] }
            + ProjectLocationStore.shared.locations.map { ["name": $0.name, "path": $0.url().path] }
        fileWebView?.deliver("appearance", AppAppearance.shared.desktopValues)
        fileWebView?.deliver("begin", ["request": desktopDraft, "result": desktopSearchValues,
                                      "controls": Self.desktopSearchControls, "scopes": standard + custom])
    }
}
