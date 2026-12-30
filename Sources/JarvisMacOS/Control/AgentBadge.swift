import AppKit
import Combine
import SwiftUI

/// What the display at the top of the screen shows.
@MainActor
final class BadgeModel: ObservableObject {
    enum Phase: Equatable {
        case listening, muted
        case hearing(String)
        case working(request: String, step: String, done: [String])
        case reply(String, good: Bool)
    }
    @Published var phase = Phase.muted
    /// The camera housing on a MacBook. Text goes below it.
    @Published var notch: CGFloat = 0

    /// The black shape's size for a phase, without its shoulders.
    static func size(_ phase: Phase, notch: CGFloat) -> CGSize {
        switch phase {
        case .listening, .muted: return CGSize(width: notch > 0 ? 250 : 154, height: notch + 30)
        case .hearing(let words):
            let width = measure(words, .systemFont(ofSize: 14, weight: .medium), 900).width
            return CGSize(width: min(520, max(220, width + 82)), height: notch + 42)
        case .working: return CGSize(width: 430, height: notch + 66)
        case .reply(let text, _):
            let box = measure(text, .systemFont(ofSize: 14, weight: .medium), 372)
            return CGSize(width: min(460, max(230, box.width + 86)), height: notch + min(204, box.height) + 30)
        }
    }

    private static func measure(_ text: String, _ font: NSFont, _ width: CGFloat) -> CGSize {
        let box = NSAttributedString(string: text, attributes: [.font: font])
            .boundingRect(with: CGSize(width: width, height: 204), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: ceil(box.width), height: ceil(box.height))
    }
}

/// The Jarvis display at the top centre of the screen in assistant mode: what
/// it hears, what it is doing, and what it answers.
@MainActor
final class AgentBadge {
    static let shared = AgentBadge()
    private let model = BadgeModel()
    private var panel: NSPanel?
    private var watching: Set<AnyCancellable> = []
    private var reply: (text: String, good: Bool)?
    private var fading: Task<Void, Never>?
    private var shrinking: Task<Void, Never>?, hovering: Task<Void, Never>?

    /// Shows an answer long enough to read it. A question stays longer.
    func say(_ text: String, good: Bool = true) {
        reply = (String(text.prefix(600)), good)
        fading?.cancel()
        fading = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.readingTime(text)))
            guard !Task.isCancelled else { return }
            self?.reply = nil
            self?.update()
        }
        update()
    }

    static func readingTime(_ text: String) -> Double {
        let words = Double(text.split(whereSeparator: \.isWhitespace).count)
        return min(25, max(text.hasSuffix("?") ? 12 : 3, 2 + words * 0.4))
    }

    func start(_ app: AppState) {
        guard watching.isEmpty else { return }
        let agent = LiveAgent.shared
        Publishers.Merge5(agent.$activity.map { _ in () }, agent.$isEnabled.map { _ in () }, agent.$trail.map { _ in () },
                          app.$livePartial.map { _ in () }, app.$micActive.map { _ in () })
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification).map { _ in () })
            // Published values change after they are announced.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.update() }
            .store(in: &watching)
    }

    private func update() {
        let agent = LiveAgent.shared
        guard agent.isReady, let screen = NSScreen.main ?? NSScreen.screens.first else { panel?.orderOut(nil); hovering?.cancel(); reply = nil; return }
        let app = AppState.shared, heard = app?.livePartial ?? "", phase: BadgeModel.Phase
        switch agent.activity {
        case .idle where !heard.isEmpty: phase = .hearing(heard)
        case .idle: phase = reply.map { .reply($0.text, good: $0.good) } ?? (app?.micActive == true ? .listening : .muted)
        case .thinking: (phase, reply) = (.working(request: agent.asking, step: "Thinking", done: agent.trail), nil)
        case .acting(let step): (phase, reply) = (.working(request: agent.asking, step: step, done: agent.trail), nil)
        }
        let window = panel ?? prepare(app)
        model.notch = screen.safeAreaInsets.top
        if model.phase != phase { model.phase = phase }
        fit(window, to: phase, on: screen)
        window.orderFrontRegardless()
    }

    /// The window is as large as both shapes while one turns into the other,
    /// then only as large as it looks, so it never covers more than it shows.
    private func fit(_ window: NSPanel, to phase: BadgeModel.Phase, on screen: NSScreen) {
        func frame(_ size: CGSize) -> CGRect {
            CGRect(x: (screen.frame.midX - size.width / 2).rounded(), y: screen.frame.maxY - size.height, width: size.width, height: size.height)
        }
        let size = BadgeModel.size(phase, notch: model.notch), room = CGSize(width: size.width + 60, height: size.height + 34)
        let now = window.frame.size
        window.setFrame(frame(CGSize(width: max(now.width, room.width), height: max(now.height, room.height))), display: true)
        // Only the Stop button takes clicks; the rest lets them through.
        window.ignoresMouseEvents = true
        hovering?.cancel()
        if case .working = phase {
            let shape = frame(size), stop = CGRect(x: shape.maxX - 53, y: shape.minY, width: 42, height: 66)
            hovering = Task { [weak window] in
                while !Task.isCancelled, let window {
                    let over = stop.contains(NSEvent.mouseLocation)
                    if window.ignoresMouseEvents == over { window.ignoresMouseEvents = !over }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        shrinking?.cancel()
        shrinking = Task { [weak window] in
            try? await Task.sleep(for: .milliseconds(550))
            if !Task.isCancelled { window?.setFrame(frame(room), display: true) }
        }
    }

    private func prepare(_ app: AppState?) -> NSPanel {
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.level = .statusBar + 1
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.contentView = NSHostingView(rootView: AgentBadgeView(model: model, voice: app?.audioTelemetry ?? AudioTelemetryStore()) { LiveAgent.shared.stop() })
        panel = window
        return window
    }
}

/// Hangs from the top edge, with small curves where it meets the edge.
struct BadgeShape: Shape {
    var corner: CGFloat
    /// Leaves out the line along the top of the screen.
    var isOpen = false
    var animatableData: CGFloat { get { corner } set { corner = newValue } }
    static let shoulder: CGFloat = 9

    func path(in rect: CGRect) -> Path {
        let s = Self.shoulder, r = min(corner, rect.height - s, rect.width / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX - s, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.minY + s), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
        path.addCurve(to: CGPoint(x: rect.minX + r, y: rect.maxY), control1: CGPoint(x: rect.minX, y: rect.maxY - r * 0.4), control2: CGPoint(x: rect.minX + r * 0.4, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.maxY))
        path.addCurve(to: CGPoint(x: rect.maxX, y: rect.maxY - r), control1: CGPoint(x: rect.maxX - r * 0.4, y: rect.maxY), control2: CGPoint(x: rect.maxX, y: rect.maxY - r * 0.4))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + s))
        path.addQuadCurve(to: CGPoint(x: rect.maxX + s, y: rect.minY), control: CGPoint(x: rect.maxX, y: rect.minY))
        if !isOpen { path.closeSubpath() }
        return path
    }
}

