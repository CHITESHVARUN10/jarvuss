import AppKit

/// Coordinates start at the top left and increase downwards.
struct Sketch: Equatable {
    let path: CGPath
    let color: CGColor
    let fills: Bool
    let width: CGFloat
    private(set) var text: String?
    private(set) var textOrigin: CGPoint = .zero
    private(set) var textSize: CGFloat = 0

    private enum Style: Equatable {
        case standard, pen, ink([CGPath]), marker, handwriting
        case arrow(control: CGPoint), bubble(width: CGFloat, tail: CGPoint?)
    }
    private var style: Style = .standard

    init?(_ line: String, bounds: CGRect = CGRect(x: -50, y: -50, width: 200, height: 200)) {
        guard !bounds.isEmpty, !bounds.isInfinite, bounds.maxX.isFinite, bounds.maxY.isFinite,
              line.utf8.prefix(16001).count <= 16000, line.prefix(4001).count <= 4000,
              !line.contains(where: \.isNewline) else { return nil }
        var parser = SketchParser(rest: line.trimmingCharacters(in: .whitespaces)[...], bounds: bounds)
        var ink: CGColor?, weight: CGFloat?, fill = false
        var shape = ""
        while let first = parser.rest.first, first.isLetter || first == "#" {
            let token = parser.rest.prefix { !$0.isWhitespace }
            let word = token.lowercased()
            parser.rest = parser.rest[token.endIndex...].drop(while: \.isWhitespace)
            switch word {
            case "fill":
                guard !fill else { return nil }
                fill = true
            case "thin", "thick":
                guard weight == nil else { return nil }
                weight = word == "thin" ? 2.5 : 10
            case "path", "circle", "ellipse", "rect", "line", "text", "write", "ink", "bubble",
                 "arrow", "underline", "strike", "scribble", "box", "highlight":
                shape = word
            default:
                guard ink == nil, let color = Self.color(named: word) else { return nil }
                ink = color
            }
            if !shape.isEmpty { break }
        }
        color = ink ?? (shape == "highlight" ? Self.color(named: "yellow") : nil) ?? Self.mint
        width = weight ?? 5
        fills = fill
        do {
            switch shape {
            case "text", "write":
                guard !fill, shape == "write" || weight == nil else { return nil }
                textOrigin = try parser.point()
                textSize = try parser.number()
                guard textSize > 0, textSize <= max(bounds.width, bounds.height) / 2 else { return nil }
                text = try parser.words(limit: shape == "write" ? 120 : 80, multiline: shape == "write")
                if shape == "write" { style = .handwriting }
            case "bubble":
                textOrigin = try parser.point()
                let w = try parser.number()
                guard w > 0, w <= bounds.width else { return nil }
                style = .bubble(width: w, tail: try parser.tail())
                text = try parser.words(limit: 400, multiline: true)
            case "ink":
                guard !fill else { return nil }
                style = .ink(try parser.strokes(smooth: true))
            case "highlight", "box", "scribble", "underline", "strike", "arrow":
                guard !fill || ["box", "scribble", "highlight"].contains(shape) else { return nil }
                var pen = Pen(line)
                let start = try parser.point()
                if shape == "arrow" {
                    let end = try parser.point()
                    guard start != end else { return nil }
                    style = .arrow(control: pen.arrow(from: start, to: end, path: parser.path))
                } else {
                    let w = try parser.number()
                    let horizontal = shape == "underline" || shape == "strike"
                    let h = horizontal ? 0 : try parser.number()
                    guard w > 0, horizontal || h > 0,
                          parser.inRange(CGPoint(x: start.x + w, y: start.y + h)) else { return nil }
                    let rect = CGRect(origin: start, size: CGSize(width: w, height: h))
                    pen.draw(shape, in: rect, path: parser.path)
                    style = shape == "highlight" ? .marker : .pen
                }
            default:
                if shape.isEmpty && (ink != nil || fill || weight != nil) { return nil }
                try parser.draw(shape)
                guard parser.validPath else { return nil }
            }
            guard parser.rest.isEmpty else { return nil }
            path = parser.path
        } catch { return nil }
    }

    private static let mint = CGColor(srgbRed: 0.58, green: 0.91, blue: 0.88, alpha: 1)
    private static let colors = [
        "white": 0xffffff, "black": 0x000000, "grey": 0x91959e, "gray": 0x91959e,
        "red": 0xf45358, "orange": 0xff923d, "yellow": 0xffdb53, "green": 0x48c978,
        "teal": 0x29b7ad, "cyan": 0x44d4ee, "blue": 0x4596ff, "indigo": 0x7772ed,
        "purple": 0xb777f5, "pink": 0xff79ae, "brown": 0xb77c57, "gold": 0xe9b139
    ]

