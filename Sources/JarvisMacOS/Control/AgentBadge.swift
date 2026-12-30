import AppKit
import Combine
import SwiftUI

/// The Jarvis mark at the top centre of the screen while an assistant is on:
/// a small dot when ready, and what it is doing while it works.
@MainActor
final class AgentBadge {
    static let shared = AgentBadge()
    private var panel: NSPanel?
    /// Speech is taken without "Jarvis", which must be visible.
    private var listening = false
    private var watching: Set<AnyCancellable> = []

    func start() {
        guard watching.isEmpty else { return }
        let agent = LiveAgent.shared
        Publishers.Merge3(agent.$activity.map { _ in () }, agent.$isEnabled.map { _ in () }, LiveControl.shared.$isEnabled.map { _ in () })
            // Published values change after they are announced.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.update(agent.isReady ? agent.activity : nil) }
            .store(in: &watching)
        AppState.shared?.$voiceSessionState.receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.listening = $0 == .active
                self?.update(agent.isReady ? agent.activity : nil)
            }
            .store(in: &watching)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update(agent.isReady ? agent.activity : nil) }
            .store(in: &watching)
    }

    private func update(_ activity: LiveAgent.Activity?) {
        guard let activity, let screen = NSScreen.main ?? NSScreen.screens.first else { panel?.orderOut(nil); return }
        let window = panel ?? prepare()
        let view = AgentBadgeView(activity: activity, listening: listening, notch: screen.safeAreaInsets.top) { LiveAgent.shared.stop() }
        let host = window.contentView as? NSHostingView<AgentBadgeView>
        if let host { host.rootView = view } else { window.contentView = NSHostingView(rootView: view) }
        let size = AgentBadgeView.size(activity, listening: listening, notch: screen.safeAreaInsets.top)
        window.setFrame(CGRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - size.height,
                               width: size.width, height: size.height), display: true)
        // Ready, it is only a sign and must not cover a menu.
        window.ignoresMouseEvents = activity == .idle
        window.orderFrontRegardless()
    }

    private func prepare() -> NSPanel {
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.level = .statusBar + 1
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel = window
        return window
    }
}

struct AgentBadgeView: View {
    let activity: LiveAgent.Activity
    var listening = false
    /// The camera housing on a MacBook. Text goes below it.
    let notch: CGFloat
    let stop: () -> Void

    static func size(_ activity: LiveAgent.Activity, listening: Bool = false, notch: CGFloat) -> CGSize {
        activity == .idle ? CGSize(width: notch > 0 ? 230 : listening ? 128 : 58, height: notch + 24) : CGSize(width: 340, height: notch + 46)
    }

    private var label: String {
        switch activity {
        case .idle: ""
        case .thinking: "Thinking"
        case .acting(let step): step
        }
    }

    var body: some View {
        HStack(spacing: activity == .idle ? 7 : 11) {
            JarvisMark(active: activity != .idle).frame(width: activity == .idle ? 14 : 24, height: activity == .idle ? 14 : 24)
            if activity == .idle, listening {
                Text("Listening").font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.85))
            }
            if activity != .idle {
                Text(label).font(.system(size: 14, weight: .medium)).foregroundStyle(.white).lineLimit(1).truncationMode(.tail)
                if activity == .thinking { ThinkingDots() }
                Spacer(minLength: 0)
                Button(action: stop) {
                    Text("Stop").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 11).padding(.vertical, 5).background(.white.opacity(0.17), in: Capsule())
                }
                .buttonStyle(.plain).accessibilityLabel("Stop Jarvis")
            }
        }
        .padding(.horizontal, activity == .idle ? 0 : 16)
        .padding(.top, notch)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black, in: UnevenRoundedRectangle(bottomLeadingRadius: activity == .idle ? 12 : 20, bottomTrailingRadius: activity == .idle ? 12 : 20))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(activity == .idle ? (listening ? "Jarvis is listening" : "Jarvis is ready") : label)
    }
}

/// Animates only while working, so a ready Jarvis costs nothing.
private struct JarvisMark: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !active || still)) { context in
            let time = active && !still ? context.date.timeIntervalSinceReferenceDate : 0
            ZStack {
                Circle().fill(AngularGradient(colors: [Color(red: 0.5, green: 0.93, blue: 0.86), Color(red: 0.56, green: 0.65, blue: 1),
                                                       Color(red: 0.33, green: 0.42, blue: 0.95), Color(red: 0.5, green: 0.93, blue: 0.86)],
                                              center: .center, angle: .degrees(time * 150)))
                Circle().fill(RadialGradient(colors: [.white.opacity(0.95), .white.opacity(0)], center: UnitPoint(x: 0.36, y: 0.3),
                                             startRadius: 0, endRadius: active ? 11 : 6))
            }
            .scaleEffect(active ? 0.93 + 0.07 * sin(time * 4) : 1)
        }
    }
}

private struct ThinkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.18)) { context in
            let beat = still ? -1 : Int(context.date.timeIntervalSinceReferenceDate / 0.18) % 5
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { Circle().fill(.white.opacity(beat == $0 ? 0.95 : 0.35)).frame(width: 4, height: 4) }
            }
        }
        .accessibilityHidden(true)
    }
}
