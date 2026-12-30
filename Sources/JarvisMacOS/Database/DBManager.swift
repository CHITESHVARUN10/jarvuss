import Foundation
import SQLite3

/// Usage totals and spoken-command events in one SQLite file on this Mac.
/// All SQLite work runs on queue; the event switch uses stateLock.
final class DBManager: @unchecked Sendable {
    /// Nil in unit tests, so they never open the real database.
    static var defaultFile: URL? {
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        return RuntimeConfiguration.dataDirectory.appendingPathComponent("jarvis.sqlite")
    }

    private struct SQLiteFailure: Error, CustomStringConvertible { let description: String }

    private let file: URL?
    private let queue = DispatchQueue(label: "jarvis.database", qos: .utility)
    private let stateLock = NSLock()
    private var storedLoggingEnabled = true
    private var handle: OpaquePointer?

    /// A nil file turns storage off. Usage then stays in the recorder's buffer.
    init(file: URL? = DBManager.defaultFile) { self.file = file }

    deinit { sqlite3_close_v2(handle) }

    /// Controls saved transcripts only. Usage totals hold no spoken words.
    var loggingEnabled: Bool {
        get { stateLock.withLock { storedLoggingEnabled } }
        set { stateLock.withLock { storedLoggingEnabled = newValue } }
    }

