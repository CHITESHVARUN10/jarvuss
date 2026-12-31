import AppKit
import Combine
import SwiftUI

/// What the display at the top of the screen shows.
@MainActor
final class BadgeModel: ObservableObject {
    enum Phase: Equatable {
        case listening, muted
        case hearing(String)
        case ignored(String)
        case working(request: String, step: String, done: Int)
        case reply(String, good: Bool, offersUndo: Bool)
        case scrolling(AutoScroller.State)
        case typing
        case recording(Int)
        case paused
    }
    @Published var phase = Phase.muted
    /// The camera housing on a MacBook. The orb floats below it.
    @Published var notch: CGFloat = 0
    /// Longer replies scroll.
    @Published var tallest: CGFloat = 360
    /// The parts that take clicks, measured from the top left of the window.
    var clickable: [String: CGRect] = [:]
}

/// The Jarvis orb at the top centre of the screen in assistant mode: what it
/// hears, what it is doing, and what it answers.
@MainActor
final class AgentBadge {
    static let shared = AgentBadge()
    private let model = BadgeModel()
    private var panel: NSPanel?
    private var watching: Set<AnyCancellable> = []
    private var reply: BadgeModel.Phase?
    private var fading: Task<Void, Never>?, hovering: Task<Void, Never>?
    static let width: CGFloat = 600
    /// Kept out of screenshots.
    var isHidden = false { didSet { panel?.alphaValue = isHidden ? 0 : 1 } }

    /// Shows an answer long enough to read it. A question stays longer.
    func say(_ text: String, good: Bool = true, offersUndo: Bool = false) {
        show(.reply(text, good: good, offersUndo: offersUndo), for: max(Self.readingTime(text), offersUndo ? 7 : 0))
    }

    /// Shows words that were heard but not taken as a request.
    func ignored(_ words: String) { show(.ignored(words), for: 3.5) }

    private func show(_ phase: BadgeModel.Phase, for seconds: Double) {
        reply = phase
        fading?.cancel()
        fading = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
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
            .merge(with: AutoScroller.shared.$state.map { _ in () }, LiveTyping.shared.$mode.map { _ in () }, PromptRecorder.shared.$parts.map { _ in () }, PromptRecorder.shared.$isWriting.map { _ in () }, app.$assistantPaused.map { _ in () })
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification).map { _ in () })
            // Published values change after they are announced.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.update() }
            .store(in: &watching)
    }

    /// A prompt can be recorded while the assistant works.
    private static func also(_ step: String) -> String { PromptRecorder.shared.isOn ? "\(step). Recording your prompt, \(PromptRecorder.shared.words) words" : step }

    private func update() {
        let agent = LiveAgent.shared
        guard agent.isReady, let screen = NSScreen.main ?? NSScreen.screens.first else {
            panel?.orderOut(nil)
            hovering?.cancel()
            hovering = nil
            reply = nil
            return
        }
        let app = AppState.shared, heard = app?.livePartial ?? "", phase: BadgeModel.Phase
        switch agent.activity {
        case .idle where !heard.isEmpty: phase = .hearing(heard)
        case .idle where app?.assistantPaused == true: phase = reply ?? .paused
        case .idle where LiveTyping.shared.mode != nil: phase = .typing
        case .idle where PromptRecorder.shared.isOn: phase = .recording(PromptRecorder.shared.words)
        case .idle where PromptRecorder.shared.isWriting: phase = .working(request: "Your prompt", step: "Tidying your prompt", done: 0)
        case .idle: phase = reply ?? AutoScroller.shared.state.map { .scrolling($0) } ?? (app?.micActive == true ? .listening : .muted)
        case .thinking: (phase, reply) = (.working(request: agent.asking, step: Self.also("Thinking"), done: agent.trail.count), nil)
        case .acting(let step): (phase, reply) = (.working(request: agent.asking, step: Self.also(step), done: agent.trail.count), nil)
        }
        let window = panel ?? prepare(app)
        model.notch = screen.safeAreaInsets.top
        model.tallest = screen.frame.height * 0.4
        if model.phase != phase { model.phase = phase }
        // One clear window that never changes size, so nothing is cut off or jumps.
        let height = model.notch + model.tallest + 130
        window.setFrame(CGRect(x: (screen.frame.midX - Self.width / 2).rounded(), y: screen.frame.maxY - height, width: Self.width, height: height), display: true)
        window.orderFrontRegardless()
        if hovering == nil { hovering = Task { [weak self] in await self?.passClicks() } }
    }

    /// Everything except the button and a scrolling answer lets clicks through.
    private func passClicks() async {
        while !Task.isCancelled, let window = panel {
            let mouse = NSEvent.mouseLocation, point = CGPoint(x: mouse.x - window.frame.minX, y: window.frame.maxY - mouse.y)
            let over = model.clickable.values.contains { $0.contains(point) }
            if window.ignoresMouseEvents == over { window.ignoresMouseEvents = !over }
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    private func prepare(_ app: AppState?) -> NSPanel {
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.level = .statusBar + 1
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.contentView = NSHostingView(rootView: AgentBadgeView(model: model, voice: app?.audioTelemetry ?? AudioTelemetryStore(), stop: {
            if LiveAgent.shared.activity != .idle { LiveAgent.shared.stop() }
            else if AutoScroller.shared.state != nil { AutoScroller.shared.stop() }
            else if LiveTyping.shared.mode != nil { LiveTyping.shared.stop(quietly: true) }
            else if PromptRecorder.shared.isOn { PromptRecorder.shared.finish() }
            else { AppState.shared?.pauseAssistant() }
        }, resume: { Task { await AppState.shared?.resumeAssistant() } }, leave: { AppState.shared?.endAssistantMode() }, undo: { [weak self] in
            Task {
                guard !LiveAgent.shared.isBusy else { return }
                let result = await UndoJournal.shared.undo(spoken: false)
                self?.say(result?.message ?? "There is nothing left to undo.", good: result?.success ?? false)
            }
        }))
        panel = window
        return window
    }
}

/// The dark glass that the pill, the answers and the list card share.
struct JarvisGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    func body(content: Content) -> some View {
        content.background(shape.fill(Color(red: 0.09, green: 0.10, blue: 0.13).opacity(0.94)))
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.24), .white.opacity(0.08)], startPoint: .top, endPoint: .bottom), lineWidth: 1))
            .shadow(color: .black.opacity(0.32), radius: 14, y: 6)
    }
}