    private static func color(named word: String) -> CGColor? {
        if word == "mint" { return mint }
        var value = colors[word]
        if word.hasPrefix("#") {
            let digits = word.dropFirst()
            guard [3, 6].contains(digits.count), digits.allSatisfy(\.isHexDigit) else { return nil }
            let hex = digits.count == 3 ? digits.map { "\($0)\($0)" }.joined() : String(digits)
            value = Int(hex, radix: 16)
        }
        guard let value else { return nil }
        return CGColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                       blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    @MainActor
    func layer(in box: CGRect, scale: CGFloat, animated: Bool) -> CALayer {
        let unit = min(box.width, box.height) / 100
        let map = CGAffineTransform(a: unit, b: 0, c: 0, d: -unit, tx: box.midX - 50 * unit, ty: box.midY + 50 * unit)
        return layer(transform: map, visible: box, scale: scale, animated: animated)
    }

    @MainActor
    func duration(transform: CGAffineTransform) -> Double {
        switch style {
        case .bubble: return 0.37
        case .handwriting: return min(2, max(0.35, Double(text?.count ?? 0) * 0.052))
        default:
            if text != nil { return 0.25 }
            let length = path.sketchLength(transform)
            return min(1.1, max(0.25, length / 880) + (fills && style != .marker ? 0.2 : 0))
        }
    }

    @MainActor
    func layer(transform: CGAffineTransform, visible: CGRect, scale: CGFloat, animated: Bool) -> CALayer {
        var map = transform
        let seconds = animated ? duration(transform: map) : 0
        let unit = hypot(map.a, map.b)
        let layer: CALayer
        switch style {
        case let .bubble(w, tail):
            return bubble(at: textOrigin.applying(map), width: w * unit, tail: tail?.applying(map),
                          visible: visible, scale: scale, seconds: seconds)
        case .handwriting:
            layer = handwriting(at: textOrigin.applying(map), size: textSize * unit, scale: scale, seconds: seconds)
        case .ink(let strokes):
            layer = CALayer()
            let total = max(path.sketchLength(map), 0.0001)
            var delay = 0.0
            for stroke in strokes {
                let time = seconds * (stroke.sketchLength(map) / total)
                if let curve = stroke.copy(using: &map) {
                    layer.addSublayer(inkLayer(curve, scale: scale, seconds: time, delay: delay))
                }
                delay += time
            }
        case .marker:
            let marker = CAShapeLayer()
            guard let mapped = path.copy(using: &map) else { return marker }
            marker.frame = mapped.boundingBoxOfPath.insetBy(dx: -1, dy: -1)
            var local = CGAffineTransform(translationX: -marker.frame.minX, y: -marker.frame.minY)
            marker.path = mapped.copy(using: &local)
            marker.fillColor = color.copy(alpha: width == 10 ? 0.44 : width == 2.5 ? 0.31 : 0.38)
            marker.contentsScale = scale
            marker.sweep(over: marker.bounds, seconds: seconds)
            return marker
        case .arrow(let control):
            layer = CALayer()
            guard let shaft = path.copy(using: &map) else { return layer }
            let head = arrowHead(at: shaft.currentPoint, control: control.applying(map))
            layer.addSublayer(stroke(shaft, scale: scale, seconds: seconds * 0.77))
            layer.addSublayer(stroke(head, scale: scale, seconds: seconds * 0.23, delay: seconds * 0.77))
        case .standard, .pen:
            if let text {
                let size = min(2048, max(0.5, textSize * unit))
                let font = Self.rounded(size, weight: .semibold)
                let label = Self.label(text, font: font, color: color, at: textOrigin.applying(map), scale: scale)
                label.animate("opacity", from: 0, key: "fade", seconds: seconds)
                layer = label
            } else {
                layer = stroke(path.copy(using: &map) ?? path, scale: scale, seconds: seconds)
            }
        }
        layer.contentsScale = scale
        layer.shadowOpacity = style == .standard ? 0.55 : 0.2
        layer.shadowRadius = style == .standard ? 4 : 1.5
        layer.shadowOffset = .zero
        return layer
    }

    private func arrowHead(at p: CGPoint, control: CGPoint) -> CGPath {
        let length = p.distance(to: control)
        let size = min(length * 0.55, 12 + width * 1.9)
        let angle = atan2(p.y - control.y, p.x - control.x)
        func wing(_ turn: CGFloat, _ fraction: CGFloat) -> CGPoint {
            CGPoint(x: p.x - size * fraction * cos(angle + turn), y: p.y - size * fraction * sin(angle + turn))
        }
        let head = CGMutablePath()
        head.move(to: wing(-0.52, 1.06))
        head.addQuadCurve(to: p, control: wing(-0.39, 0.46))
        head.addQuadCurve(to: wing(0.54, 0.96), control: wing(0.44, 0.5))
        return head
    }

    @MainActor
    private func stroke(_ path: CGPath, scale: CGFloat, seconds: Double, delay: Double = 0) -> CAShapeLayer {
        let stroke = CAShapeLayer()
        stroke.contentsScale = scale
        stroke.path = path
        stroke.lineWidth = width
        stroke.lineCap = .round
        stroke.lineJoin = .round
        stroke.strokeColor = color
        stroke.fillColor = nil
        let drawTime = fills && seconds > 0 ? seconds - 0.2 : seconds
        stroke.animate("strokeEnd", from: 0, key: "draw", seconds: drawTime, delay: delay)
        if fills {
            stroke.strokeColor = NSColor(cgColor: color)?.blended(withFraction: 0.18, of: .black)?.cgColor ?? color
            stroke.fillColor = color.copy(alpha: 0.85)
            if let clear = color.copy(alpha: 0) {
                stroke.animate("fillColor", from: clear, key: "fill", seconds: seconds - drawTime, delay: drawTime)
            }
        }
        return stroke
    }

    @MainActor
    private func inkLayer(_ curve: CGPath, scale: CGFloat, seconds: Double, delay: Double) -> CALayer {
        let ink = CAShapeLayer()
        ink.contentsScale = scale
        ink.frame = curve.boundingBoxOfPath.insetBy(dx: -width, dy: -width)
        var local = CGAffineTransform(translationX: -ink.frame.minX, y: -ink.frame.minY)
        guard let curve = curve.copy(using: &local) else { return ink }
        ink.path = curve.penOutline(width: width)
        ink.fillColor = color
        if seconds > 0 {
            let mask = CAShapeLayer()
            mask.contentsScale = scale
            mask.frame = ink.bounds
            mask.path = curve
            mask.fillColor = nil
            mask.strokeColor = NSColor.black.cgColor
            mask.lineWidth = width * 1.35 + 1
            mask.lineCap = .round
            mask.lineJoin = .round
            mask.animate("strokeEnd", from: 0, key: "draw", seconds: seconds, delay: delay)
            ink.mask = mask
        }
        return ink
    }

    private static func rounded(_ size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    }

    @MainActor
    private static func label(_ text: String, font: NSFont, color: CGColor, at p: CGPoint, scale: CGFloat) -> CATextLayer {
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor(cgColor: color) ?? .white])
        let bounds = string.size()
        let label = CATextLayer()
        label.string = string
        label.contentsScale = scale
        label.frame = CGRect(x: p.x, y: p.y - ceil(bounds.height), width: ceil(bounds.width) + 2, height: ceil(bounds.height))
        return label
    }

    @MainActor
    private func handwriting(at origin: CGPoint, size: CGFloat, scale: CGFloat, seconds: Double) -> CALayer {
        let size = min(2048, max(0.5, size))
        let names = width < 5 ? ["Noteworthy-Light", "BradleyHandITCTT-Bold", "SnellRoundhand"]
                              : ["BradleyHandITCTT-Bold", "Noteworthy-Light", "SnellRoundhand"]
        let font = names.lazy.compactMap { NSFont(name: $0, size: size) }.first ?? Self.rounded(size, weight: .medium)
        let layer = CALayer()
        let lines = (text ?? "").components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        let count = max(1, lines.reduce(0) { $0 + $1.count })
        var delay = 0.0
        for (i, line) in lines.enumerated() where !line.isEmpty {
            let p = CGPoint(x: origin.x, y: origin.y - CGFloat(i) * size * 1.28)
            let label = Self.label(line, font: font, color: color, at: p, scale: scale)
            label.frame.size.width += size * 0.24
            if width > 5, let string = label.string as? NSAttributedString {
                let styled = NSMutableAttributedString(attributedString: string)
                styled.addAttribute(.strokeWidth, value: -2.0, range: NSRange(location: 0, length: styled.length))
                label.string = styled
            }
            let time = seconds * Double(line.count) / Double(count)
            label.sweep(over: label.bounds, seconds: time, delay: delay)
            layer.addSublayer(label)
            delay += time
        }
        return layer
    }

    @MainActor
    private func bubble(at origin: CGPoint, width requested: CGFloat, tail: CGPoint?, visible: CGRect,
                        scale: CGFloat, seconds: Double) -> CALayer {
        let panel = CAShapeLayer()
        guard !visible.isInfinite, visible.width > 4, visible.height > 4, let text else { return panel }
        let area = visible.insetBy(dx: 2, dy: 2)
        let pad = min(16, area.width * 0.08)
        let inset = min(11, area.height * 0.08)
        var w = min(area.width, max(90, requested))
        var font = Self.rounded(16, weight: .medium)
        var leading: CGFloat = 21
        let parts = text.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        var columns = 1
        var fit: CGFloat = 1
        var columnWidth: CGFloat { (w - pad) / CGFloat(columns) }
        func lines() -> [String] {
            var rows = [String]()
            for part in parts {
                if part.isEmpty { rows.append(""); continue }
                let string = NSAttributedString(string: part, attributes: [.font: font])
                let typesetter = CTTypesetterCreateWithAttributedString(string)
                var index = 0
                while index < string.length {
                    let suggested = CTTypesetterSuggestLineBreak(typesetter, index, (columnWidth - pad) / fit)
                    let count = suggested > 0 ? suggested : (part as NSString).rangeOfComposedCharacterSequence(at: index).length
                    let range = NSRange(location: index, length: count)
                    rows.append(string.attributedSubstring(from: range).string.trimmingCharacters(in: .whitespaces))
                    index += count
                }
            }
            return rows
        }
        var rows = lines()
        var perColumn: Int { (rows.count + columns - 1) / columns }
        var height: CGFloat { CGFloat(perColumn) * leading * fit + 2 * inset }
        while height > area.height && w < area.width {
            w = min(area.width, w * 1.5)
            rows = lines()
        }
        if height > area.height {
            font = Self.rounded(15, weight: .medium)
            leading = 19
            rows = lines()
            while height > area.height && columns < parts.count && columnWidth > 2 * pad + 36 {
                columns += 1
                rows = lines()
            }
        }
        // Only reduce the final layout if the entire screen cannot hold it at 15 pt.
        while height > area.height && fit > 0.01 {
            fit *= 0.9
            rows = lines()
        }
        let h = min(height, area.height)
        let x = min(max(area.minX, origin.x), area.maxX - w)
        let y = min(max(area.minY, origin.y - h), area.maxY - h)
        let body = CGRect(x: x, y: y, width: w, height: h)
        let tip = tail.map { CGPoint(x: min(area.maxX, max(area.minX, $0.x)), y: min(area.maxY, max(area.minY, $0.y))) }
        let frame = tip.map { body.union(CGRect(origin: $0, size: .zero)) } ?? body
        let rect = body.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let radius = min(15, w / 4, h / 4)
        var outline = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        if let tip, !body.contains(tip) {
            let p = CGPoint(x: tip.x - frame.minX, y: tip.y - frame.minY)
            let vertical = max(rect.minY - p.y, p.y - rect.maxY) > max(rect.minX - p.x, p.x - rect.maxX)
            let span = min(10, (vertical ? w : h) / 2 - radius)
            let triangle = CGMutablePath()
            if vertical {
                let base = min(rect.maxX - radius - span, max(rect.minX + radius + span, p.x))
                let edge = p.y < rect.minY ? rect.minY + 1 : rect.maxY - 1
                triangle.move(to: CGPoint(x: base - span, y: edge))
                triangle.addLine(to: CGPoint(x: base + span, y: edge))
            } else {
                let base = min(rect.maxY - radius - span, max(rect.minY + radius + span, p.y))
                let edge = p.x < rect.minX ? rect.minX + 1 : rect.maxX - 1
                triangle.move(to: CGPoint(x: edge, y: base - span))
                triangle.addLine(to: CGPoint(x: edge, y: base + span))
            }
            triangle.addLine(to: p)
            triangle.closeSubpath()
            outline = outline.union(triangle)
        }
        panel.frame = frame
        panel.contentsScale = scale
        panel.path = outline
        panel.fillColor = fills ? color.copy(alpha: 0.95) : CGColor(srgbRed: 0.062, green: 0.071, blue: 0.094, alpha: 0.95)
        panel.strokeColor = color
        panel.lineWidth = width / 4
        panel.lineJoin = .round
        panel.shadowPath = outline
        panel.shadowOpacity = 0.27
        panel.shadowRadius = 9
        panel.shadowOffset = CGSize(width: 0, height: -3)
        let foreground = fills && color.sketchLuminance > 0.18 ? NSColor.black : .white
        for (i, row) in rows.enumerated() where !row.isEmpty {
            let p = CGPoint(x: rect.minX + pad + CGFloat(i / perColumn) * columnWidth,
                            y: rect.maxY - inset - CGFloat(i % perColumn) * leading * fit)
            let label = Self.label(row, font: font, color: foreground.cgColor, at: p, scale: scale)
            label.anchorPoint = CGPoint(x: 0, y: 1)
            label.position = p
            let factor = min(fit, columnWidth / label.bounds.width)
            label.setAffineTransform(CGAffineTransform(scaleX: factor, y: factor))
            panel.addSublayer(label)
        }
        if seconds > 0 {
            let spring = CASpringAnimation(keyPath: "transform.scale")
            spring.fromValue = 0.9
            spring.toValue = 1
            spring.stiffness = 320
            spring.damping = 24
            spring.duration = seconds
            panel.add(spring, forKey: "pop")
        }
        return panel
    }
}

