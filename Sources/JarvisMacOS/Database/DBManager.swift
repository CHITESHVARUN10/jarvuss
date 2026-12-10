import Foundation

// SQL work is serialized on queue; configuration and toggles use stateLock.
final class DBManager: @unchecked Sendable {
    private struct Config: Equatable, Sendable {
        let host: String
        let port: String
        let database: String
        let user: String
        let password: String?

        static func fromEnvironment() -> Config? {
            fromValues(mergedEnv())
        }

        static func fromValues(_ env: [String: String]) -> Config? {
            guard
                let host = env["PGHOST"], !host.isEmpty,
                let port = env["PGPORT"], !port.isEmpty,
                let database = env["PGDATABASE"], !database.isEmpty,
                let user = env["PGUSER"], !user.isEmpty
            else {
                return nil
            }

            return Config(
                host: host,
                port: port,
                database: database,
                user: user,
                password: env["PGPASSWORD"]
            )
        }

        static var missingEnvKeys: [String] {
            let env = mergedEnv()
            return ["PGHOST", "PGPORT", "PGDATABASE", "PGUSER"].filter { env[$0]?.isEmpty ?? true }
        }

        private static func mergedEnv() -> [String: String] {
            RuntimeConfiguration.mergedValues()
        }
    }

    static var missingEnvKeys: [String] { Config.missingEnvKeys }

    private let queue = DispatchQueue(label: "jarvis.postgres.queue")
    private let stateLock = NSLock()
    private var storedConfig: Config?
    private var session: (Config, PostgresSession)?
    private var storedLoggingEnabled = true
    private var config: Config? { stateLock.withLock { storedConfig } }

    init(configuration: [String: String]? = nil) {
        if let configuration { storedConfig = Config.fromValues(configuration) }
        else { storedConfig = Config.fromEnvironment() }
    }

    /// Kill-switch for the event-logging toggle in the Connections pane.
    /// When false, all PG writes are no-ops (local stats buffer unaffected).
    var loggingEnabled: Bool {
        get { stateLock.withLock { storedLoggingEnabled } }
        set { stateLock.withLock { storedLoggingEnabled = newValue } }
    }

    /// Re-read process env + the discovered `.env` after credentials are
    /// saved through the Connections pane. Serializes on the PG queue so no
    /// in-flight write observes a half-replaced config.
    func reloadConfiguration() {
        let updated = Config.fromEnvironment()
        stateLock.withLock { storedConfig = updated }
        queue.async { [self] in
            if session?.0 != updated { session = nil }
        }
        setup()
    }

    var isConfigured: Bool {
        config != nil
    }

    func setup() {
        guard loggingEnabled, let config else {
            return
        }

        let sql = """
        CREATE TABLE IF NOT EXISTS jarvis_usage_stats (
            day DATE PRIMARY KEY,
            talk_secs DOUBLE PRECISION NOT NULL DEFAULT 0,
            sessions INT NOT NULL DEFAULT 0,
            chars_dictated INT NOT NULL DEFAULT 0,
            tokens_prompt_est INT NOT NULL DEFAULT 0,
            tokens_completion_est INT NOT NULL DEFAULT 0,
            copies INT NOT NULL DEFAULT 0,
            commands_run INT NOT NULL DEFAULT 0,
            commands_failed INT NOT NULL DEFAULT 0,
            time_saved_secs DOUBLE PRECISION NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS jarvis_usage_batches (
            id UUID PRIMARY KEY,
            created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
        );
        CREATE TABLE IF NOT EXISTS jarvis_recognition_events (
            id BIGSERIAL PRIMARY KEY,
            created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
            event_type TEXT NOT NULL,
            transcript TEXT,
            target_phrase TEXT,
            score DOUBLE PRECISION,
            matched BOOLEAN,
            phrase_index INT,
            normalized_command TEXT,
            execution_result TEXT,
            metadata JSONB
        );
        """

        queue.async {
            _ = self.run(sql, config: config)
        }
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
        guard loggingEnabled, let config else { return }

        let sql = """
        INSERT INTO jarvis_recognition_events (
            event_type, transcript, target_phrase, score, matched, phrase_index,
            normalized_command, execution_result, metadata
        ) VALUES ($1, $2, $3, $4::float8, $5::boolean, $6::integer, $7, $8, $9::jsonb)
        """
        let bindings: [String?] = [
            clean(eventType), clean(transcript), clean(targetPhrase), score.map { String($0) },
            matched.map { String($0) }, phraseIndex.map { String($0) },
            clean(normalizedCommand), clean(executionResult), metadataJSON(metadata)
        ]
        queue.async {
            _ = self.run(sql, bindings: bindings, config: config)
        }
    }

