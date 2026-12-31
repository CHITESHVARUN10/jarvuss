import CoreGraphics
import XCTest
@testable import JarvisMacOS

@MainActor
final class CursorMotionTests: XCTestCase {

    /// Previous duration formula kept for side-by-side benchmarking.
    private func legacyDuration(distance: CGFloat, isBrisk: Bool, reduceMotion: Bool) -> Double {
        reduceMotion ? 0.05 : min(0.52, 0.2 + Double(distance) / 3600.0) * (isBrisk ? 0.45 : 1.0)
    }

    // MARK: - Duration curve & visible travel

    func testDurationCurveIsFasterAndVisiblyTravelling() {
        let distances: [CGFloat] = [20, 120, 300, 600, 1200]
        for d in distances {
            let old = legacyDuration(distance: d, isBrisk: false, reduceMotion: false)
            let now = CursorMotion.duration(distance: d, isBrisk: false, reduceMotion: false)
            XCTAssertLessThan(now, old * 0.60, "Expected >40% speedup at \(d)px (old=\(old), new=\(now))")
            // At 60 Hz, 60 ms is ~4 frames; at 120 Hz, ~7+ frames: visibly travelling, never teleporting.
            XCTAssertGreaterThanOrEqual(now, 0.075, "Too fast to be visibly travelling at \(d)px")
            XCTAssertLessThanOrEqual(now, 0.225, "Too slow at \(d)px")

            let oldBrisk = legacyDuration(distance: d, isBrisk: true, reduceMotion: false)
            let nowBrisk = CursorMotion.duration(distance: d, isBrisk: true, reduceMotion: false)
            XCTAssertLessThan(nowBrisk, oldBrisk, "Expected faster brisk move at \(d)px")
            XCTAssertGreaterThanOrEqual(nowBrisk, 0.06, "Brisk move must still visibly travel at \(d)px")
        }

        // Tiny sub-2px jitter needs no travel wait.
        XCTAssertEqual(CursorMotion.duration(distance: 1.5, isBrisk: false, reduceMotion: false), 0)

        // Reduce Motion stays crisp without animated travel.
        XCTAssertEqual(CursorMotion.duration(distance: 800, isBrisk: false, reduceMotion: true), 0.025, accuracy: 0.0001)
    }

    // MARK: - Fast launch & smooth settle

    func testFromRestLaunchesImmediatelyAndSettlesSmoothly() {
        let start = CGPoint(x: 100, y: 100)
        let end = CGPoint(x: 700, y: 400)
        let (flight, reused) = CursorMotion.plan(
            from: start, to: end, current: nil, now: 10.0, isBrisk: false, reduceMotion: false
        )
        XCTAssertFalse(reused)
        XCTAssertEqual(flight.position(at: 10.0).x, start.x, accuracy: 0.01)
        XCTAssertEqual(flight.position(at: 10.0).y, start.y, accuracy: 0.01)
        XCTAssertEqual(flight.position(at: flight.endsAt).x, end.x, accuracy: 0.01)
        XCTAssertEqual(flight.position(at: flight.endsAt).y, end.y, accuracy: 0.01)

        // Immediate launch: at 10% elapsed time, cursor has clearly set off (>12% of total distance,
        // compared to <1% with the old quintic ease-in-out curve).
        let early = flight.position(progress: 0.10)
        let moved = hypot(early.x - start.x, early.y - start.y)
        let total = hypot(end.x - start.x, end.y - start.y)
        XCTAssertGreaterThan(moved / total, 0.12)

        // Smooth landing: end velocity settles to zero.
        let endVel = flight.velocity(progress: 1.0)
        XCTAssertEqual(hypot(endVel.dx, endVel.dy), 0, accuracy: 0.01)

        // Sampled keyframes remain bounded and match endpoints.
        let samples = flight.samplePoints(steps: 40)
        XCTAssertEqual(samples.count, 41)
        XCTAssertEqual(samples.first!.x, start.x, accuracy: 0.01)
        XCTAssertEqual(samples.last!.x, end.x, accuracy: 0.01)
    }

    // MARK: - C1 mid-flight retargeting

