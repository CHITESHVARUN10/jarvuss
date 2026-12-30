import AppKit
import SwiftUI

/// A list written on the screen, such as the Wi-Fi networks. It stays until it
/// is closed or replaced, and can be dragged.
@MainActor
final class AnswerCard {
    static let shared = AnswerCard()
    private var panel: NSPanel?
    var isShown: Bool { panel?.isVisible == true }

    func show(title: String, rows: [String]) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let title = String(title.prefix(80)), rows = rows.prefix(40).map { String($0.prefix(200)) }
        let tallest = screen.visibleFrame.height * 0.7
        let view = NSHostingView(rootView: AnswerCardView(title: title, rows: rows, tallest: tallest) { [weak self] in self?.hide() })
        let size = view.fittingSize, area = screen.visibleFrame
        let window = panel ?? prepare()
        window.contentView = view
        // A card that was dragged stays where it was put.
        let left = isShown ? window.frame.minX : area.minX + area.width * 0.12, top = isShown ? window.frame.maxY : area.midY + size.height / 2
        window.setFrame(CGRect(x: min(max(left, area.minX), area.maxX - size.width), y: min(max(top - size.height, area.minY), area.maxY - size.height), width: size.width, height: size.height), display: true)
        window.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }

    private func prepare() -> NSPanel {
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.isMovableByWindowBackground = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel = window
        return window
    }
}

struct AnswerCardView: View {
    let title: String, rows: [String], tallest: CGFloat
    let close: () -> Void
    @State private var shown = false
    @State private var hovering = false
    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 18, weight: .semibold)).lineLimit(2)
                Spacer(minLength: 16)
                button(copied ? "checkmark" : "doc.on.doc", "Copy the list") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(([title] + rows).joined(separator: "\n"), forType: .string)
                }
                button("xmark", "Close", action: close)
            }
            ViewThatFits(in: .vertical) { list; ScrollView { list } }.frame(maxHeight: tallest - 80)
        }
        .foregroundStyle(.white).padding(.horizontal, 20).padding(.top, 15).padding(.bottom, 22)
        .frame(minWidth: 240, maxWidth: 460).fixedSize()
        .modifier(JarvisGlass(shape: RoundedRectangle(cornerRadius: 20, style: .continuous)))
        .padding(26)
        .environment(\.colorScheme, .dark)
        .onHover { hovering = $0 }
        .onAppear { shown = true }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                Text(row).font(.system(size: 16)).lineSpacing(1).frame(maxWidth: 420, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    .opacity(shown || still ? 1 : 0).offset(y: shown || still ? 0 : 6)
                    .animation(.easeOut(duration: 0.24).delay(min(0.6, Double(index) * 0.05)), value: shown)
            }
        }
    }

    private func button(_ symbol: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 24).background(.white.opacity(0.13), in: Circle()).contentShape(Circle())
        }.buttonStyle(.plain).opacity(hovering ? 1 : 0.35).help(name).accessibilityLabel(name)
    }
}
