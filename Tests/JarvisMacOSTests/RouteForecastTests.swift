import XCTest
@testable import JarvisMacOS

final class RouteForecastTests: XCTestCase {
    func testAssistantDoesNotWaitForInferenceOrRecheckFocusOnAMiss() {
        let began = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let forecast = RouteForecast(process: 2) {
            began.signal()
            _ = release.wait(timeout: .now() + 3)
            return []
        }
        XCTAssertEqual(began.wait(timeout: .now() + 2), .success)
        defer { release.signal() }
        func unnecessaryLookup() -> pid_t? { XCTFail("No result needs a focus check"); return nil }
        let start = ContinuousClock.now
        XCTAssertNil(forecast.ready(current: unnecessaryLookup()))
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(100))
    }

    func testAChangedFrontAppDiscardsEvenAConfidentResult() {
        for current: pid_t in [7, 8] {
            let forecast = RouteForecast(process: 7) { [.openApp("Safari")] }
            var checked = false
            func focus() -> pid_t? { checked = true; return current }
            let deadline = ContinuousClock.now + .seconds(2)
            var result: [PlannedAction]?
            while !checked && ContinuousClock.now < deadline {
                result = forecast.ready(current: focus())
                if !checked { Thread.sleep(forTimeInterval: 0.001) }
            }
            XCTAssertTrue(checked)
            XCTAssertEqual(result, current == 7 ? [.openApp("Safari")] : nil)
            XCTAssertNil(forecast.ready(current: 7))
        }
    }

    func testNoActionAndAbstentionDifferAcrossBridge() {
        XCTAssertEqual(coreRouteFallback(raw: "don't open Spotify", frontKind: "browser", frontApp: "Safari")?.count, 0)
        XCTAssertNil(coreRouteFallback(raw: "open Spotify and draft a response", frontKind: "browser", frontApp: "Safari"))
        let own = coreRouteFallback(raw: "um just fire up safari", frontKind: "other", frontApp: "")
        XCTAssertEqual(own.map(RustPipeline.map), [.openApp("Safari")])
    }

    func testKnownStepsRunFirstAndTheRestGoesToTheAssistant() async {
        let plan = coreScoutPlan(raw: "open YouTube and find a good tutorial about sewing", frontKind: "other", frontApp: "")
        XCTAssertEqual(plan.map { RustPipeline.map($0.actions).count }, 1)
        XCTAssertEqual(plan?.rest, "find a good tutorial about sewing")
        XCTAssertNil(coreScoutPlan(raw: "when the download is done, open it and explain it", frontKind: "other", frontApp: ""))
        XCTAssertTrue(RouteForecast.isCombined([.openApp("Notes"), .aiQuery("write a poem")]))
        XCTAssertFalse(RouteForecast.isCombined([.aiQuery("write a poem")]))
        XCTAssertFalse(RouteForecast.isCombined([.openApp("Notes"), .openApp("Mail")]))
    }

    func testARequestForTheAssistantWaitsOnlyBriefly() async {
        let quick = RouteForecast(process: 7) { Thread.sleep(forTimeInterval: 0.01); return [.openApp("Safari")] }
        await quick.settle(within: .seconds(2))
        XCTAssertEqual(quick.ready(current: 7), [.openApp("Safari")])
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let slow = RouteForecast(process: 7) { _ = release.wait(timeout: .now() + 3); return nil }
        let start = ContinuousClock.now
        await slow.settle(within: .milliseconds(40))
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
    }
}
