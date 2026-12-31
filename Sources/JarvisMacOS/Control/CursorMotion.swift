import CoreGraphics
import Foundation

/// Pure trajectory and timing model for Jarvis's drawn cursor.
/// Keeps every move visibly travelling (never teleporting), supports smooth
/// C1 velocity-preserving retargeting mid-flight, and lets tests simulate
/// instruction-to-press latency completely off-screen.
enum CursorMotion {

    /// Sleep only until the next takeover check or the flight deadline.
    /// The same loop drives preview, committed glides and the off-screen test.
    @MainActor static func waitForArrival(
        remaining: () -> Double,
        interrupted: () -> Bool
    ) async -> Bool {
        while !Task.isCancelled && !interrupted() {
            let left = remaining()
            if left <= 0 { return true }
            try? await Task.sleep(for: .seconds(min(0.008, left)))
        }
        return false
    }

    /// Snappy, Fitts-inspired duration curve that sets off immediately and
    /// stays long enough (>= 60 ms for > 2 px moves) to be visibly travelling.
    static func duration(distance: CGFloat, isBrisk: Bool, reduceMotion: Bool, alignedSpeed: CGFloat = 0) -> Double {
        guard distance > 2 else { return 0 }
        if reduceMotion { return 0.025 }
        let d = Double(distance)
        var base = min(0.22, 0.075 + sqrt(d) * 0.0042)
        if isBrisk {
            base = max(0.06, base * 0.62)
        }
        // When already moving toward the new target, trim travel slightly so
        // mid-flight retargets keep momentum instead of feeling sluggish.
        if alignedSpeed > 60 {
            let credit = min(0.25, Double(alignedSpeed) / 4800.0)
            let floor = 0.06
            base = max(floor, base * (1.0 - credit))
        }
        return base
    }

    /// Smooth, brisk drag/window-move duration (replaces the old 350-1100 ms ease).
    static func dragDuration(distance: CGFloat, brisk: Bool) -> Double {
        guard distance > 2 else { return 0 }
        let d = Double(distance)
        return brisk ? min(0.22, 0.06 + d / 6000.0) : min(0.42, 0.14 + d / 3600.0)
    }

    /// One continuous cursor flight in screen-local or Accessibility coordinates.
    struct Flight: Equatable {
        let start: CGPoint
        let end: CGPoint
        let startVelocity: CGVector
        let startedAt: Double
        let duration: Double
        /// Subtle lateral arc used only when launching from rest.
        let bend: CGFloat

        var endsAt: Double { startedAt + duration }

        func remaining(at now: Double) -> Double {
            max(0, endsAt - now)
        }

        func isActive(at now: Double) -> Bool {
            now < endsAt
        }

        func isHeading(to target: CGPoint, tolerance: CGFloat = 3) -> Bool {
            hypot(end.x - target.x, end.y - target.y) <= tolerance
        }

        private var hasInitialVelocity: Bool {
            hypot(startVelocity.dx, startVelocity.dy) > 1.0
        }

        // The Hermite tangent term can overshoot by hundreds of points when
        // redirecting a long, fast flight to a nearby point. Decay the tangent
        // over distance while keeping its full derivative at t=0.
        private var decay: CGFloat {
            let length = hypot(end.x - start.x, end.y - start.y)
            let travel = hypot(startVelocity.dx, startVelocity.dy) * CGFloat(duration)
            return max(0, travel / max(16, min(100, length * 0.5)) - 5)
        }

        // A short, smooth acceleration from rest. At 10% elapsed the tip has
        // already covered about 13% of the trip, without a velocity discontinuity.
        private func launch(_ u: CGFloat) -> (time: CGFloat, rate: CGFloat) {
            let power = pow(1 - u, 21)
            let ramp = 1 - (1 - u) * power
            return (u * ramp * ramp, ramp * ramp + 44 * u * ramp * power)
        }

        /// Exact position at monotonic timestamp `now`.
        func position(at now: Double) -> CGPoint {
            guard duration > 0 else { return end }
            let elapsed = now - startedAt
            if elapsed <= 0 { return start }
            if elapsed >= duration { return end }
            let u = CGFloat(elapsed / duration)
            return position(progress: u)
        }

        /// Exact velocity (points / second) at monotonic timestamp `now`.
        func velocity(at now: Double) -> CGVector {
            guard duration > 0 else { return .zero }
            let elapsed = now - startedAt
            if elapsed < 0 || elapsed >= duration { return .zero }
            let u = CGFloat(elapsed / duration)
            return velocity(progress: u)
        }