private extension CGColor {
    var sketchLuminance: CGFloat {
        guard let rgb = components, rgb.count >= 3 else { return 0 }
        func linear(_ v: CGFloat) -> CGFloat { v < 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(rgb[0]) + 0.7152 * linear(rgb[1]) + 0.0722 * linear(rgb[2])
    }
}
@MainActor
private extension CALayer {
    func animate(_ property: String, from: Any, key: String, seconds: Double, delay: Double = 0) {
        guard seconds > 0 else { return }
        let animation = CABasicAnimation(keyPath: property)
        animation.fromValue = from
        animation.duration = seconds
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        if delay > 0 {
            animation.beginTime = CACurrentMediaTime() + delay
            animation.fillMode = .backwards
        }
        add(animation, forKey: key)
    }

    func sweep(over rect: CGRect, seconds: Double, delay: Double = 0) {
        guard seconds > 0 else { return }
        let reveal = CALayer()
        reveal.anchorPoint = CGPoint(x: 0, y: 0.5)
        reveal.frame = rect.insetBy(dx: -1, dy: -1)
        reveal.backgroundColor = NSColor.black.cgColor
        reveal.animate("transform.scale.x", from: 0, key: "sweep", seconds: seconds, delay: delay)
        mask = reveal
    }
}

private extension CGPath {
    func sketchLength(_ transform: CGAffineTransform) -> CGFloat {
        var total: CGFloat = 0, start = CGPoint.zero, pen = CGPoint.zero
        applyWithBlock { element in
            let step = element.pointee
            if step.type == .moveToPoint {
                start = step.points[0].applying(transform)
                pen = start
            } else {
                let count = step.type == .addCurveToPoint ? 3 : step.type == .addQuadCurveToPoint ? 2 : 1
                for i in 0..<count {
                    let next = step.type == .closeSubpath ? start : step.points[i].applying(transform)
                    total += pen.distance(to: next)
                    pen = next
                }
            }
        }
        return total
    }

