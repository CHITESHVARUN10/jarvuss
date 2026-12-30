import Foundation

enum RuntimeConfiguration {
    static var dataDirectory: URL {
        ProcessInfo.processInfo.environment["JARVIS_DATA_DIR"]
            .map { URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Jarvis", isDirectory: true)
    }
}
