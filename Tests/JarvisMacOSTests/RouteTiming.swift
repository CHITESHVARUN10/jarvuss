import XCTest
@testable import JarvisMacOS

/// Read-only, off-screen timing harness. Supply only synthetic JSON lines.
/// Run with JARVIS_ROUTE_FIXTURE set to the input file.
final class RouteTiming: XCTestCase {
    private struct Row: Decodable {
        let text: String
        let front_kind: String
        let front_app: String?
    }

    func testRuleDeadline() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["JARVIS_ROUTE_FIXTURE"] else { throw XCTSkip("Needs synthetic route fixture") }
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        let rows = try lines.map { try JSONDecoder().decode(Row.self, from: Data($0.utf8)) }
        @Sendable func predict(_ row: Row) -> [PlannedAction]? {
            guard !ControlTools.sensitive(row.text),
                  let actions = coreRouteFallback(raw: row.text, frontKind: row.front_kind, frontApp: row.front_app ?? "")
            else { return nil }
            let mapped = RustPipeline.map(actions)
            return mapped.count == actions.count ? mapped : nil
        }
        // Build the oracle first to warm both caches. Only exact misses
        // enter the timed runs, which still run the full Rust rules.
        let misses = rows.filter { corePrepareCommandPlan(raw: $0.text).actions == nil }
        let expected = misses.map(predict)
        func timing(_ values: [Double]) -> String {
            let sorted = values.sorted()
            return "p50=\(sorted[sorted.count/2]) p95=\(sorted[(sorted.count - 1)*95/100])"
        }
        var actual = 0, expectedCount = 0
        var alongside = [Double](), alone = [Double](), publication = [Double]()
        for pass in 0..<4 {
            for (i, row) in misses.enumerated() {
                let active = (pass + i).isMultiple(of: 2)
                let start = ContinuousClock.now
                let forecast = active ? RouteForecast(process: 7) { predict(row) } : nil
                let native = corePrepareCommandPlan(raw: row.text)
                let before = ContinuousClock.now
                let result = forecast?.ready(current: 7)
                let end = ContinuousClock.now
                XCTAssertNil(native.actions)
                let elapsed = start.duration(to: end) / .milliseconds(1)
                if active {
                    alongside.append(elapsed)
                    publication.append(before.duration(to: end) / .milliseconds(1))
                    if let result {
                        XCTAssertEqual(result, expected[i])
                        actual += 1
                    }
                    if expected[i] != nil { expectedCount += 1 }
                } else { alone.append(elapsed) }
            }
        }
        XCTAssertFalse(alongside.isEmpty)
        guard !alongside.isEmpty else { return }
        print("ROUTE_TIMING input=\(rows.count) misses=\(misses.count) active=\(alongside.count) inactive=\(alone.count) ready=\(actual)/\(expectedCount) baseline_ms \(timing(alone)) alongside_ms \(timing(alongside)) take_ms \(timing(publication))")
    }
}