struct AgentBadgeView: View {
    @ObservedObject var model: BadgeModel
    let voice: AudioTelemetryStore
    let stop: () -> Void
    var resume: () -> Void = {}
    var leave: () -> Void = {}
    var undo: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var still

    static let mint = Color(red: 0.45, green: 0.93, blue: 0.84), blue = Color(red: 0.42, green: 0.56, blue: 1)

    /// Words change constantly while someone speaks; only a new kind of content fades.
    private var kind: Int {
        switch model.phase { case .listening, .muted: 0; case .hearing: 1; case .working: 2; case .reply: 3; case .ignored: 4; case .scrolling: 5; case .typing, .recording: 6; case .paused: 7 }
    }

    var body: some View {
        VStack(spacing: -9) {
            Orb(voice: voice, mood: model.phase == .muted || kind == 7 ? .asleep : kind == 2 || kind == 5 ? .busy : kind == 1 || kind == 6 ? .alert : .calm, still: still)
                .frame(width: 58, height: 58).zIndex(1)
            content.id(kind)
                .transition(still ? .opacity : .scale(scale: 0.86, anchor: .top).combined(with: .opacity))
        }
        .padding(.top, model.notch + 6)
        .animation(still ? .easeOut(duration: 0.15) : .spring(response: 0.36, dampingFraction: 0.8), value: kind)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .coordinateSpace(name: "badge")
        .onPreferenceChange(ClickArea.self) { areas in MainActor.assumeIsolated { model.clickable = areas } }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .listening, .muted:
            pill { Text(model.phase == .muted ? "Microphone off" : "Listening").font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.9)) }
        case .hearing(let words):
            // The end of a long sentence matters most while it is spoken.
            pill { Text(words).font(.system(size: 14, weight: .medium)).foregroundStyle(.white).lineLimit(1).truncationMode(.head).frame(maxWidth: 470).fixedSize(horizontal: true, vertical: false) }
        case .ignored(let words):
            VStack(spacing: 3) {
                Text(words).font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(0.55)).lineLimit(1).truncationMode(.middle)
                Text("Say it again as a request, or start with “Jarvis”").font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.8))
            }.padding(.horizontal, 20).padding(.top, 15).padding(.bottom, 10).frame(maxWidth: 480)
                .fixedSize().modifier(JarvisGlass(shape: RoundedRectangle(cornerRadius: 20, style: .continuous)))
        case .working(let request, let step, let done):
            pill {
                HStack(spacing: 8) {
                    ShimmerText(text: step, still: still).id(step).transition(.opacity)
                    if done > 0 {
                        Label("\(done)", systemImage: "checkmark").labelStyle(.titleAndIcon).font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Self.mint).contentTransition(.numericText()).accessibilityLabel("\(done) steps done")
                    }
                }.frame(maxWidth: 440).fixedSize(horizontal: true, vertical: false).animation(.easeOut(duration: 0.2), value: step).help(request)
            }
        case .scrolling(let state):
            pill {
                HStack(spacing: 8) {
                    Image(systemName: state.isDown ? "arrow.down" : "arrow.up").font(.system(size: 12, weight: .bold)).foregroundStyle(Self.mint)
                    Text("Scrolling").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    Text("Say “faster”, “slower” or “stop”").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                }
            }
        case .recording(let words):
            pill {
                HStack(spacing: 8) {
                    Circle().fill(.red).frame(width: 9, height: 9)
                    Text(words == 0 ? "Recording your prompt" : "Recording, \(words) words").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    Text("Say “done” or “discard it”").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                }
            }
        case .typing:
            pill {
                HStack(spacing: 8) {
                    Image(systemName: "character.cursor.ibeam").font(.system(size: 13, weight: .bold)).foregroundStyle(Self.mint)
                    Text("Typing").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    Text("Say “stop typing” to finish").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                }
            }
        case .paused:
            HStack(spacing: 10) {
                Text("Paused").font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.9))
                Button(action: resume) {
                    Label("Listen", systemImage: "mic.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(white: 0.1))
                        .padding(.horizontal, 10).frame(height: 24).background(Self.mint, in: Capsule()).contentShape(Capsule())
                }.buttonStyle(.plain).clickArea("resume").help("Go on listening")
                Button(action: leave) {
                    Image(systemName: "xmark").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.white.opacity(0.85))
                        .frame(width: 22, height: 22).background(.white.opacity(0.16), in: Circle()).contentShape(Circle())
                }.buttonStyle(.plain).clickArea("leave").help("Turn off assistant mode").accessibilityLabel("Turn off assistant mode")
            }
            .padding(.leading, 17).padding(.trailing, 7).frame(height: 36).modifier(JarvisGlass(shape: Capsule()))
        case .reply(let text, let good, let offersUndo):
            ViewThatFits(in: .vertical) {
                answer(text, good, offersUndo)
                ScrollView { answer(text, good, offersUndo) }.clickArea("answer")
            }
            .frame(maxHeight: model.tallest).fixedSize(horizontal: false, vertical: true)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .modifier(JarvisGlass(shape: RoundedRectangle(cornerRadius: 22, style: .continuous)))
            .frame(maxWidth: 460)
        }
    }

    private var stops: Bool { [2, 5, 6].contains(kind) }

    private func pill(@ViewBuilder _ words: () -> some View) -> some View {
        HStack(spacing: 11) {
            words()
            Button(action: stop) {
                // Two bars pause the microphone; a square ends what is running.
                Image(systemName: stops ? "square.fill" : "pause.fill").font(.system(size: stops ? 8 : 9.5, weight: .bold)).foregroundStyle(Color(white: 0.12))
                    .frame(width: 20, height: 20).background(.white, in: Circle()).contentShape(Circle())
            }
            .buttonStyle(.plain).clickArea("stop").help(stops ? "Stop" : "Pause listening")
            .accessibilityLabel(stops ? "Stop" : "Pause listening")
        }
        .padding(.leading, 17).padding(.trailing, 7).frame(height: 36).modifier(JarvisGlass(shape: Capsule()))
    }

    private func answer(_ text: String, _ good: Bool, _ offersUndo: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            if text.hasSuffix("?") { Image(systemName: "questionmark.circle.fill").foregroundStyle(Self.blue) }
            else if !good { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            Text(text).foregroundStyle(.white).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            if offersUndo {
                Button(action: undo) {
                    Label("Undo", systemImage: "arrow.uturn.backward").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 10).frame(height: 24).background(.white.opacity(0.16), in: Capsule()).contentShape(Capsule())
                }.buttonStyle(.plain).clickArea("undo").padding(.leading, 5)
            }
        }
        .font(.system(size: 14, weight: .medium)).padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 14)
    }
}

