import AppKit
import SwiftUI

/// A list written on the screen, such as the Wi-Fi networks, or what each number
/// on the screen means. It stays until it is closed or replaced, and can be dragged.
@MainActor
final class AnswerCard {
    static let shared = AnswerCard()
    private var panel: NSPanel?
    var isShown: Bool { panel?.isVisible == true }
    /// The rows explain numbers on the screen.
    private(set) var isLegend = false

    /// `avoiding` are places on the screen, in Accessibility coordinates, that the card should leave free.
    func show(title: String, rows: [String], legend: Bool = false, avoiding: [CGRect] = []) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let area = screen.visibleFrame.insetBy(dx: 0, dy: 6)
        let content = CardContent(title: title, rows: rows, numbered: legend)
        let layout = CardLayout(content, tallest: area.height * 0.72, widest: area.width * 0.6)
        let view = NSHostingView(rootView: AnswerCardView(content: content, layout: layout, starts: isShown && isLegend && legend ? rows.count - 1 : 0) { [weak self] in self?.hide() })
        let size = view.fittingSize, stays = isShown && isLegend == legend, window = panel ?? prepare()
        isLegend = legend
        let top = (NSScreen.screens.first?.frame.height ?? 0)
        let busy = avoiding.map { CGRect(x: $0.minX, y: top - $0.maxY, width: $0.width, height: $0.height) }
        var origin = CGPoint(x: area.maxX - size.width, y: area.midY - size.height / 2)
        if stays { origin = CGPoint(x: window.frame.minX, y: window.frame.maxY - size.height) } else if !busy.isEmpty {
            func covered(_ point: CGPoint) -> CGFloat {
                busy.reduce(0) { sum, frame in let both = frame.intersection(CGRect(origin: point, size: size).insetBy(dx: 20, dy: 20)); return both.isNull ? sum : sum + 1 + both.width * both.height / max(1, frame.width * frame.height) }
            }
            let across = [area.maxX - size.width, area.midX - size.width / 2, area.minX], down = [area.midY - size.height / 2, area.minY, area.maxY - size.height]
            let places = across.flatMap { x in down.map { CGPoint(x: x, y: $0) } }
            origin = places.min { covered($0) < covered($1) } ?? origin
        }
        window.contentView = view
        window.setFrame(CGRect(x: min(max(origin.x, area.minX), area.maxX - size.width), y: min(max(origin.y, area.minY), area.maxY - size.height), width: size.width, height: size.height), display: true)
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

/// Plain rows turned into headings and names with a short explanation.
struct CardContent: Equatable {
    struct Row: Equatable, Identifiable { let id: Int; var name: String, detail = "", number: Int? }
    struct Part: Equatable, Identifiable { let id: Int; var heading: String, rows: [Row] }
    let title: String, parts: [Part], plain: String

    init(title: String, rows: [String], numbered: Bool = false) {
        self.title = String(title.prefix(80))
        plain = ([title] + rows).joined(separator: "\n")
        var parts: [Part] = []
        for (index, text) in rows.prefix(40).enumerated() {
            let text = String(text.prefix(240)).trimmingCharacters(in: .whitespaces)
            if !numbered, let heading = Self.heading(text) { parts.append(Part(id: index, heading: heading, rows: [])); continue }
            if parts.isEmpty { parts.append(Part(id: -1, heading: "", rows: [])) }
            var row = Row(id: index, name: text, number: numbered ? index + 1 : nil)
            // "Search: finds a thread" is a name and what it is. A web address or a time is not.
            if let colon = text.range(of: ": "), text[..<colon.lowerBound].count <= 40, !text[colon.upperBound...].isEmpty {
                (row.name, row.detail) = (String(text[..<colon.lowerBound]), String(text[colon.upperBound...]))
            }
            parts[parts.count - 1].rows.append(row)
        }
        self.parts = parts
    }

    static func heading(_ text: String) -> String? {
        if text.hasPrefix("#"), text.dropFirst().first?.isNumber != true { let name = text.drop { $0 == "#" || $0 == " " }; return name.isEmpty ? nil : String(name) }
        if text.hasSuffix(":"), text.count <= 48 { return String(text.dropLast()) }
        // "LEFT SIDEBAR (threads)" is a heading; "USB" and "HDMI 1" are not.
        let words = text.split(separator: " "), loud = words.prefix { $0.contains(where: \.isLetter) && $0 == $0.uppercased() }
        guard loud.joined().filter(\.isLetter).count >= 6, words.count <= 7, !text.contains(": ") else { return nil }
        let calm = loud.joined(separator: " ").lowercased()
        return ([calm.prefix(1).uppercased() + calm.dropFirst()] + words.dropFirst(loud.count).map(String.init)).joined(separator: " ")
    }
}

/// One column, or two when one would be taller than the screen allows.
@MainActor
struct CardLayout {
    static let column: CGFloat = 330
    var columns: [[CardContent.Part]], height: CGFloat, scrolls: Bool

