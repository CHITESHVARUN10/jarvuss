import Foundation
import Combine

@MainActor
final class AppNotes: ObservableObject {
    struct Note: Codable, Equatable {
        let app: String
        let text: String
    }

    @Published private(set) var notes: [Note] = []
    private let file: URL?

    init(file: URL? = nil) {
        self.file = file
        guard let file, let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([Note].self, from: data) else { return }
        for note in saved where valid(note) && matching(note.app).count < 5 { notes.append(note) }
    }

    nonisolated static func command(_ text: String) -> DesktopCommand? {
        guard case .desktop(let command)? = corePersonalCommand(raw: text).flatMap(RustPipeline.map),
              [.noteAdd, .noteList, .noteForget].contains(command.op) else { return nil }
        return command
    }

    private func valid(_ note: Note) -> Bool {
        !note.app.isEmpty && note.app.count <= 64 && note.app.contains(where: \.isLetter)
            && !note.text.isEmpty && note.text.count <= 200
            && !ControlTools.sensitive(note.app + " " + note.text) && !ControlTools.showsSecret(note.text)
            && !note.app.contains(where: \.isNewline) && !note.text.contains(where: \.isNewline)
    }

    private func matching(_ app: String) -> [Note] {
        notes.filter { $0.app.caseInsensitiveCompare(app) == .orderedSame }
    }

    func preferences(front: String?, request: String) -> [String] {
        notes.compactMap { note in
            let pattern = #"(?i)(?<![\p{L}\p{N}_])"# + NSRegularExpression.escapedPattern(for: note.app) + #"(?![\p{L}\p{N}_])"#
            guard front?.caseInsensitiveCompare(note.app) == .orderedSame ||
                    request.range(of: pattern, options: .regularExpression) != nil else { return nil }
            return "\(note.app) — \(note.text)"
        }
    }

    func perform(_ command: DesktopCommand) -> ControllerResult {
        let app = (command.op == .noteAdd ? command.place : command.target).trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = matching(app)
        switch command.op {
        case .noteList:
            let list = existing.map(\.text).joined(separator: "\n")
            return ControllerResult(message: list.isEmpty ? "No notes for \(app)." : "\(app)\n\(list)", success: true, verification: .verified)
        case .noteForget:
            return remove(app: app)
        default:
            let note = Note(app: existing.first?.app ?? app, text: command.target.trimmingCharacters(in: .whitespacesAndNewlines))
            guard valid(note) else { return ControllerResult(message: "Use an app name and a note of up to 200 characters without passwords or keys.", success: false) }
            guard existing.count < 5 else { return ControllerResult(message: "Remove a note first. Each app can have five.", success: false) }
            guard !existing.contains(note) else { return ControllerResult(message: "That note is already saved.", success: false) }
            return save(notes + [note], message: "Saved a note for \(app).")
        }
    }

    func remove(app: String, text: String? = nil) -> ControllerResult {
        let remaining = notes.filter { $0.app.caseInsensitiveCompare(app) != .orderedSame || (text != nil && text != $0.text) }
        guard remaining.count < notes.count else { return ControllerResult(message: "No matching note for \(app).", success: false) }
        return save(remaining, message: text == nil ? "Forgot the notes for \(app)." : "Removed the note.")
    }

    private func save(_ updated: [Note], message: String) -> ControllerResult {
        if let file {
            do {
                let folder = file.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // Create the temporary file privately before writing any text.
                var path = Array(folder.appendingPathComponent(".notes.XXXXXX").path.utf8CString)
                let fd = mkstemp(&path)
                guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
                defer { close(fd); unlink(path) }
                try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: JSONEncoder().encode(updated))
                guard rename(path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            } catch {
                return ControllerResult(message: "Couldn’t save app notes.", success: false)
            }
        }
        notes = updated
        return ControllerResult(message: message, success: true, verification: .verified)
    }
}
