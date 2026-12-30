import Foundation

/// Finds a folder by its spoken name: "D Drive" is the folder called "D-drive".
enum FolderFinder {
    static func find(_ spoken: String, in places: [URL] = places) -> URL? {
        let full = squash(spoken), short = squash(spoken.replacingOccurrences(of: #"(?i) (folder|drive|directory|disk)$"#, with: "", options: .regularExpression))
        guard full.count > 1 else { return nil }
        let folders = places.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [] }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true && $0.pathExtension != "app" }
        for name in [full, short] where name.count > 1 {
            let found = folders.filter { squash($0.lastPathComponent) == name }
            if found.count == 1 { return found[0] }
        }
        return nil
    }

    /// The home folder and connected drives. Looking in others could open a permission question.
    static var places: [URL] { [FileManager.default.homeDirectoryForCurrentUser, URL(fileURLWithPath: "/Volumes")] }

    private static func squash(_ text: String) -> String { text.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber } }
}
