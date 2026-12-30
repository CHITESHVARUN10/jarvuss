import Foundation

/// Runs fixed AppleScript. Spoken words are never placed in the script text.
enum MacScript {
    @discardableResult
    static func run(_ script: String, timeout: TimeInterval = 20) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let output = try await process.runCapturingOutputAsync(timeout: timeout)
        guard output.status == 0 else {
            if output.stderr.contains("-1743") {
                throw SearchError.location("Allow Jarvis to control \(["System Events", "Spotify"].first(where: script.contains) ?? "Finder") in System Settings → Privacy & Security → Automation.")
            }
            throw SearchError.location(output.stderr.isEmpty ? "macOS didn’t complete that." : output.stderr)
        }
        return output.stdout
    }
}