        /// Position for normalized time `u` in [0, 1].
        func position(progress u: CGFloat) -> CGPoint {
            let u = min(max(u, 0), 1)
            if hasInitialVelocity {
                // Damped Hermite interpolation: exact P(0)=start, P'(0)=startVelocity, P(1)=end, P'(1)=0.
                let u2 = u * u, u3 = u2 * u
                let h00 = 2 * u3 - 3 * u2 + 1
                let h10 = (u3 - 2 * u2 + u) / (1 + decay * u)
                let h01 = -2 * u3 + 3 * u2
                let T = CGFloat(duration)
                return CGPoint(
                    x: h00 * start.x + h10 * T * startVelocity.dx + h01 * end.x,
                    y: h00 * start.y + h10 * T * startVelocity.dy + h01 * end.y
                )
            } else {
                let u = launch(u).time
                let oneMinusU = 1 - u
                let s = 1 - oneMinusU * oneMinusU * (1 + 0.4 * u)
                let dx = end.x - start.x, dy = end.y - start.y
                // Lateral arc vanishes cleanly at u=0 and u=1 with zero end derivative.
                let arc = 4 * u * oneMinusU * oneMinusU * bend
                return CGPoint(
                    x: start.x + dx * s - dy * arc,
                    y: start.y + dy * s + dx * arc
                )
            }
        }

        /// Analytical derivative dP/dt in points / second at normalized time `u` in [0, 1].
        func velocity(progress u: CGFloat) -> CGVector {
            guard duration > 0 else { return .zero }
            let u = min(max(u, 0), 1)
            let invT = 1 / CGFloat(duration)
            if hasInitialVelocity {
                let u2 = u * u
                let dh00 = 6 * u2 - 6 * u
                let k = decay, denominator = 1 + k * u
                let dh10 = (3 * u2 - 4 * u + 1) / denominator
                    - k * u * (1 - u) * (1 - u) / (denominator * denominator)
                let dh01 = -6 * u2 + 6 * u
                let T = CGFloat(duration)
                return CGVector(
                    dx: (dh00 * start.x + dh10 * T * startVelocity.dx + dh01 * end.x) * invT,
                    dy: (dh00 * start.y + dh10 * T * startVelocity.dy + dh01 * end.y) * invT
                )
            } else {
                let (u, rate) = launch(u)
                let oneMinusU = 1 - u
                let ds = oneMinusU * (1.6 + 1.2 * u)
                // d/du [4 u (1-u)^2] = 4 (1-u)(1-3u)
                let dArc = 4 * oneMinusU * (1 - 3 * u) * bend
                let dx = end.x - start.x, dy = end.y - start.y
                return CGVector(
                    dx: (dx * ds - dy * dArc) * invT * rate,
                    dy: (dy * ds + dx * dArc) * invT * rate
                )
            }
        }

        /// Samples `steps + 1` points along the trajectory for Core Animation keyframes.
        func samplePoints(steps: Int = 112) -> [CGPoint] {
            let count = max(2, steps)
            return (0...count).map { idx in
                position(progress: CGFloat(idx) / CGFloat(count))
            }
        }
    }

    /// Creates a new flight or smoothly retargets an active one without a stop or velocity jump.
    /// Returns `(flight, reusedExisting)` where `reusedExisting == true` means the cursor was
    /// already gliding to `target` and callers should simply await the remaining time.
    static func plan(
        from fallbackStart: CGPoint,
        to target: CGPoint,
        current: Flight?,
        now: Double,
        isBrisk: Bool,
        reduceMotion: Bool
    ) -> (flight: Flight, reused: Bool) {
        if !reduceMotion, let current, current.isActive(at: now), current.isHeading(to: target) {
            return (current, true)
        }

        let start: CGPoint
        let startVelocity: CGVector
        if let current, current.isActive(at: now), !reduceMotion {
            start = current.position(at: now)
            startVelocity = current.velocity(at: now)
        } else {
            start = current?.end ?? fallbackStart
            startVelocity = .zero
        }

        let dx = target.x - start.x, dy = target.y - start.y
        let distance = hypot(dx, dy)
        let alignedSpeed: CGFloat
        if distance > 1 {
            alignedSpeed = max(0, (startVelocity.dx * dx + startVelocity.dy * dy) / distance)
        } else {
            alignedSpeed = 0
        }

        let dur = duration(distance: distance, isBrisk: isBrisk, reduceMotion: reduceMotion, alignedSpeed: alignedSpeed)
        let bend: CGFloat = (hypot(startVelocity.dx, startVelocity.dy) > 1 || reduceMotion)
            ? 0
            : min(0.10, 32 / max(distance, 1))

        let flight = Flight(
            start: start,
            end: target,
            startVelocity: reduceMotion ? .zero : startVelocity,
            startedAt: now,
            duration: dur,
            bend: bend
        )
        return (flight, false)
    }
}