    /// The batch ID and its delta are committed in one statement. Retrying
    /// after a lost response cannot count the same usage twice.
    static let dailyStatsSQL = """
        WITH accepted AS (
            INSERT INTO jarvis_usage_batches (id) VALUES ($1::uuid)
            ON CONFLICT (id) DO NOTHING RETURNING id
        )
        INSERT INTO jarvis_usage_stats (
            day, talk_secs, sessions, chars_dictated,
            tokens_prompt_est, tokens_completion_est,
            copies, commands_run, commands_failed, time_saved_secs
        ) SELECT
            $2::date, $3::float8, $4::integer, $5::integer, $6::integer,
            $7::integer, $8::integer, $9::integer, $10::integer, $11::float8
        FROM accepted WHERE true
        ON CONFLICT (day) DO UPDATE SET
            talk_secs = jarvis_usage_stats.talk_secs + EXCLUDED.talk_secs,
            sessions = jarvis_usage_stats.sessions + EXCLUDED.sessions,
            chars_dictated = jarvis_usage_stats.chars_dictated + EXCLUDED.chars_dictated,
            tokens_prompt_est = jarvis_usage_stats.tokens_prompt_est + EXCLUDED.tokens_prompt_est,
            tokens_completion_est = jarvis_usage_stats.tokens_completion_est + EXCLUDED.tokens_completion_est,
            copies = jarvis_usage_stats.copies + EXCLUDED.copies,
            commands_run = jarvis_usage_stats.commands_run + EXCLUDED.commands_run,
            commands_failed = jarvis_usage_stats.commands_failed + EXCLUDED.commands_failed,
            time_saved_secs = jarvis_usage_stats.time_saved_secs + EXCLUDED.time_saved_secs;
        """

    static func dailyStatsBindings(_ batch: StatsBatch) -> [String?] {
        let day = batch.bucket
        return [batch.id.uuidString, day.day, String(day.talkSecs), String(day.sessions),
                String(day.charsDictated), String(day.tokensPromptEst), String(day.tokensCompletionEst),
                String(day.copies), String(day.commandsRun), String(day.commandsFailed), String(day.timeSavedSecs)]
    }

    func upsertDailyStats(_ batch: StatsBatch) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard loggingEnabled, let config else {
                    continuation.resume(returning: false)
                    return
                }
                let result = run(Self.dailyStatsSQL, bindings: Self.dailyStatsBindings(batch), config: config)
                if let error = result.error { NSLog("[Stats] Database upload failed: %@", error) }
                continuation.resume(returning: result.error == nil)
            }
        }
    }

    func fetchDailyStats(sinceDays: Int) async -> [DayBucket] {
        guard let config else { return [] }
        let sql = """
        SELECT day::text, talk_secs, sessions, chars_dictated, tokens_prompt_est, tokens_completion_est,
               copies, commands_run, commands_failed, time_saved_secs
        FROM jarvis_usage_stats WHERE day >= CURRENT_DATE - $1::integer ORDER BY day ASC
        """
        let result: PostgresQuery = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.run(sql, bindings: [String(sinceDays)], config: config))
            }
        }
        guard result.error == nil else { return [] }
        return result.rows.compactMap { row in
            guard row.count == 10, let day = row[0] else { return nil }
            return DayBucket(day: day, talkSecs: Double(row[1] ?? "") ?? 0,
                sessions: Int(row[2] ?? "") ?? 0, charsDictated: Int(row[3] ?? "") ?? 0,
                tokensPromptEst: Int(row[4] ?? "") ?? 0, tokensCompletionEst: Int(row[5] ?? "") ?? 0,
                copies: Int(row[6] ?? "") ?? 0, commandsRun: Int(row[7] ?? "") ?? 0,
                commandsFailed: Int(row[8] ?? "") ?? 0, timeSavedSecs: Double(row[9] ?? "") ?? 0)
        }
    }

    /// Async (never blocks @MainActor): UserDefaults fast-path decides
    /// immediately; the DB check reconciles in the background via bootstrap.
    func hasEnrollmentCompletionEvent() async -> Bool {
        guard let config else { return false }

        let sql = "SELECT EXISTS (SELECT 1 FROM jarvis_recognition_events WHERE event_type = 'enrollment_completed');"
        return await withCheckedContinuation { continuation in
            queue.async {
                let result = self.run(sql, config: config)
                continuation.resume(returning: result.error == nil && result.rows == [["t"]])
            }
        }
    }

    /// Only called on the database queue. Changing configuration replaces
    /// the entire session, and Rust drops a connection after a transport error.
    private func run(_ sql: String, bindings: [String?] = [], config: Config) -> PostgresQuery {
        if let (previous, connection) = session, previous == config {
            return connection.query(sql: sql, bindings: bindings)
        }
        let connection = PostgresSession(host: config.host, port: config.port, database: config.database,
                                         user: config.user, password: config.password ?? "")
        session = (config, connection)
        return connection.query(sql: sql, bindings: bindings)
    }

    private func clean(_ value: String?) -> String? {
        value?.replacingOccurrences(of: "\0", with: "")
    }

    private func metadataJSON(_ metadata: [String: String]?) -> String? {
        guard let metadata, !metadata.isEmpty else {
            return nil
        }

        var sanitized: [String: String] = [:]
        for (key, value) in metadata {
            sanitized[key.replacingOccurrences(of: "\0", with: "")] = value.replacingOccurrences(of: "\0", with: "")
        }
        guard let data = try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }
}