private struct ClickArea: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) { value.merge(nextValue()) { $1 } }
}

private extension View {
    func clickArea(_ name: String) -> some View {
        background(GeometryReader { box in Color.clear.preference(key: ClickArea.self, value: [name: box.frame(in: .named("badge")).insetBy(dx: -4, dy: -4)]) })
    }
}

private struct ShimmerText: View {
    let text: String
    let still: Bool

    var body: some View {
        let label = Text(text).font(.system(size: 14, weight: .semibold)).lineLimit(1)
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

/// A soft petalled orb. Core Animation turns it, so it costs the app nothing while it waits.
struct Orb: NSViewRepresentable {
    enum Mood { case asleep, calm, alert, busy }
    @ObservedObject var voice: AudioTelemetryStore
    let mood: Mood
    let still: Bool

    func makeNSView(context: Context) -> OrbView { OrbView(frame: CGRect(x: 0, y: 0, width: 58, height: 58)) }
    func updateNSView(_ view: OrbView, context: Context) {
        // Room noise sits near the lower third of the scale.
        view.show(mood, level: max(0, min(1, (voice.normalized - 0.35) / 0.45)), still: still)
    }
}

final class OrbView: NSView {
    private let body = CALayer(), colours = CAGradientLayer(), petals = CAShapeLayer(), rim = CAShapeLayer(), light = CAGradientLayer(), glow = CAShapeLayer()
    private var mood: Orb.Mood?

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        let box = CGRect(x: 0, y: 0, width: 58, height: 58), middle = CGPoint(x: 29, y: 29)
        func colour(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
        for part in [body, colours, petals, rim, light, glow] { part.frame = box }
        glow.path = Self.petals(5, radius: 20, depth: 0.1)
        glow.fillColor = colour(0.36, 0.52, 1, 0.9)
        glow.shadowColor = colour(0.36, 0.52, 1)
        glow.shadowOpacity = 0.75
        glow.shadowRadius = 7
        glow.shadowOffset = .zero
        colours.type = .conic
        colours.startPoint = CGPoint(x: 0.5, y: 0.5)
        colours.endPoint = CGPoint(x: 0.5, y: 0)
        colours.colors = [colour(0.45, 0.93, 0.84), colour(0.36, 0.66, 1), colour(0.42, 0.46, 1), colour(0.72, 0.52, 1), colour(0.45, 0.76, 0.98), colour(0.45, 0.93, 0.84)]
        petals.path = Self.petals(5, radius: 22, depth: 0.1)
        rim.path = petals.path
        rim.fillColor = nil
        rim.strokeColor = colour(1, 1, 1, 0.45)
        rim.lineWidth = 1.6
        light.type = .radial
        light.colors = [colour(1, 1, 1, 0.85), colour(1, 1, 1, 0.22), colour(1, 1, 1, 0)]
        light.locations = [0, 0.38, 1]
        light.startPoint = CGPoint(x: 0.42, y: 0.6)
        light.endPoint = CGPoint(x: 0.8, y: 0.98)
        let round = CAShapeLayer()
        round.frame = box
        round.path = CGPath(ellipseIn: box.insetBy(dx: 12, dy: 12), transform: nil)
        light.mask = round
        // The colours turn inside petals that turn the other way.
        let window = CALayer()
        window.frame = box
        window.mask = petals
        window.addSublayer(colours)
        for part in [glow, window, rim, light] { body.addSublayer(part) }
        body.position = middle
        layer?.addSublayer(body)
        layer?.masksToBounds = false
    }
    required init?(coder: NSCoder) { nil }

    static func petals(_ count: Int, radius: CGFloat, depth: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for step in 0..<180 {
            let angle = CGFloat(step) / 180 * 2 * .pi, length = radius * (1 + depth * cos(angle * CGFloat(count)))
            let point = CGPoint(x: 29 + cos(angle) * length, y: 29 + sin(angle) * length)
            step == 0 ? path.move(to: point) : path.addLine(to: point)
        }
        path.closeSubpath()
        return path
    }

    func show(_ mood: Orb.Mood, level: Double, still: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.14)
        let size = mood == .asleep ? 0.86 : 1 + (mood == .busy ? 0 : level * 0.16)
        body.transform = CATransform3DMakeScale(size, size, 1)
        body.opacity = mood == .asleep ? 0.55 : 1
        CATransaction.commit()
        guard self.mood != mood else { return }
        self.mood = mood
        let parts: [(CALayer, Double)] = [(colours, 1), (petals, -0.6), (rim, -0.6), (glow, -0.6)]
        guard !still, mood != .asleep else { return parts.forEach { $0.0.removeAllAnimations() } }
        let turn = mood == .busy ? 2.2 : mood == .alert ? 6 : 16.0
        for (part, way) in parts {
            // From where it is now, so a new speed never jumps.
            let angle = (part.presentation()?.value(forKeyPath: "transform.rotation.z") as? Double) ?? 0
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = angle
            spin.toValue = angle + 2 * .pi * (way > 0 ? 1 : -1)
            spin.duration = turn / abs(way)
            spin.repeatCount = .infinity
            part.add(spin, forKey: "spin")
        }
        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 0.55
        breathe.toValue = 1
        breathe.duration = mood == .busy ? 0.6 : 2.4
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        light.add(breathe, forKey: "breathe")
    }
}
