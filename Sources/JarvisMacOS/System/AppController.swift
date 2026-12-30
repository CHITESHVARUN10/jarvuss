import Foundation
import AppKit

final class AppController {
    /// LaunchServices completes this request when it can return the opened
    /// app. Keep the CLI path for names the workspace cannot resolve by URL.
    func openAndWaitForLaunch(appName: String) async -> ControllerResult {
        let name = AppAliasResolver.resolveSpoken(appName)
        guard !Task.isCancelled else { return ControllerResult(message: "App launch cancelled.", success: false) }
        if let url = Self.applicationURL(name) {
            do {
                let (finished, terminated) = try await Self.launch(url)
                try Task.checkCancellation()
                // The Applications view belongs to Spotlight, so its app is gone at once.
                if terminated, url.lastPathComponent != "Apps.app" {
                    return ControllerResult(message: "\(name) exited during launch.", success: false)
                }
                return ControllerResult(message: "Opened \(name).", success: true,
                                        verification: finished ? .verified : .unavailable)
            } catch is CancellationError {
                return ControllerResult(message: "App launch cancelled.", success: false)
            } catch {
                return ControllerResult(message: "Failed to open \(name): \(error.localizedDescription)", success: false)
            }
        }
        let result = openResult(appName: appName)
        return ControllerResult(message: result.message, success: result.success,
                                verification: .unavailable)
    }

    @MainActor
    private static func launch(_ url: URL) async throws -> (finished: Bool, terminated: Bool) {
        let reply = LaunchReply()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                reply.continuation = continuation
                reply.deadline = Task {
                    do { try await Task.sleep(for: .seconds(10)) }
                    catch { return }
                    reply.finish(.failure(URLError(.timedOut)))
                }
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { app, error in
                    let result = app.map { ($0.isFinishedLaunching, $0.isTerminated) }
                    let failure = error ?? URLError(.cannotOpenFile)
                    Task { @MainActor in
                        if let result { reply.finish(.success(result)) }
                        else { reply.finish(.failure(failure)) }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in reply.finish(.failure(CancellationError())) }
        }
    }

    @MainActor
    private final class LaunchReply {
        var continuation: CheckedContinuation<(finished: Bool, terminated: Bool), Error>?
        var deadline: Task<Void, Never>?

        func finish(_ result: Result<(finished: Bool, terminated: Bool), Error>) {
            guard let continuation else { return }
            self.continuation = nil
            deadline?.cancel()
            deadline = nil
            continuation.resume(with: result)
        }
    }

    static func applicationURL(_ name: String) -> URL? {
        let workspace = NSWorkspace.shared
        return workspace.urlForApplication(withBundleIdentifier: name)
            ?? workspace.fullPath(forApplication: name).map { URL(fileURLWithPath: $0) }
            ?? installed(named: name)
    }

    /// Spoken names leave out punctuation, spacing and endings such as "(Beta)".
    private static func installed(named name: String) -> URL? {
        let apps = installedApps()
        guard let index = closest(to: name, in: apps.map { $0.deletingPathExtension().lastPathComponent }) else { return nil }
        return apps[index]
    }

    /// Installed apps whose name starts with what was said, for "did you mean".
    static func similar(to name: String) -> [String] {
        let wanted = plainName(name)
        guard wanted.count >= 2 else { return [] }
        return Array(installedApps().map { $0.deletingPathExtension().lastPathComponent }.filter { plainName($0).hasPrefix(wanted) }.sorted().prefix(4))
    }

    private static func installedApps() -> [URL] {
        let files = FileManager.default, home = files.homeDirectoryForCurrentUser.path
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", home + "/Applications"]
        return folders.flatMap { folder in
            ((try? files.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".app") }.map { URL(fileURLWithPath: folder + "/" + $0) }
        }
    }

    /// The one name that fits, or nil when none or several do.
    static func closest(to spoken: String, in names: [String]) -> Int? {
        let wanted = plainName(spoken)
        guard wanted.count >= 2 else { return nil }
        for fits in [{ plainName($0) == wanted }, { shortName($0) == shortName(spoken) }] as [(String) -> Bool] {
            let found = names.indices.filter { fits(names[$0]) }
            if !found.isEmpty { return found.count == 1 ? found[0] : nil }
        }
        // "Visual Studio" for Visual Studio Code. One word is too little to go on.
        guard spoken.split(separator: " ").count > 1 else { return nil }
        let found = names.indices.filter { plainName(names[$0]).hasPrefix(wanted) }
        return found.count == 1 ? found[0] : nil
    }

