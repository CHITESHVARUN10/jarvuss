import CoreGraphics

enum CursorButton: String, Equatable, Sendable {
    case left
    case right
}

/// A shape an assistant asks for, drawn with the tool chosen in the app.
enum CursorShape: Equatable, Sendable {
    case line(from: CGPoint, to: CGPoint)
    case rect(CGRect)
    case ellipse(CGRect, segments: Int = 24)
    case polygon([CGPoint])

    /// Converts the geometric shape into one or more ordered mouse stroke polylines.
    func strokes() -> [[CGPoint]] {
        switch self {
        case .line(let a, let b):
            return [[a, b]]
        case .rect(let r):
            guard r.width > 0, r.height > 0 else { return [] }
            let tl = CGPoint(x: r.minX, y: r.minY)
            let tr = CGPoint(x: r.maxX, y: r.minY)
            let br = CGPoint(x: r.maxX, y: r.maxY)
            let bl = CGPoint(x: r.minX, y: r.maxY)
            return [[tl, tr, br, bl, tl]]
        case .ellipse(let r, let segments):
            guard r.width > 0, r.height > 0 else { return [] }
            let count = max(12, segments)
            let cx = r.midX, cy = r.midY, rx = r.width / 2, ry = r.height / 2
            var pts: [CGPoint] = []
            pts.reserveCapacity(count + 1)
            for i in 0...count {
                let theta = (Double(i) / Double(count)) * 2.0 * Double.pi
                pts.append(CGPoint(x: cx + rx * CGFloat(cos(theta)), y: cy + ry * CGFloat(sin(theta))))
            }
            return [pts]
        case .polygon(let vertices):
            guard vertices.count >= 2 else { return [] }
            var closed = vertices
            if closed.first != closed.last, vertices.count >= 3 {
                closed.append(vertices[0])
            }
            return [closed]
        }
    }
}

/// Waits for something to happen: looks at once, then a little less often each time.
enum CursorSettler {
    @MainActor
    static func waitUntil(
        deadline: Duration,
        interrupted: @MainActor () -> Bool,
        initialPoll: Duration = .milliseconds(2),
        maxPoll: Duration = .milliseconds(16),
        check: @MainActor () async -> Bool
    ) async -> Bool {
        let limit = ContinuousClock.now + deadline
        var step = initialPoll
        while !interrupted(), !Task.isCancelled {
            if await check() { return true }
            let remaining = ContinuousClock.now.duration(to: limit)
            guard remaining > .zero else { return false }
            try? await Task.sleep(for: min(remaining, step))
            step = min(maxPoll, step * 2)
        }
        return false
    }
}