    // Wider at slow turns. The two edges narrow together at the pen lifts.
    func penOutline(width: CGFloat) -> CGPath {
        var samples = [CGPoint](), distances = [CGFloat](), pressures = [CGFloat]()
        var distance: CGFloat = 0
        applyWithBlock { element in
            let step = element.pointee
            guard let a = samples.last else {
                samples.append(step.points[0])
                distances.append(0)
                pressures.append(1)
                return
            }
            guard step.type == .addCurveToPoint else { return }
            let b = step.points[0], c = step.points[1], d = step.points[2]
            let speed = a.distance(to: d)
            let pressure = 0.76 + 0.45 / (1 + speed / 45)
            let previous = pressures.last ?? 1
            for i in 1...16 {
                let t = (1 - cos(.pi * CGFloat(i) / 16)) / 2
                let mid = b.toward(c, t)
                let p = a.toward(b, t).toward(mid, t).toward(mid.toward(c.toward(d, t), t), t)
                distance += (samples.last ?? a).distance(to: p)
                samples.append(p)
                distances.append(distance)
                pressures.append(previous + (pressure - previous) * t)
            }
        }
        let taper = max(0.001, min(width * 4.5, distance * 0.35))
        var left = [CGPoint](), right = [CGPoint]()
        for (i, p) in samples.enumerated() {
            let a = samples[max(0, i - 1)], b = samples[min(i + 1, samples.count - 1)]
            let t = min(1, min(distances[i], distance - distances[i]) / taper)
            let radius = width * 0.5 * pressures[i] * (0.18 + 0.82 * t * (2 - t))
            let k = radius / max(0.0001, a.distance(to: b))
            let dx = (b.y - a.y) * k, dy = (a.x - b.x) * k
            left.append(CGPoint(x: p.x + dx, y: p.y + dy))
            right.append(CGPoint(x: p.x - dx, y: p.y - dy))
        }
        let path = CGMutablePath()
        path.addLines(between: left + right.reversed())
        path.closeSubpath()
        return path
    }
}
private extension CGPoint {
    func toward(_ p: CGPoint, _ fraction: CGFloat) -> CGPoint {
        CGPoint(x: x + (p.x - x) * fraction, y: y + (p.y - y) * fraction)
    }

