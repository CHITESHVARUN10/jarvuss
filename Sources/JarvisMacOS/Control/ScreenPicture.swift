import AppKit
import ScreenCaptureKit
import Vision

/// Positions in a window as whole numbers, so words, pictures and clicks agree.
struct WindowScale: Equatable {
    let frame: CGRect
    /// The longest side is at most this many units.
    static let longest: CGFloat = 1280

    var ratio: CGFloat { min(1, Self.longest / max(frame.width, frame.height, 1)) }
    var size: CGSize { CGSize(width: (frame.width * ratio).rounded(), height: (frame.height * ratio).rounded()) }

    func units(_ point: CGPoint) -> CGPoint {
        CGPoint(x: ((point.x - frame.minX) * ratio).rounded(), y: ((point.y - frame.minY) * ratio).rounded())
    }
    /// Nil outside the window.
    func screen(_ units: CGPoint) -> CGPoint? {
        let point = CGPoint(x: frame.minX + units.x / ratio, y: frame.minY + units.y / ratio)
        return frame.contains(point) ? point : nil
    }
}

/// A picture of one window, kept in memory only.
@MainActor
enum ScreenPicture {
    static var isAllowed: Bool { CGPreflightScreenCaptureAccess() }

    static func take(_ app: NSRunningApplication, scale: WindowScale) async -> (jpeg: Data, words: [ScreenElement])? {
        guard isAllowed, let number = PageScroller.number(app.processIdentifier, scale.frame, exact: true),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == CGWindowID(number) }) else { return nil }
        let settings = SCStreamConfiguration()
        settings.width = Int(scale.size.width)
        settings.height = Int(scale.size.height)
        settings.showsCursor = false
        settings.ignoreShadowsSingleWindow = true
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: settings),
              let words = await read(image),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.72]) else { return nil }
        return (jpeg, words)
    }

    /// One part of the window at full sharpness, with a ruler in the units of the whole picture.
    static func zoom(_ app: NSRunningApplication, scale: WindowScale, area: CGRect) async -> (jpeg: Data, words: [ScreenElement])? {
        let area = area.intersection(CGRect(origin: .zero, size: scale.size)).integral
        guard isAllowed, !area.isNull, area.width >= 8, area.height >= 8, let number = PageScroller.number(app.processIdentifier, scale.frame, exact: true),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == CGWindowID(number) }) else { return nil }
        let settings = SCStreamConfiguration(), sharp = 2 / scale.ratio
        (settings.width, settings.height) = (Int(scale.size.width * sharp), Int(scale.size.height * sharp))
        (settings.showsCursor, settings.ignoreShadowsSingleWindow) = (false, true)
        guard let whole = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: settings),
              let part = whole.cropping(to: CGRect(x: area.minX * sharp, y: area.minY * sharp, width: area.width * sharp, height: area.height * sharp)),
              let words = await read(part), let image = ruled(part, area: area),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return nil }
        return (jpeg, words)
    }

    /// The distance between two marks of the ruler.
    nonisolated static func ruler(_ length: CGFloat) -> CGFloat { [5, 10, 20, 25, 50, 100, 200].first { length / $0 <= 16 } ?? 400 }

    /// Puts numbered marks along the top and the left side, and thin lines across.
    private static func ruled(_ part: CGImage, area: CGRect) -> CGImage? {
        let margin: CGFloat = 40, times = min(1160 / area.width, 760 / area.height), inner = CGSize(width: (area.width * times).rounded(), height: (area.height * times).rounded())
        let size = CGSize(width: inner.width + margin, height: inner.height + margin)
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(.white)
        context.fill(CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high
        context.draw(part, in: CGRect(x: margin, y: 0, width: inner.width, height: inner.height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let look: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.black]
        context.setStrokeColor(CGColor(red: 1, green: 0, blue: 0.7, alpha: 0.45))
        context.setLineWidth(1)
        let across = max(ruler(area.width), 48 / times), step = [5, 10, 20, 25, 50, 100, 200, 400].first { $0 >= across } ?? 400, down = ruler(area.height)
        for x in stride(from: (area.minX / step).rounded(.up) * step, through: area.maxX, by: step) {
            let at = margin + (x - area.minX) * times
            context.strokeLineSegments(between: [CGPoint(x: at, y: 0), CGPoint(x: at, y: inner.height + 8)])
            NSAttributedString(string: "\(Int(x))", attributes: look).draw(at: CGPoint(x: at - 12, y: inner.height + 12))
        }
        for y in stride(from: (area.minY / down).rounded(.up) * down, through: area.maxY, by: down) {
            let at = inner.height - (y - area.minY) * times
            context.strokeLineSegments(between: [CGPoint(x: margin - 6, y: at), CGPoint(x: size.width, y: at)])
            NSAttributedString(string: "\(Int(y))", attributes: look).draw(at: CGPoint(x: 1, y: at - 9))
        }
        return context.makeImage()
    }

    /// A small grey copy of the window. Drawing areas and some documents show changes only to the eye.
    static func glance(_ app: NSRunningApplication, _ frame: CGRect) async -> [UInt8]? {
        guard isAllowed, let number = PageScroller.number(app.processIdentifier, frame, exact: true),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == CGWindowID(number) }) else { return nil }
        let settings = SCStreamConfiguration(), width = Int(frame.width / 2), height = Int(frame.height / 2)
        (settings.width, settings.height, settings.showsCursor, settings.ignoreShadowsSingleWindow) = (width, height, false, true)
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: settings) else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }

    /// A blinking caret is not a change. `area` leaves out the rest of the window, such as a status bar that shows the
    /// pointer's place; it is in points from the window's corner, and `width` is the window's.
    nonisolated static func differs(_ before: [UInt8]?, _ now: [UInt8]?, width: CGFloat = 0, area: CGRect? = nil) -> Bool {
        guard let before, let now, before.count == now.count else { return false }
        var count = 0
        let row = Int(width / 2)
        // A thin pale line is little more than a few faint dots at this size.
        let (faint, few) = area == nil ? (24, 40) : (8, 6)
        for index in before.indices where area == nil || row > 0 && area!.contains(CGPoint(x: index % row * 2, y: index / row * 2)) {
            guard abs(Int(before[index]) - Int(now[index])) > faint else { continue }
            count += 1
            if count > few { return true }
        }
        return false
    }

    private static var isWarm = false

    /// macOS prepares its text reader once, which can take half a minute.
    static func warm() {
        guard !isWarm, let context = CGContext(data: nil, width: 300, height: 80, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        isWarm = true
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 80))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSAttributedString(string: "Hello there", attributes: [.font: NSFont.systemFont(ofSize: 28)]).draw(at: CGPoint(x: 20, y: 20))
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { return }
        Task { _ = await read(image) }
    }

    /// The words in the picture, read on this Mac. Nil when they cannot be checked.
    static func read(_ image: CGImage) async -> [ScreenElement]? {
        await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
            let size = CGSize(width: image.width, height: image.height), nobody = AXUIElementCreateSystemWide()
            return (request.results ?? []).compactMap { line in
                let box = line.boundingBox
                return line.topCandidates(1).first.map {
                    ScreenElement(element: nobody, label: $0.string, role: "AXStaticText",
                                  frame: CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height, width: box.width * size.width, height: box.height * size.height))
                }
            }
        }.value
    }
}
