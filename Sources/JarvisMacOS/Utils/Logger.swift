import Foundation

/// For lines that can contain what the user said or asked for. They reach the
/// saved session log, so "Save what Jarvis hears" turns them off.
func logWords(_ format: String, _ values: CVarArg...) {
    guard RuntimeConfiguration.savesRequests else { return }
    withVaList(values) { NSLogv(format, $0) }
}

final class Logger {
    private let fileManager = Foundation.FileManager.default
    private let logURL: URL
    private let usesDefaultPath: Bool

    init(logURL: URL? = nil) {
        usesDefaultPath = logURL == nil
        let support = logURL?.deletingLastPathComponent() ?? RuntimeConfiguration.dataDirectory
            .appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.logURL = logURL ?? support.appendingPathComponent("commands.log")
        if let size = (try? fileManager.attributesOfItem(atPath: self.logURL.path))?[.size] as? Int, size > 5_000_000 {
            let previous = support.appendingPathComponent("commands.previous.log")
            try? fileManager.removeItem(at: previous)
            try? fileManager.moveItem(at: self.logURL, to: previous)
        }
        if !fileManager.fileExists(atPath: self.logURL.path) {
            fileManager.createFile(atPath: self.logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
    }

    @discardableResult
    func log(event: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = formatter.string(from: Date())
        // Queue and speech diagnostics may wrap a note in other text.
        let privateNote = event.range(of: #"(?i)\b(remember for|in [^,\n]{1,64},? always) "#, options: .regularExpression) != nil
        let safe = privateNote ? "(app note left out)" : Self.entersSecret(event) ? "(a request to enter a password was left out)" : event
        let line = "[\(timestamp)] \(safe)"
        let persisted = line + "\n"
        // Standard output is saved with the crash reports, so it follows the switch too.
        guard !usesDefaultPath || RuntimeConfiguration.savesRequests else { return line }

        print(line)

        guard let data = persisted.data(using: .utf8) else { return line }

        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }

        return line
    }

    /// "Type hunter42 in the password field", in any order.
    static func entersSecret(_ text: String) -> Bool {
        text.range(of: #"(?i)\b(type|enter|write|put|fill|paste)\b.*\b(password|passcode|passphrase|pin code|verification code|card number|cvv)\b"#, options: .regularExpression) != nil
            || givesCode(text)
    }

    /// "The code is 4 8 2 9", in digits or words. Jarvis can enter it, but never writes it down.
    static func givesCode(_ text: String) -> Bool {
        let digits = #"(?:(?:\d|\b(?:zero|oh|one|two|three|four|five|six|seven|eight|nine|ten|double|triple)\b)[\s,.-]*){4,}"#, name = #"\b(?:o ?t ?p|one[ -]?time \w+|code|passcode)\b"#
        return text.range(of: "(?i)\(name).{0,30}?\(digits)|\(digits).{0,30}?\(name)", options: .regularExpression) != nil
    }

    /// Narrower than the log filter, because this one refuses the request.
    static func givesSecret(_ text: String) -> Bool {
        let secret = #"(password|passcode|passphrase|card number|cvv)"#
        return text.range(of: #"(?i)\b(type|enter|write|put|fill|paste)\b.*\b(in|into|on)\b (?:\w+ ){0,2}"# + secret + #"\b|\b(type|enter) (in )?(my|the) "# + secret + #"\b"#,
                          options: .regularExpression) != nil
    }

    func log(command: String) {
        _ = log(event: "COMMAND: \(command)")
    }
}