    func distance(to p: CGPoint) -> CGFloat { hypot(p.x - x, p.y - y) }
}

private struct Pen {
    private var seed: UInt64

    init(_ line: String) {
        seed = line.utf8.reduce(14695981039346656037) { ($0 ^ UInt64($1)) &* 1099511628211 }
    }

    mutating func jitter(_ amount: CGFloat) -> CGFloat {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return amount * (CGFloat(seed >> 32) / 2147483648 - 1)
    }

    // Centripetal Catmull-Rom tangents, expressed as cubic Bézier handles.
    static func smooth(_ points: [CGPoint], into path: CGMutablePath) {
        func handle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> CGPoint {
            let u = sqrt(a.distance(to: b)), v = sqrt(b.distance(to: c))
            guard u > 0, v > 0 else { return b.toward(c, 1 / 3) }
            let p = b.toward(c, u / (3 * (u + v)))
            let k = v * v / (3 * u * (u + v))
            return CGPoint(x: p.x + (b.x - a.x) * k, y: p.y + (b.y - a.y) * k)
        }
        path.move(to: points[0])
        for i in 1..<points.count {
            let a = points[max(0, i - 2)], b = points[i - 1], c = points[i], d = points[min(i + 1, points.count - 1)]
            path.addCurve(to: c, control1: handle(a, b, c), control2: handle(d, c, b))
        }
    }