    func testMidFlightRetargetHasZeroPositionAndVelocityJump() {
        let scenarios: [(name: String, firstEnd: CGPoint, retargetEnd: CGPoint)] = [
            ("continuation", CGPoint(x: 500, y: 200), CGPoint(x: 900, y: 240)),
            ("right_angle", CGPoint(x: 500, y: 200), CGPoint(x: 340, y: 620)),
            ("reversal", CGPoint(x: 700, y: 200), CGPoint(x: 120, y: 180)),
        ]

        for scenario in scenarios {
            let (first, _) = CursorMotion.plan(
                from: CGPoint(x: 100, y: 200),
                to: scenario.firstEnd,
                current: nil,
                now: 0.0,
                isBrisk: false,
                reduceMotion: false
            )
            let cutTime = first.duration * 0.45
            let posBefore = first.position(at: cutTime)
            let velBefore = first.velocity(at: cutTime)
            XCTAssertGreaterThan(hypot(velBefore.dx, velBefore.dy), 200, "Must be moving mid-flight (\(scenario.name))")

            let (second, reused) = CursorMotion.plan(
                from: posBefore,
                to: scenario.retargetEnd,
                current: first,
                now: cutTime,
                isBrisk: false,
                reduceMotion: false
            )
            XCTAssertFalse(reused)

            let posAfter = second.position(at: cutTime)
            let velAfter = second.velocity(at: cutTime)

            // Exact C0 position continuity and C1 velocity continuity (no stop, no speed jump).
            XCTAssertEqual(hypot(posAfter.x - posBefore.x, posAfter.y - posBefore.y), 0, accuracy: 0.001, scenario.name)
            XCTAssertEqual(hypot(velAfter.dx - velBefore.dx, velAfter.dy - velBefore.dy), 0, accuracy: 0.01, scenario.name)

            // Reaches the new target smoothly and settles at rest.
            let arrived = second.position(at: second.endsAt)
            XCTAssertEqual(hypot(arrived.x - scenario.retargetEnd.x, arrived.y - scenario.retargetEnd.y), 0, accuracy: 0.01, scenario.name)
            let finalVel = second.velocity(progress: 1.0)
            XCTAssertEqual(hypot(finalVel.dx, finalVel.dy), 0, accuracy: 0.01, scenario.name)

            // Verify finite-difference velocity right after retarget matches analytical velocity (no hidden kink).
            let eps = 0.0005
            let pEps = second.position(at: cutTime + eps)
            let fdVx = (pEps.x - posAfter.x) / CGFloat(eps)
            let fdVy = (pEps.y - posAfter.y) / CGFloat(eps)
            let speed = max(1, hypot(velBefore.dx, velBefore.dy))
            let relErr = hypot(fdVx - velBefore.dx, fdVy - velBefore.dy) / speed
            XCTAssertLessThan(relErr, 0.05, "Finite-difference velocity kink on \(scenario.name)")
        }
    }