    func saveEvent(
        eventType: String,
        transcript: String? = nil,
        targetPhrase: String? = nil,
        score: Double? = nil,
        matched: Bool? = nil,
        phraseIndex: Int? = nil,
        normalizedCommand: String? = nil,
        executionResult: String? = nil,
        metadata: [String: String]? = nil
    ) {
        guard loggingEnabled, file != nil else { return }
        let values: [Any?] = [
            Self.timestamp(), clean(eventType), clean(transcript), clean(targetPhrase), score,
            matched.map { $0 ? 1 : 0 }, phraseIndex, clean(normalizedCommand), clean(executionResult),
            metadataJSON(metadata)
        ]
        queue.async { [self] in
            do {
                try run("""
                    INSERT INTO jarvis_recognition_events (created_at, event_type, transcript, target_phrase, score,
                        matched, phrase_index, normalized_command, execution_result, metadata)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, values)
            } catch { NSLog("[Database] Could not save event: %@", "\(error)") }
        }
    }

    /// Adds each batch once. True only after the whole group is committed, so
    /// the recorder can safely remove it from its buffer or send it again.
    func upsertDailyStats(_ batches: [StatsBatch]) async -> Bool {
        guard !batches.isEmpty else { return true }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                do {
                    try run("BEGIN IMMEDIATE")
                    do {
                        for batch in batches { try add(batch) }
                        try run("COMMIT")
                    } catch {
                        try? run("ROLLBACK")
                        throw error
                    }
                    continuation.resume(returning: true)
                } catch {
                    if file != nil { NSLog("[Stats] Could not save usage: %@", "\(error)") }
                    continuation.resume(returning: false)
                }
            }
        }
    }

    func fetchDailyStats(sinceDays: Int) async -> [DayBucket] {
        guard file != nil else { return [] }
        let calendar = Calendar(identifier: .iso8601)
        let first = DayBucket.dayString(calendar.date(byAdding: .day, value: -sinceDays, to: Date()) ?? .distantPast)
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                var days: [DayBucket] = []
                do {
                    try run("""
                        SELECT day, talk_secs, sessions, chars_dictated, tokens_prompt_est, tokens_completion_est,
                               copies, commands_run, commands_failed, time_saved_secs
                        FROM jarvis_usage_stats WHERE day >= ? ORDER BY day
                        """, [first]) { row in
                        func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(row, column)) }
                        days.append(DayBucket(day: String(cString: sqlite3_column_text(row, 0)),
                            talkSecs: sqlite3_column_double(row, 1), sessions: int(2), charsDictated: int(3),
                            tokensPromptEst: int(4), tokensCompletionEst: int(5), copies: int(6),
                            commandsRun: int(7), commandsFailed: int(8), timeSavedSecs: sqlite3_column_double(row, 9)))
                    }
                } catch { NSLog("[Database] Could not read usage: %@", "\(error)") }
                continuation.resume(returning: days)
            }
        }
    }

    // MARK: - SQLite, only on queue

    private func add(_ batch: StatsBatch) throws {
        try run("INSERT OR IGNORE INTO jarvis_usage_batches (id, created_at) VALUES (?, ?)",
                [batch.id.uuidString.lowercased(), Self.timestamp()])
        guard sqlite3_changes(handle) == 1 else { return }
        let day = batch.bucket
        try run("""
            INSERT INTO jarvis_usage_stats (day, talk_secs, sessions, chars_dictated, tokens_prompt_est,
                tokens_completion_est, copies, commands_run, commands_failed, time_saved_secs)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (day) DO UPDATE SET
                talk_secs = talk_secs + excluded.talk_secs,
                sessions = sessions + excluded.sessions,
                chars_dictated = chars_dictated + excluded.chars_dictated,
                tokens_prompt_est = tokens_prompt_est + excluded.tokens_prompt_est,
                tokens_completion_est = tokens_completion_est + excluded.tokens_completion_est,
                copies = copies + excluded.copies,
                commands_run = commands_run + excluded.commands_run,
                commands_failed = commands_failed + excluded.commands_failed,
                time_saved_secs = time_saved_secs + excluded.time_saved_secs
            """, [day.day, day.talkSecs, day.sessions, day.charsDictated, day.tokensPromptEst,
                  day.tokensCompletionEst, day.copies, day.commandsRun, day.commandsFailed, day.timeSavedSecs])
    }

    private func connection() throws -> OpaquePointer {
        if let handle { return handle }
        guard let file else { throw SQLiteFailure(description: "Storage is off") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Create it private first. SQLite gives its journal the same permissions.
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        var opened: OpaquePointer?
        guard sqlite3_open_v2(file.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let opened else {
            defer { sqlite3_close_v2(opened) }
            throw SQLiteFailure(description: opened.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open")
        }
        sqlite3_busy_timeout(opened, 3000)
        guard sqlite3_exec(opened, Self.schema, nil, nil, nil) == SQLITE_OK else {
            defer { sqlite3_close_v2(opened) }
            throw SQLiteFailure(description: String(cString: sqlite3_errmsg(opened)))
        }
        handle = opened
        return opened
    }

    private func run(_ sql: String, _ values: [Any?] = [], row: ((OpaquePointer) -> Void)? = nil) throws {
        let database = try connection()
        func failure() -> SQLiteFailure { SQLiteFailure(description: String(cString: sqlite3_errmsg(database))) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
        // SQLite copies the text, because the Swift buffer ends with the call.
        let copied = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let column = Int32(index + 1)
            let status: Int32
            switch value {
            case let text as String: status = sqlite3_bind_text(statement, column, text, -1, copied)
            case let number as Int: status = sqlite3_bind_int64(statement, column, Int64(number))
            case let number as Double: status = sqlite3_bind_double(statement, column, number)
            default: status = sqlite3_bind_null(statement, column)
            }
            guard status == SQLITE_OK else { throw failure() }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row?(statement)
            case SQLITE_DONE: return
            default: throw failure()
            }
        }
    }

    private static let schema = """
        CREATE TABLE IF NOT EXISTS jarvis_usage_stats (
            day TEXT PRIMARY KEY,
            talk_secs REAL NOT NULL DEFAULT 0,
            sessions INTEGER NOT NULL DEFAULT 0,
            chars_dictated INTEGER NOT NULL DEFAULT 0,
            tokens_prompt_est INTEGER NOT NULL DEFAULT 0,
            tokens_completion_est INTEGER NOT NULL DEFAULT 0,
            copies INTEGER NOT NULL DEFAULT 0,
            commands_run INTEGER NOT NULL DEFAULT 0,
            commands_failed INTEGER NOT NULL DEFAULT 0,
            time_saved_secs REAL NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS jarvis_usage_batches (
            id TEXT PRIMARY KEY,
            created_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS jarvis_recognition_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at TEXT NOT NULL,
            event_type TEXT NOT NULL,
            transcript TEXT,
            target_phrase TEXT,
            score REAL,
            matched INTEGER,
            phrase_index INTEGER,
            normalized_command TEXT,
            execution_result TEXT,
            metadata TEXT
        );
        """

    /// UTC, for example 2026-12-30T10:15:00.123Z.
    private static func timestamp() -> String {
        Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted))
    }

    private func clean(_ value: String?) -> String? {
        value?.replacingOccurrences(of: "\0", with: "")
    }

    private func metadataJSON(_ metadata: [String: String]?) -> String? {
        guard let metadata, !metadata.isEmpty else { return nil }
        var sanitized: [String: String] = [:]
        for (key, value) in metadata {
            sanitized[key.replacingOccurrences(of: "\0", with: "")] = value.replacingOccurrences(of: "\0", with: "")
        }
        return (try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) }
    }
}