    mutating func arrow(from a: CGPoint, to b: CGPoint, path: CGMutablePath) -> CGPoint {
        let bend = 0.17 + jitter(0.045)
        let mid = a.toward(b, 0.55)
        let control = CGPoint(x: mid.x + (b.y - a.y) * bend, y: mid.y - (b.x - a.x) * bend)
        path.move(to: a)
        path.addQuadCurve(to: b, control: control)
        return control
    }

    mutating func draw(_ shape: String, in r: CGRect, path: CGMutablePath) {
        let w = r.width, h = r.height
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x, y: r.minY + y) }
        switch shape {
        case "highlight":
            let end = min(w * 0.24, h * 0.44)
            path.move(to: point(end, 0))
            path.addQuadCurve(to: point(w - end * 0.5, h * 0.025), control: point(w * 0.51, jitter(h * 0.07)))
            path.addCurve(to: point(w - end, h * 0.98), control1: point(w + end * 0.4, 0),
                          control2: point(w - end * 0.1, h * 0.94))
            path.addQuadCurve(to: point(end * 0.4, h), control: point(w * 0.4, h + jitter(h * 0.065)))
            path.addCurve(to: point(end, 0), control1: point(-end * 0.4, h), control2: point(end * 0.2, h * 0.03))
            path.closeSubpath()
        case "box":
            let j = min(w, h) * 0.052
            let corners = [point(0, 0), point(w, jitter(j * 0.6)), point(w + jitter(j * 0.45), h),
                           point(jitter(j * 0.5), h + jitter(j * 0.45)), point(0, 0)]
            path.move(to: corners[0])
            for (a, b) in zip(corners, corners.dropFirst()) {
                func offset(_ p: CGPoint, _ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
                    CGPoint(x: p.x + dx, y: p.y + dy)
                }
                path.addCurve(to: b, control1: offset(a.toward(b, 0.29), jitter(j), jitter(j)),
                              control2: offset(a.toward(b, 0.74), jitter(j), jitter(j)))
            }
            path.closeSubpath()
        case "scribble":
            let phase = -1.95 + jitter(0.28)
            var points = [CGPoint]()
            for i in 0...19 {
                let angle = phase + CGFloat(i) * .pi / 8
                let radius = 0.47 + CGFloat(i) * 0.003 + jitter(0.014)
                points.append(point(w * (0.5 + radius * cos(angle)), h * (0.5 + radius * sin(angle) - 0.04 * cos(angle))))
            }
            Self.smooth(points, into: path)
        default:
            let strike = shape == "strike"
            let amplitude = w * (strike ? 0.007 : 0.011)
            var points = [CGPoint]()
            for i in 0...7 {
                let t = CGFloat(i) / 7
                let wave = strike ? -2.8 * t + sin(2.2 * .pi * t) : sin(3.6 * .pi * t)
                points.append(point(w * t, amplitude * (wave + jitter(0.45))))
            }
            Self.smooth(points, into: path)
        }
    }
}
private struct SketchParser {
    var rest: Substring
    let bounds: CGRect
    let path = CGMutablePath()
    var afterNumber = false
    var packed = false
    enum Failure: Error { case invalid }

    mutating func draw(_ shape: String) throws {
        switch shape {
        case "path":
            packed = true
            try svg()
        case "circle", "ellipse":
            let c = try point(), rx = try number(), ry = shape == "circle" ? rx : try number()
            guard rx > 0, ry > 0, rx <= bounds.width / 2, ry <= bounds.height / 2 else { throw Failure.invalid }
            path.addEllipse(in: CGRect(x: c.x - rx, y: c.y - ry, width: 2 * rx, height: 2 * ry))
        case "rect":
            let p = try point(), w = try number(), h = try number()
            let r = rest.isEmpty ? 0 : try number()
            guard w > 0, h > 0, w <= bounds.width, h <= bounds.height, r >= 0 else { throw Failure.invalid }
            let radius = min(r, w / 2, h / 2)
            path.addRoundedRect(in: CGRect(x: p.x, y: p.y, width: w, height: h), cornerWidth: radius, cornerHeight: radius)
        case "line":
            path.move(to: try point())
            path.addLine(to: try point())
        default:
            _ = try strokes(smooth: false)
        }
    }