    func testFastReversalNearPointerDoesNotFlyPastTheTarget() {
        let (first, _) = CursorMotion.plan(from: .zero, to: CGPoint(x: 4000, y: 0),
            current: nil, now: 0, isBrisk: true, reduceMotion: false)
        let cut = 0.012
        let before = first.position(at: cut)
        let near = CGPoint(x: before.x - 10, y: before.y)
        let (next, _) = CursorMotion.plan(from: before, to: near, current: first,
            now: cut, isBrisk: true, reduceMotion: false)
        XCTAssertEqual(next.velocity(at: cut).dx, first.velocity(at: cut).dx, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(next.duration, 0.06)
        for point in next.samplePoints(steps: 80) {
            XCTAssertLessThan(hypot(point.x - before.x, point.y - before.y), 22)
        }
    }

    // MARK: - Same-target pre-aim reuse

    func testSameTargetPreAimReusesInFlightTrajectory() {
        let target = CGPoint(x: 680, y: 340)
        let (preAim, reused0) = CursorMotion.plan(
            from: CGPoint(x: 100, y: 100), to: target, current: nil, now: 1.0, isBrisk: false, reduceMotion: false
        )
        XCTAssertFalse(reused0)

        // Final command arrives 100 ms later targeting the same button (within 2 px).
        let finalTime = 1.10
        let (confirmed, reused1) = CursorMotion.plan(
            from: CGPoint(x: 100, y: 100),
            to: CGPoint(x: target.x + 1.5, y: target.y - 1.0),
            current: preAim,
            now: finalTime,
            isBrisk: false,
            reduceMotion: false
        )
        XCTAssertTrue(reused1)
        XCTAssertEqual(confirmed, preAim)
        XCTAssertEqual(confirmed.remaining(at: finalTime), max(0, preAim.duration - 0.10), accuracy: 0.0001)
    }

    // MARK: - Multi-display coordinate continuity

    func testPointAndStepRespectMultipleDisplays() {
        let secondDisplay = CGRect(x: 1920, y: 0, width: 2560, height: 1440)
        let topRight = JarvisCursor.point("top right", in: secondDisplay)
        XCTAssertEqual(topRight, CGPoint(x: 1920 + 2560 - 74, y: 14))

        let stepped = JarvisCursor.step("right", 200, from: CGPoint(x: 4400, y: 500), in: secondDisplay)
        XCTAssertEqual(stepped.x, secondDisplay.maxX - 4, accuracy: 0.01)

        // Cross-display flight coordinate offset preserves world velocity.
        let (onFirst, _) = CursorMotion.plan(
            from: CGPoint(x: 1700, y: 400), to: CGPoint(x: 2100, y: 420), current: nil, now: 0, isBrisk: false, reduceMotion: false
        )
        let cut = onFirst.duration * 0.4
        let shifted = CursorMotion.Flight(
            start: CGPoint(x: onFirst.start.x - 1920, y: onFirst.start.y),
            end: CGPoint(x: onFirst.end.x - 1920, y: onFirst.end.y),
            startVelocity: onFirst.startVelocity,
            startedAt: onFirst.startedAt,
            duration: onFirst.duration,
            bend: onFirst.bend
        )
        let (onSecond, _) = CursorMotion.plan(
            from: shifted.position(at: cut), to: CGPoint(x: 400, y: 500), current: shifted, now: cut, isBrisk: false, reduceMotion: false
        )
        XCTAssertEqual(onSecond.velocity(at: cut).dx, onFirst.velocity(at: cut).dx, accuracy: 0.01)
        XCTAssertEqual(onSecond.velocity(at: cut).dy, onFirst.velocity(at: cut).dy, accuracy: 0.01)
    }

    // MARK: - Pre-aim parser safety

    func testPreAimParserAcceptsUnambiguousTargetsAndRejectsNegationsOrVague() {
        XCTAssertEqual(CursorPreAim.parse("Click Submit"), .control(spoken: "Submit", noun: ""))
        XCTAssertEqual(CursorPreAim.parse("Move cursor to Top Right"), .screenPlace(place: "top right", inWindow: false))
        XCTAssertEqual(CursorPreAim.parse("click Submit"), .control(spoken: "Submit", noun: ""))
        XCTAssertEqual(CursorPreAim.parse("Hey Jarvis, click the Save button"), .control(spoken: "Save", noun: "button"))
        XCTAssertEqual(CursorPreAim.parse("point at Settings"), .control(spoken: "Settings", noun: ""))
        XCTAssertEqual(CursorPreAim.parse("move cursor to the top right"), .screenPlace(place: "top right", inWindow: false))
        XCTAssertEqual(CursorPreAim.parse("move the cursor to bottom left of the window"), .screenPlace(place: "bottom left", inWindow: true))

        for rejected in [
            "don't click Submit",
            "never mind click Save",
            "wait stop clicking",
            "click Save and close",
            "click that",
            "click it",
            "click 1",
            "click the button",
            "open Safari",
            "scroll down",
        ] {
            XCTAssertNil(CursorPreAim.parse(rejected), "Must not pre-aim on: \(rejected)")
        }
    }

    // MARK: - Off-screen simulated instruction-to-press benchmark

    /// Simulates full instruction-to-press latency off-screen (no windows, no mouse)
    /// comparing the legacy sequential path against the new velocity-continuous,
    /// overlapped-prep, and speculative-pre-aim paths.
    func testSimulatedInstructionToPressBenchmark() {
        struct Scenario {
            let name: String
            let start: CGPoint
            let target: CGPoint
            let isBrisk: Bool
            let reduceMotion: Bool
            let effectCheckMs: Double
            let preAimLeadMs: Double
            let retargetAtMs: Double?
            let retargetTarget: CGPoint?
            let windowHoldPauseOldMs: Double
            let windowHoldPauseNewMs: Double
        }

        let scenarios: [Scenario] = [
            Scenario(name: "Short click (120 px)", start: .zero, target: CGPoint(x: 120, y: 0), isBrisk: false, reduceMotion: false, effectCheckMs: 35, preAimLeadMs: 0, retargetAtMs: nil, retargetTarget: nil, windowHoldPauseOldMs: 0, windowHoldPauseNewMs: 0),
            Scenario(name: "Medium click (480 px)", start: .zero, target: CGPoint(x: 420, y: 230), isBrisk: false, reduceMotion: false, effectCheckMs: 45, preAimLeadMs: 0, retargetAtMs: nil, retargetTarget: nil, windowHoldPauseOldMs: 0, windowHoldPauseNewMs: 0),
            Scenario(name: "Long click (1150 px)", start: CGPoint(x: 80, y: 120), target: CGPoint(x: 1120, y: 610), isBrisk: false, reduceMotion: false, effectCheckMs: 45, preAimLeadMs: 0, retargetAtMs: nil, retargetTarget: nil, windowHoldPauseOldMs: 0, windowHoldPauseNewMs: 0),
            Scenario(name: "Brisk drawing tap (400 px)", start: .zero, target: CGPoint(x: 320, y: 240), isBrisk: true, reduceMotion: false, effectCheckMs: 0, preAimLeadMs: 0, retargetAtMs: nil, retargetTarget: nil, windowHoldPauseOldMs: 0, windowHoldPauseNewMs: 0),
            Scenario(name: "Pre-aimed click (480 px, 140 ms lead)", start: .zero, target: CGPoint(x: 420, y: 230), isBrisk: false, reduceMotion: false, effectCheckMs: 45, preAimLeadMs: 140, retargetAtMs: nil, retargetTarget: nil, windowHoldPauseOldMs: 0, windowHoldPauseNewMs: 0),
            Scenario(name: "Mid-flight retarget (600->350 px)", start: .zero, target: CGPoint(x: 600, y: 0), isBrisk: false, reduceMotion: false, effectCheckMs: 45, preAimLeadMs: 80, retargetAtMs: 80, retargetTarget: CGPoint(x: 520, y: 340), windowHoldPauseOldMs: 0, windowHoldPauseNewMs: 0),
            Scenario(name: "Window drag start (600 px)", start: .zero, target: CGPoint(x: 600, y: 0), isBrisk: false, reduceMotion: false, effectCheckMs: 0, preAimLeadMs: 0, retargetAtMs: nil, retargetTarget: nil, windowHoldPauseOldMs: 140, windowHoldPauseNewMs: 50),
            Scenario(name: "Reduce Motion click (800 px)", start: .zero, target: CGPoint(x: 800, y: 0), isBrisk: false, reduceMotion: true, effectCheckMs: 45, preAimLeadMs: 0, retargetAtMs: nil, retargetTarget: nil, windowHoldPauseOldMs: 0, windowHoldPauseNewMs: 0),
        ]

        // Legacy 10 ms sleep loop adds ~5 ms mean overshoot; new adaptive <=8 ms loop adds ~0.5 ms.
        let legacyPollOverheadMs = 5.0
        let newPollOverheadMs = 0.5

        var lines: [String] = [
            "CURSOR_BENCH_START",
            "| Scenario | Legacy (ms) | New (ms) | Delta (ms) | Speedup | Travel Visible |",
            "|---|---:|---:|---:|---:|---|",
        ]

        for s in scenarios {
            let d = hypot(s.target.x - s.start.x, s.target.y - s.start.y)
            let legacyMs: Double
            let newMs: Double
            let visibleTravelMs: Double

            if let cutMs = s.retargetAtMs, let rt = s.retargetTarget {
                // Legacy: no pre-aim, arrives at final target from scratch after final transcript + sequential EffectCheck
                let dFinal = hypot(rt.x - s.start.x, rt.y - s.start.y)
                legacyMs = legacyDuration(distance: dFinal, isBrisk: s.isBrisk, reduceMotion: s.reduceMotion) * 1000.0
                    + legacyPollOverheadMs + s.effectCheckMs

                // New: started moving toward initial partial at t = -cutMs, retargeted smoothly at t = 0
                let (first, _) = CursorMotion.plan(from: s.start, to: s.target, current: nil, now: -cutMs / 1000.0, isBrisk: s.isBrisk, reduceMotion: s.reduceMotion)
                let (second, _) = CursorMotion.plan(from: first.position(at: 0), to: rt, current: first, now: 0, isBrisk: s.isBrisk, reduceMotion: s.reduceMotion)
                let glideAfterFinalMs = second.remaining(at: 0) * 1000.0 + newPollOverheadMs
                newMs = max(glideAfterFinalMs, s.effectCheckMs)
                visibleTravelMs = (cutMs + second.duration * 1000.0)
            } else {
                legacyMs = legacyDuration(distance: d, isBrisk: s.isBrisk, reduceMotion: s.reduceMotion) * 1000.0
                    + legacyPollOverheadMs + s.effectCheckMs + s.windowHoldPauseOldMs

                let preStart = -s.preAimLeadMs / 1000.0
                let (first, _) = CursorMotion.plan(from: s.start, to: s.target, current: nil, now: preStart, isBrisk: s.isBrisk, reduceMotion: s.reduceMotion)
                let (confirmed, _) = CursorMotion.plan(from: s.start, to: s.target, current: s.preAimLeadMs > 0 ? first : nil, now: 0, isBrisk: s.isBrisk, reduceMotion: s.reduceMotion)
                let glideAfterFinalMs = confirmed.remaining(at: 0) * 1000.0 + (confirmed.remaining(at: 0) > 0 ? newPollOverheadMs : 0)
                // Click never fires before cursor arrives AND EffectCheck finishes.
                newMs = max(glideAfterFinalMs, s.effectCheckMs) + s.windowHoldPauseNewMs
                visibleTravelMs = first.duration * 1000.0
            }

            let delta = newMs - legacyMs
            let speedup = legacyMs / max(1, newMs)
            let visibleStr = s.reduceMotion ? "Reduce Motion (\(Int(visibleTravelMs.rounded())) ms)" : "yes (\(Int(visibleTravelMs.rounded())) ms)"
            lines.append(String(format: "| %@ | %.1f | %.1f | %.1f | %.2fx | %@ |", s.name, legacyMs, newMs, delta, speedup, visibleStr))
            XCTAssertLessThan(newMs, legacyMs, "Expected speedup for \(s.name)")
            if !s.reduceMotion {
                XCTAssertGreaterThanOrEqual(visibleTravelMs, 60.0, "Must visibly travel in \(s.name)")
            }
        }
        lines.append("CURSOR_BENCH_END")
        print(lines.joined(separator: "\n"))
    }

    // MARK: - Wall-clock async off-screen verification (overlap + takeover)

    func testWallClockOverlapAndTakeoverCancellation() async {
        // Simulates real async glide wait + 40 ms EffectCheck off-screen using ContinuousClock.
        let distance: CGFloat = 520
        let effectWorkMs = 40

        // Legacy sequential: glide wait (10 ms poll) followed by EffectCheck.
        let oldStart = ContinuousClock.now
        let oldDur = legacyDuration(distance: distance, isBrisk: false, reduceMotion: false)
        let oldDeadline = oldStart + .seconds(oldDur)
        while ContinuousClock.now < oldDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(effectWorkMs))
        let oldElapsedMs = Double((ContinuousClock.now - oldStart) / .microseconds(1)) / 1000.0

        // New overlapped: EffectCheck runs concurrently during adaptive-sleep glide wait.
        let newStart = ContinuousClock.now
        let newDur = CursorMotion.duration(distance: distance, isBrisk: false, reduceMotion: false)
        let preCheck = Task {
            try? await Task.sleep(for: .milliseconds(effectWorkMs))
            return true
        }
        let newDeadline = newStart + .seconds(newDur)
        let reached = await CursorMotion.waitForArrival(
            remaining: { (newDeadline - ContinuousClock.now) / .seconds(1) }, interrupted: { false })
        XCTAssertTrue(reached)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now, newDeadline)
        let checked = await preCheck.value
        let newElapsedMs = Double((ContinuousClock.now - newStart) / .microseconds(1)) / 1000.0

