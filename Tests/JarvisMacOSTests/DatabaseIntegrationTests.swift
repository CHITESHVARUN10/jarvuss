import SQLite3
import XCTest
@testable import JarvisMacOS

final class DatabaseIntegrationTests: XCTestCase {
    private var file: URL!

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("jarvis.sqlite")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    private func rows(_ sql: String) -> [[String?]] {
        var database: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close_v2(database) }
        guard sqlite3_open_v2(file.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        var result: [[String?]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) }
            })
        }
        return result
    }

    func testARepeatedBatchCountsOnceAndSurvivesReopening() async throws {
        var day = DayBucket(day: DayBucket.dayString())
        day.commandsRun = 3; day.talkSecs = 1.25; day.charsDictated = 3_000_000_000
        let batch = StatsBatch(bucket: day), another = StatsBatch(bucket: day)
        let manager = DBManager(file: file)
        let first = await manager.upsertDailyStats([batch, another, batch])
        XCTAssertTrue(first)
        let reopened = DBManager(file: file)
        let retry = await reopened.upsertDailyStats([another, batch])
        XCTAssertTrue(retry)
        let stored = await reopened.fetchDailyStats(sinceDays: 0)
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.first?.commandsRun, 6)
        XCTAssertEqual(stored.first?.talkSecs, 2.5)
        XCTAssertEqual(stored.first?.charsDictated, 6_000_000_000)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
    }

    func testOnlyDaysInRangeAreReturnedInOrder() async {
        let manager = DBManager(file: file)
        let days = [0, 6, 7].map { DayBucket.dayString(Calendar.current.date(byAdding: .day, value: -$0, to: Date())!) }
        let saved = await manager.upsertDailyStats(days.map { StatsBatch(bucket: DayBucket(day: $0, sessions: 1)) })
        XCTAssertTrue(saved)
        let week = await manager.fetchDailyStats(sinceDays: 6)
        XCTAssertEqual(week.map(\.day), [days[1], days[0]])
    }

    func testEventsKeepTheirTextAndTheSwitchStopsOnlyEvents() async {
        let manager = DBManager(file: file)
        manager.saveEvent(eventType: "test", transcript: "quotes ' and\nnewlines\0suffix", score: 0.5, matched: true,
                          metadata: ["line": "first\nsecond\0suffix", "quote": "a\"b\\c"])
        _ = await manager.fetchDailyStats(sinceDays: 0) // the queued write runs first
        manager.loggingEnabled = false
        manager.saveEvent(eventType: "hidden", transcript: "not stored")
        let usage = await manager.upsertDailyStats([StatsBatch(bucket: DayBucket(day: DayBucket.dayString(), copies: 1))])
        XCTAssertTrue(usage, "Usage totals hold no spoken words, so the switch does not stop them")
        XCTAssertEqual(rows("SELECT transcript, score, matched, phrase_index, json_extract(metadata, '$.quote') FROM jarvis_recognition_events"),
                       [["quotes ' and\nnewlinessuffix", "0.5", "1", nil, "a\"b\\c"]])
        XCTAssertNotNil(rows("SELECT created_at FROM jarvis_recognition_events").first?[0]?
            .wholeMatch(of: #/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z/#))
    }

    func testUsageIsNotAcknowledgedWhenItCannotBeSaved() async throws {
        let batch = StatsBatch(bucket: DayBucket(day: DayBucket.dayString(), copies: 1))
        let off = await DBManager(file: nil).upsertDailyStats([batch])
        XCTAssertFalse(off)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let damaged = Data("this is not a database, and it must stay as it is".utf8)
        try damaged.write(to: file)
        let result = await DBManager(file: file).upsertDailyStats([batch])
        XCTAssertFalse(result)
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    func testTheRecorderMovesItsWholeBufferIntoTheDatabase() async throws {
        let buffer = StatsBufferStore(fileURL: file.deletingLastPathComponent().appendingPathComponent("usage_buffer.json"))
        try buffer.save((0..<150).map { _ in StatsBatch(bucket: DayBucket(day: "2026-10-15", sessions: 2)) })
        let manager = DBManager(file: file)
        let recorder = StatsRecorder(buffer: buffer, retryInterval: 0)
        recorder.onFlush = { await manager.upsertDailyStats($0) }
        recorder.requestFlush()
        for _ in 0..<200 where !(try buffer.load().isEmpty) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(try buffer.load().isEmpty)
        XCTAssertEqual(rows("SELECT sessions FROM jarvis_usage_stats WHERE day = '2026-10-15'"), [["300"]])
        XCTAssertEqual(rows("SELECT count(*) FROM jarvis_usage_batches"), [["150"]])
        XCTAssertTrue(recorder.bufferedDays().isEmpty)
    }

    func testUnitTestsNeverUseTheRealDatabase() { XCTAssertNil(DBManager.defaultFile) }
}