struct AgentBadgeView: View {
    @ObservedObject var model: BadgeModel
    let voice: AudioTelemetryStore
    let stop: () -> Void
    @Environment(\.accessibilityReduceMotion) private var still

    static let mint = Color(red: 0.45, green: 0.93, blue: 0.84), blue = Color(red: 0.42, green: 0.56, blue: 1), violet = Color(red: 0.72, green: 0.52, blue: 1)

    private var working: Bool { if case .working = model.phase { true } else { false } }
    /// Words change constantly while someone speaks; only a new kind of content fades.
    private var kind: Int {
        switch model.phase { case .listening, .muted: 0; case .hearing: 1; case .working: 2; case .reply: 3 }
    }

    var body: some View {
        let size = BadgeModel.size(model.phase, notch: model.notch), shape = BadgeShape(corner: kind == 0 ? 15 : 24)
        ZStack(alignment: .top) {
            shape.fill(.black)
            if working { Glow(shape: BadgeShape(corner: 24, isOpen: true), still: still) }
            content
                .padding(.top, model.notch)
                .frame(width: size.width, height: size.height)
                .id(kind)
                .transition(still ? .opacity : .asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .top)).animation(.easeOut(duration: 0.22).delay(0.08)),
                                                           removal: .opacity.animation(.easeIn(duration: 0.09))))
        }
        .frame(width: size.width, height: size.height)
        .shadow(color: .black.opacity(kind == 0 ? 0.15 : 0.38), radius: kind == 0 ? 4 : 14, y: 4)
        .animation(still ? .easeOut(duration: 0.15) : .spring(response: 0.38, dampingFraction: 0.78), value: size)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .listening, .muted:
            HStack(spacing: 8) {
                JarvisMark(active: false).frame(width: 15, height: 15)
                Text(model.phase == .muted ? "Microphone off" : "Listening").font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.82))
                if model.phase == .listening { VoiceBars(voice: voice, height: 12) }
            }
        case .hearing(let words):
            HStack(spacing: 11) {
                VoiceBars(voice: voice, height: 18).frame(width: 22)
                // The end of a long sentence matters most while it is spoken.
                Text(words).font(.system(size: 14, weight: .medium)).foregroundStyle(.white).lineLimit(1).truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.horizontal, 18)
        case .working(let request, let step, let done):
            HStack(spacing: 13) {
                JarvisMark(active: true).frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(request).lineLimit(1).truncationMode(.tail)
                        if !done.isEmpty {
                            Label("\(done.count)", systemImage: "checkmark").labelStyle(.titleAndIcon).foregroundStyle(Self.mint).contentTransition(.numericText())
                                .fixedSize().accessibilityLabel("\(done.count) steps done")
                        }
                    }.font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.55))
                    ShimmerText(text: step, still: still).id(step)
                        .transition(still ? .opacity : .asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .move(edge: .top).combined(with: .opacity)))
                }
                .frame(maxWidth: .infinity, alignment: .leading).clipped()
                .animation(.easeOut(duration: 0.22), value: step)
                Button(action: stop) {
                    Image(systemName: "stop.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 30, height: 30).background(.white.opacity(0.16), in: Circle()).contentShape(Circle())
                }.buttonStyle(.plain).help("Stop").accessibilityLabel("Stop Jarvis")
            }.padding(.horizontal, 17)
        case .reply(let text, let good):
            HStack(alignment: .top, spacing: 12) {
                Group {
                    if text.hasSuffix("?") { Image(systemName: "questionmark.circle.fill").foregroundStyle(Self.blue) }
                    else if good { Image(systemName: "checkmark.circle.fill").foregroundStyle(Self.mint) }
                    else { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                }.font(.system(size: 17, weight: .semibold)).frame(width: 20, height: 18).accessibilityHidden(true)
                Text(text).font(.system(size: 14, weight: .medium)).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.horizontal, 19).padding(.vertical, 14).frame(maxHeight: .infinity, alignment: .top).clipped()
        }
    }
}