        XCTAssertTrue(checked)
        XCTAssertGreaterThanOrEqual(newElapsedMs, 140.0, "Must visibly travel before pressing")
        XCTAssertLessThan(newElapsedMs, oldElapsedMs * 0.60, "Expected >40% wall-clock speedup (old=\(oldElapsedMs) ms, new=\(newElapsedMs) ms)")

        // User takeover mid-glide cancels promptly without waiting for full duration or EffectCheck.
        var userSteppedIn = false
        let cancelStart = ContinuousClock.now
        let bgCheck = Task {
            try? await Task.sleep(for: .milliseconds(200))
            return true
        }
        defer { bgCheck.cancel() }
        let trigger = Task {
            try? await Task.sleep(for: .milliseconds(30))
            userSteppedIn = true
        }
        let cancelDeadline = cancelStart + .seconds(newDur)
        let arrived = await CursorMotion.waitForArrival(
            remaining: { (cancelDeadline - ContinuousClock.now) / .seconds(1) }, interrupted: { userSteppedIn })
        await trigger.value
        let cancelMs = Double((ContinuousClock.now - cancelStart) / .microseconds(1)) / 1000.0
        XCTAssertFalse(arrived)
        XCTAssertLessThan(cancelMs, 90.0, "Takeover must abort promptly, not wait for glide or EffectCheck")
        print(String(format: "CURSOR_WALLCLOCK: legacy=%.1fms new=%.1fms speedup=%.2fx takeover_abort=%.1fms", oldElapsedMs, newElapsedMs, oldElapsedMs / max(1, newElapsedMs), cancelMs))
    }
}