    mutating func words(limit: Int, multiline: Bool) throws -> String {
        guard rest.first?.isWhitespace == true else { throw Failure.invalid }
        spaces()
        guard (1...limit).contains(rest.count),
              !multiline || rest.contains(where: { !$0.isWhitespace && $0 != "|" }) else { throw Failure.invalid }
        defer { rest = "" }
        return String(rest)
    }

    mutating func tail() throws -> CGPoint? {
        let next = rest.drop { $0.isWhitespace || $0 == "," }
        if next.first?.lowercased() != "n" { return try point() }
        for _ in 0..<2 {
            try separator()
            let word = rest.prefix { !$0.isWhitespace && $0 != "," }
            guard word.lowercased() == "none" else { throw Failure.invalid }
            rest = rest[word.endIndex...]
        }
        return nil
    }

    mutating func strokes(smooth: Bool) throws -> [CGPath] {
        var strokes = [CGPath]()
        repeat {
            var points = [try legacyPoint()]
            repeat {
                guard rest.first?.isWhitespace == true else { throw Failure.invalid }
                let p = try legacyPoint()
                if !smooth || p != points.last { points.append(p) }
            } while !rest.isEmpty && rest.drop(while: \.isWhitespace).first != ";"
            if smooth {
                guard points.count > 1, strokes.count < 64 else { throw Failure.invalid }
                let stroke = CGMutablePath()
                Pen.smooth(points, into: stroke)
                strokes.append(stroke)
                path.addPath(stroke)
            } else {
                path.move(to: points[0])
                for p in points.dropFirst() { path.addLine(to: p) }
            }
            spaces()
        } while take(";")
        return strokes
    }

    var validPath: Bool {
        var segments = 0, visible = false, valid = true, pen = CGPoint.zero
        path.applyWithBlock { element in
            let step = element.pointee
            if step.type == .moveToPoint {
                pen = step.points[0]
                return
            }
            segments += 1
            if step.type == .closeSubpath { return }
            let count = step.type == .addCurveToPoint ? 3 : step.type == .addQuadCurveToPoint ? 2 : 1
            for i in 0..<count {
                let p = step.points[i]
                if !inRange(p) { valid = false }
                if p != pen { visible = true }
                pen = p
            }
        }
        return valid && visible && segments <= 1500
    }

    func inRange(_ p: CGPoint) -> Bool {
        p.x >= bounds.minX && p.x <= bounds.maxX && p.y >= bounds.minY && p.y <= bounds.maxY
    }

    mutating func legacyPoint() throws -> CGPoint {
        afterNumber = false
        let x = try number()
        spaces()
        guard rest.first == "," else { throw Failure.invalid }
        let p = try CGPoint(x: x, y: number())
        guard inRange(p) else { throw Failure.invalid }
        return p
    }

    mutating func point(from origin: CGPoint = .zero) throws -> CGPoint {
        let p = try CGPoint(x: origin.x + number(), y: origin.y + number())
        guard inRange(p) else { throw Failure.invalid }
        return p
    }

    mutating func spaces() {
        rest = rest.drop(while: \.isWhitespace)
    }

    mutating func take(_ character: Character) -> Bool {
        guard rest.first == character else { return false }
        rest.removeFirst()
        return true
    }

    mutating func separator() throws {
        let space = rest.first?.isWhitespace == true
        spaces()
        if afterNumber {
            if take(",") { spaces() }
            else if !space && !packed { throw Failure.invalid }
        }
        afterNumber = true
    }

    mutating func digits() -> Bool {
        let start = rest.startIndex
        while let c = rest.first, c.isASCII && c.isNumber { rest.removeFirst() }
        return rest.startIndex != start
    }

    mutating func number() throws -> CGFloat {
        try separator()
        let input = rest
        if !take("-") { _ = take("+") }
        var any = digits()
        if take(".") { any = digits() || any }
        guard any else { throw Failure.invalid }
        if take("e") || take("E") {
            if !take("-") { _ = take("+") }
            guard digits() else { throw Failure.invalid }
        }
        guard let n = Double(input[..<rest.startIndex]), n.isFinite else { throw Failure.invalid }
        return CGFloat(n)
    }

    mutating func flag() throws -> Bool {
        try separator()
        if take("1") { return true }
        if take("0") { return false }
        throw Failure.invalid
    }