/// A light that travels around the edge while Jarvis works.
private struct Glow: View {
    let shape: BadgeShape
    let still: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: still)) { context in
            let angle = still ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3) * 120
            let light = AngularGradient(colors: [AgentBadgeView.mint, AgentBadgeView.blue, AgentBadgeView.violet, .clear, .clear, AgentBadgeView.mint], center: .center, angle: .degrees(angle))
            ZStack {
                shape.stroke(light, lineWidth: 5).blur(radius: 7).opacity(0.8)
                shape.stroke(light, lineWidth: 1.6)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct ShimmerText: View {
    let text: String
    let still: Bool

    var body: some View {
        let label = Text(text).font(.system(size: 15, weight: .semibold)).lineLimit(1)
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still)) { context in
            let x = still ? 0.5 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.7) / 1.7 * 2 - 0.5
            label.foregroundStyle(LinearGradient(colors: [.white.opacity(0.72), .white, .white.opacity(0.72)],
                                                 startPoint: UnitPoint(x: x - 0.35, y: 0.5), endPoint: UnitPoint(x: x + 0.35, y: 0.5)))
        }
    }
}

/// Follows the loudness of the voice.
private struct VoiceBars: View {
    @ObservedObject var voice: AudioTelemetryStore
    let height: CGFloat
    private static let shares: [CGFloat] = [0.5, 0.85, 1, 0.7]

    var body: some View {
        // Room noise sits near the lower third of the scale.
        let level = max(0, min(1, (voice.normalized - 0.35) / 0.45))
        HStack(spacing: 2.5) {
            ForEach(0..<4, id: \.self) { index in
                Capsule().fill(LinearGradient(colors: [AgentBadgeView.mint, AgentBadgeView.blue], startPoint: .top, endPoint: .bottom))
                    .frame(width: 2.8, height: max(3, height * level * Self.shares[index]))
            }
        }
        .frame(height: height).animation(.easeOut(duration: 0.12), value: level).accessibilityHidden(true)
    }
}

/// Animates only while working, so a ready Jarvis costs nothing.
private struct JarvisMark: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        GeometryReader { box in
            let size = box.size.width
            TimelineView(.animation(minimumInterval: 1 / 60, paused: !active || still)) { context in
                let time = active && !still ? context.date.timeIntervalSinceReferenceDate : 0
                ZStack {
                    if active { Circle().fill(AgentBadgeView.blue).blur(radius: size * 0.28).opacity(0.55 + 0.2 * sin(time * 3.2)) }
                    Circle().fill(AngularGradient(colors: [AgentBadgeView.mint, AgentBadgeView.blue, AgentBadgeView.violet, AgentBadgeView.mint], center: .center, angle: .degrees(time * 140)))
                    Circle().fill(AgentBadgeView.mint).blur(radius: size * 0.16).frame(width: size * 0.55)
                        .offset(x: cos(time * 1.9) * size * 0.16, y: sin(time * 2.6) * size * 0.16).blendMode(.screen)
                    Circle().fill(RadialGradient(colors: [.white.opacity(0.9), .white.opacity(0)], center: UnitPoint(x: 0.34, y: 0.27), startRadius: 0, endRadius: size * 0.42))
                }
                .clipShape(Circle().inset(by: active ? -size * 0.4 : 0))
                .scaleEffect(active ? 0.95 + 0.05 * sin(time * 3.6) : 1)
            }
        }.accessibilityHidden(true)
    }
}