    init(_ content: CardContent, tallest: CGFloat, widest: CGFloat) {
        func height(_ parts: [CardContent.Part]) -> CGFloat {
            NSHostingView(rootView: CardColumn(parts: parts, starts: 0, still: true).frame(width: Self.column)).fittingSize.height
        }
        let room = tallest - 76
        columns = [content.parts]
        self.height = height(content.parts)
        if self.height > room, widest >= Self.column * 2 + 70 {
            // Between two headings when that is roughly even, otherwise between two rows.
            let rows = content.parts.flatMap { part in part.rows.map { (part, $0) } }
            var best: ([CardContent.Part], [CardContent.Part])?, lowest = CGFloat.infinity
            func consider(_ left: [CardContent.Part], _ right: [CardContent.Part], extra: CGFloat) {
                let tall = max(height(left), height(right)) + extra
                if tall < lowest { (best, lowest) = ((left, right), tall) }
            }
            for cut in content.parts.indices.dropFirst() { consider(Array(content.parts[..<cut]), Array(content.parts[cut...]), extra: 0) }
            for cut in rows.indices.dropFirst() where abs(cut * 2 - rows.count) <= 4 {
                func group(_ some: ArraySlice<(CardContent.Part, CardContent.Row)>, continued: Bool) -> [CardContent.Part] {
                    some.reduce(into: []) { out, next in
                        if out.last?.id != next.0.id { out.append(.init(id: next.0.id, heading: continued && out.isEmpty && rows[cut - 1].0.id == next.0.id ? "" : next.0.heading, rows: [])) }
                        out[out.count - 1].rows.append(next.1)
                    }
                }
                consider(group(rows[..<cut], continued: false), group(rows[cut...], continued: true), extra: 40)
            }
            if let best { (columns, self.height) = ([best.0, best.1], max(height(best.0), height(best.1))) }
        }
        scrolls = self.height > room
        self.height = min(self.height, room)
    }
}

struct AnswerCardView: View {
    let content: CardContent, layout: CardLayout
    /// Rows before this one were already on the card.
    var starts = 0
    let close: () -> Void
    @State private var hovering = false
    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Text(content.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 16)
                button(copied ? "checkmark" : "doc.on.doc", "Copy the list") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(content.plain, forType: .string)
                }
                button("xmark", "Close", action: close)
            }.frame(height: 24)
            if layout.scrolls {
                ScrollView(showsIndicators: false) { list.padding(.bottom, 18) }.frame(height: layout.height)
                    // The last lines fade, which says that there is more.
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.92), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            } else { list.frame(height: layout.height, alignment: .top) }
        }
        .foregroundStyle(.white).padding(.horizontal, 18).padding(.top, 13).padding(.bottom, 17)
        .background(Color(red: 0.07, green: 0.075, blue: 0.095), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.13), lineWidth: 1))
        .shadow(color: .black.opacity(0.42), radius: 20, y: 8)
        .padding(26)
        .environment(\.colorScheme, .dark)
        .onHover { hovering = $0 }
    }

    private var list: some View {
        HStack(alignment: .top, spacing: 28) {
            ForEach(layout.columns.indices, id: \.self) { CardColumn(parts: layout.columns[$0], starts: starts, still: still).frame(width: CardLayout.column) }
        }
    }

    private func button(_ symbol: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)).frame(width: 24, height: 24).background(.white.opacity(0.1), in: Circle()).contentShape(Circle())
        }.buttonStyle(.plain).opacity(hovering ? 1 : 0.4).help(name).accessibilityLabel(name)
    }
}

struct CardColumn: View {
    let parts: [CardContent.Part], starts: Int, still: Bool
    @State private var shown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(parts) { part in
                VStack(alignment: .leading, spacing: 9) {
                    if !part.heading.isEmpty { Text(part.heading).font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentBadgeView.mint).fixedSize(horizontal: false, vertical: true) }
                    ForEach(part.rows) { row in
                        HStack(alignment: .top, spacing: 10) {
                            if let number = row.number {
                                Text("\(number)").font(.system(size: 11, weight: .bold)).monospacedDigit().frame(minWidth: 20, minHeight: 18).background(ScreenMarks.numberColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.name).font(.system(size: 14, weight: row.detail.isEmpty ? .regular : .medium))
                                if !row.detail.isEmpty { Text(row.detail).font(.system(size: 13)).foregroundStyle(.white.opacity(0.66)) }
                            }.fixedSize(horizontal: false, vertical: true)
                        }
                        .opacity(shown || still || row.id < starts ? 1 : 0).offset(y: shown || still || row.id < starts ? 0 : 5)
                        .animation(.easeOut(duration: 0.22).delay(min(0.5, Double(max(0, row.id - starts)) * 0.035)), value: shown)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { shown = true }
    }
}
