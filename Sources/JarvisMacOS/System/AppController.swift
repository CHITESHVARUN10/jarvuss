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
                if terminated {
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

    private static func applicationURL(_ name: String) -> URL? {
        let workspace = NSWorkspace.shared
        return workspace.urlForApplication(withBundleIdentifier: name)
            ?? workspace.fullPath(forApplication: name).map { URL(fileURLWithPath: $0) }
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
            try process.run()
            let exited = process.waitUntilExit(timeout: 10)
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

    func closeResult(appName: String) -> (message: String, success: Bool) {
        let normalized = AppAliasResolver.resolveSpoken(appName)
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            Self.matchesApp(normalized, name: $0.localizedName, bundleURL: $0.bundleURL, identifier: $0.bundleIdentifier)
        }) else {
            return Self.applicationURL(normalized) == nil
                ? ("Could not find \(normalized).", false)
                : ("\(normalized) is already closed.", true)
        }
        let target = NativeAppleEvents.Descriptor(processIdentifier: app.processIdentifier)
        do {
            _ = try NativeAppleEvents.send(NativeAppleEvents.event("aevt", "quit", target: target), timeout: 8)
            return ("Closed \(normalized).", true)
        } catch {
            let code = (error as NSError).code
            if code == -1712 || code == -128 {
                return ("Failed to close \(normalized). Check for a confirmation dialog.", false)
            }
            if code == -1743 {
                return ("Allow Jarvis to control \(normalized) in System Settings → Privacy & Security → Automation.", false)
            }
            return ("Failed to close \(normalized): \(error.localizedDescription)", false)
        }
    }

    static func matchesApp(_ query: String, name: String?, bundleURL: URL?, identifier: String?) -> Bool {
        [name, bundleURL?.deletingPathExtension().lastPathComponent, identifier]
            .compactMap { $0 }.contains { $0.caseInsensitiveCompare(query) == .orderedSame }
    }

    func open(appName: String) -> String {
        openResult(appName: appName).message
    }

    func close(appName: String) -> String {
        closeResult(appName: appName).message
    }
}

/// Rust owns the alias table and fuzzy policy in both pipeline modes.
/// Swift retains only the native application-launch adapter.
enum AppAliasResolver {
    static func resolve(_ name: String) -> String { coreResolveAppName(name: name) }
    static func knownAppName(_ input: String) -> String? { coreKnownAppName(name: input) }
    static func resolveSpoken(_ name: String) -> String { coreResolveApp(name: name) }
}