    mutating func svg() throws {
        var command: Character?
        var cubic: CGPoint?, quadratic: CGPoint?
        var segments = 0
        while !rest.isEmpty {
            spaces()
            if let c = rest.first, c.isASCII && c.isLetter {
                command = rest.removeFirst()
                afterNumber = false
            }
            guard let op = command, !path.isEmpty || op == "M" || op == "m" else { throw Failure.invalid }
            if op != "M" && op != "m" { segments += 1 }
            guard segments <= 1500 else { throw Failure.invalid }
            let pen = path.currentPoint, origin = op.isLowercase ? pen : .zero
            func reflect(_ control: CGPoint?) -> CGPoint {
                guard let control else { return pen }
                return CGPoint(x: 2 * pen.x - control.x, y: 2 * pen.y - control.y)
            }
            let previousCubic = cubic, previousQuadratic = quadratic
            cubic = nil
            quadratic = nil
            switch op.uppercased() {
            case "M":
                path.move(to: try point(from: origin))
                command = op == "M" ? "L" : "l"
            case "L":
                path.addLine(to: try point(from: origin))
            case "H":
                let x = try origin.x + number()
                guard x >= bounds.minX, x <= bounds.maxX else { throw Failure.invalid }
                path.addLine(to: CGPoint(x: x, y: pen.y))
            case "V":
                let y = try origin.y + number()
                guard y >= bounds.minY, y <= bounds.maxY else { throw Failure.invalid }
                path.addLine(to: CGPoint(x: pen.x, y: y))
            case "C", "S":
                let a = op.uppercased() == "C" ? try point(from: origin) : reflect(previousCubic)
                let b = try point(from: origin)
                path.addCurve(to: try point(from: origin), control1: a, control2: b)
                cubic = b
            case "Q", "T":
                let a = op.uppercased() == "Q" ? try point(from: origin) : reflect(previousQuadratic)
                path.addQuadCurve(to: try point(from: origin), control: a)
                quadratic = a
            case "A":
                let rx = try number(), ry = try number(), angle = try number()
                let large = try flag(), sweep = try flag()
                try arc(from: pen, to: point(from: origin), rx: rx, ry: ry, angle: angle, large: large, sweep: sweep)
            case "Z":
                path.closeSubpath()
                command = nil
            default: throw Failure.invalid
            }
        }
    }

    /// Work on a unit circle, then rotate and stretch each quarter turn back into place.
    func arc(from p: CGPoint, to q: CGPoint, rx: CGFloat, ry: CGFloat, angle: CGFloat, large: Bool, sweep: Bool) throws {
        guard rx >= 0, ry >= 0 else { throw Failure.invalid }
        if p == q { return }
        if rx == 0 || ry == 0 { return path.addLine(to: q) }
        let phi = angle.truncatingRemainder(dividingBy: 360) * .pi / 180
        let c = cos(phi), s = sin(phi), dx = (p.x - q.x) / 2, dy = (p.y - q.y) / 2
        let x = (c * dx + s * dy) / rx, y = (c * dy - s * dx) / ry
        let distance = hypot(x, y)
        guard distance.isFinite, distance > 0 else { throw Failure.invalid }

        // SVG grows both radii together if the endpoints are too far apart.
        let grow = max(1, distance), u = x / grow, v = y / grow
        let offset = (large == sweep ? -1.0 : 1.0) * sqrt(max(0, 1 - distance * distance))
        let cx = y / distance * offset, cy = -x / distance * offset
        let start = atan2(v - cy, u - cx)
        var turn = atan2(-v - cy, -u - cx) - start
        if sweep && turn < 0 { turn += 2 * .pi }
        if !sweep && turn > 0 { turn -= 2 * .pi }
        guard turn.isFinite else { throw Failure.invalid }
        let steps = max(1, Int(ceil(abs(turn) / (.pi / 2))))
        let delta = turn / CGFloat(steps), k = 4 / 3 * tan(delta / 4)
        func map(_ a: CGFloat, _ tangent: CGFloat) throws -> CGPoint {
            let ex = (cos(a) - tangent * sin(a) + cx) * rx * grow
            let ey = (sin(a) + tangent * cos(a) + cy) * ry * grow
            let point = CGPoint(x: (p.x + q.x) / 2 + c * ex - s * ey, y: (p.y + q.y) / 2 + s * ex + c * ey)
            guard inRange(point) else { throw Failure.invalid }
            return point
        }
        for i in 0..<steps {
            let a = start + CGFloat(i) * delta, b = a + delta
            let end = i == steps - 1 ? q : try map(b, 0)
            path.addCurve(to: end, control1: try map(a, k), control2: try map(b, -k))
        }
    }
}
