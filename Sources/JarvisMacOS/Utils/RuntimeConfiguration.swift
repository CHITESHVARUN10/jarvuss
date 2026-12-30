import Foundation

enum RuntimeConfiguration {
    static var dataDirectory: URL {
        if let folder = testDirectory { return folder }
        return ProcessInfo.processInfo.environment["JARVIS_DATA_DIR"]
            .map { URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Jarvis", isDirectory: true)
    }

    static let savesRequestsKey = "jarvis.eventLogging.enabled"

    /// "Save what Jarvis hears" covers the history and every log on disk.
    static var savesRequests: Bool { UserDefaults.standard.object(forKey: savesRequestsKey) as? Bool ?? true }

    /// Unit tests write to a folder of their own, never to the user's logs. The
    /// Rust core reads the same variable.
    private static let testDirectory: URL? = {
        guard NSClassFromString("XCTestCase") != nil else { return nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-tests-\(getpid())", isDirectory: true)
        setenv("JARVIS_DATA_DIR", folder.path, 1)
        return folder
    }()

    /// The folder holds spoken words and settings, so other accounts on this Mac
    /// must not read it. Older versions left some files readable.
    static func protectData(in folder: URL = dataDirectory) {
        let files = FileManager.default, logs = folder.appendingPathComponent("logs", isDirectory: true)
        try? files.createDirectory(at: logs, withIntermediateDirectories: true)
        for directory in [folder, logs] {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            for file in (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
                where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
        }
    }
}
