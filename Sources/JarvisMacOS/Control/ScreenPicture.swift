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