    private static func plainName(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    private static func shortName(_ name: String) -> String {
        plainName(name.replacingOccurrences(of: #"(?i)\s*(\([^)]*\)|\b(beta|alpha|nightly|canary|preview|app|desktop|browser)\b)"#, with: "", options: .regularExpression))
    }

    /// Structured result: success comes from the process exit, not from
    /// sniffing the message text (an app named "ErrorLog" must not read
    /// as a failure). The String wrappers below preserve the old API.
    func openResult(appName: String) -> (message: String, success: Bool) {
        let normalized = AppAliasResolver.resolveSpoken(appName)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", normalized]

        do {
            let exited = try process.runWithTimeout(10)
            if !exited {
                return ("Failed to open \(normalized) — it is taking too long.", false)
            }
            if process.terminationStatus == 0 {
                return ("Opened \(normalized).", true)
            }
            return ("Failed to open \(normalized).", false)
        } catch {
            return ("Error opening app: \(error.localizedDescription)", false)
        }
    }

    /// Asks an app to quit and reports what happened to it. A reply to the quit
    /// request proves nothing: WhatsApp closes its window at once, never answers,
    /// and exits about 20 seconds later.
    @MainActor
    func close(appName: String) async -> ControllerResult {
        let name = AppAliasResolver.resolveSpoken(appName)
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            Self.matchesApp(name, name: $0.localizedName, bundleURL: $0.bundleURL, identifier: $0.bundleIdentifier)
        }) else {
            return Self.applicationURL(name) == nil
                ? ControllerResult(message: "Could not find \(name).", success: false)
                : ControllerResult(message: "\(name) is already closed.", success: true, verification: .verified)
        }
        let process = app.processIdentifier
        var progress = QuitProgress(hadWindows: Self.windowCount(process) > 0)
        guard app.terminate() || app.isTerminated else {
            return ControllerResult(message: "macOS did not let Jarvis close \(name).", success: false)
        }
        let started = ContinuousClock.now
        while true {
            let waited = started.duration(to: .now)
            switch progress.observe(exited: app.isTerminated, windows: Self.windowCount(process), after: waited) {
            case .waiting: break
            case .closed: return ControllerResult(message: "Closed \(name).", success: true, verification: .verified)
            case .closing: return ControllerResult(message: "\(name) is closing in the background.", success: true)
            case .blocked:
                return ControllerResult(message: "\(name) is still open. It may be waiting for you to save or confirm something.", success: false)
            }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return ControllerResult(message: "Stopped waiting for \(name) to close.", success: false) }
        }
    }

    /// Decides when a quit request has succeeded.
    struct QuitProgress {
        enum Outcome { case waiting, closed, closing, blocked }
        let hadWindows: Bool
        private var clearedAt: Duration?

        init(hadWindows: Bool) { self.hadWindows = hadWindows }

        mutating func observe(exited: Bool, windows: Int, after elapsed: Duration) -> Outcome {
            if exited { return .closed }
            if windows > 0 {
                clearedAt = nil
                return elapsed >= .seconds(6) ? .blocked : .waiting
            }
            let cleared = clearedAt ?? elapsed
            clearedAt = cleared
            // A save prompt can replace the window, so wait for it to stay gone.
            if hadWindows { return elapsed - cleared >= .milliseconds(500) ? .closed : .waiting }
            return elapsed >= .seconds(3) ? .closing : .waiting
        }
    }

    private static func windowCount(_ process: pid_t) -> Int {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.count {
            $0[kCGWindowOwnerPID as String] as? pid_t == process && $0[kCGWindowLayer as String] as? Int == 0
        }
    }

    static func matchesApp(_ query: String, name: String?, bundleURL: URL?, identifier: String?) -> Bool {
        [name, bundleURL?.deletingPathExtension().lastPathComponent, identifier]
            .compactMap { $0 }.contains { $0.caseInsensitiveCompare(query) == .orderedSame }
            || name.map { !shortName(query).isEmpty && shortName($0) == shortName(query) } == true
    }

    func open(appName: String) -> String {
        openResult(appName: appName).message
    }

}

/// Rust owns the alias table and fuzzy policy in both pipeline modes.
/// Swift retains only the native application-launch adapter.
enum AppAliasResolver {
    static func resolve(_ name: String) -> String { coreResolveAppName(name: name) }
    static func knownAppName(_ input: String) -> String? { coreKnownAppName(name: input) }
    static func resolveSpoken(_ name: String) -> String { coreResolveApp(name: name) }
}
