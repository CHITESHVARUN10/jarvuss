import AppKit
import Charts
import SwiftUI

/// Puts headings, lists, tables and charts into the document in front, the way the
/// app itself would paste them, and gives the clipboard back afterwards.
@MainActor
enum RichPaste {
    enum Block: Equatable { case heading(Int, String), paragraph(String), bullets([String]), numbers([String]), table([[String]]) }

    /// A small part of Markdown: # headings, - and 1. lists, | tables |, **bold** and *italic*.
    nonisolated static func blocks(_ text: String) -> [Block] {
        var found: [Block] = []
        for raw in text.replacingOccurrences(of: "\\n", with: "\n").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("|"), line.count > 1 {
                var cells = line.dropFirst().components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                if line.hasSuffix("|") { cells.removeLast() }
                if cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } }) { continue }
                if case .table(let rows)? = found.last, raw != "" { found[found.count - 1] = .table(rows + [cells]) } else { found.append(.table([cells])) }
            } else if let match = line.firstMatch(of: #/^(#{1,4}) +(.+)$/#) { found.append(.heading(match.1.count, String(match.2))) }
            else if let match = line.firstMatch(of: #/^[-*•] +(.+)$/#) {
                if case .bullets(let items)? = found.last { found[found.count - 1] = .bullets(items + [String(match.1)]) } else { found.append(.bullets([String(match.1)])) }
            } else if let match = line.firstMatch(of: #/^\d+[.)] +(.+)$/#) {
                if case .numbers(let items)? = found.last { found[found.count - 1] = .numbers(items + [String(match.1)]) } else { found.append(.numbers([String(match.1)])) }
            } else { found.append(.paragraph(line)) }
        }
        return found
    }

    nonisolated static func html(_ text: String) -> String {
        func inline(_ words: String) -> String {
            words.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: #"\*\*(.+?)\*\*"#, with: "<b>$1</b>", options: .regularExpression)
                .replacingOccurrences(of: #"(?<![*\w])\*([^*\s][^*]*?)\*(?![*\w])"#, with: "<i>$1</i>", options: .regularExpression)
        }
        return "<meta charset=\"utf-8\">" + blocks(text).map { block in
            switch block {
            case .heading(let level, let words): return "<h\(level)>\(inline(words))</h\(level)>"
            case .paragraph(let words): return "<p>\(inline(words))</p>"
            case .bullets(let items): return "<ul>\(items.map { "<li>\(inline($0))</li>" }.joined())</ul>"
            case .numbers(let items): return "<ol>\(items.map { "<li>\(inline($0))</li>" }.joined())</ol>"
            case .table(let rows):
                let width = rows.map(\.count).max() ?? 0
                let lines = rows.enumerated().map { index, cells in
                    "<tr>" + (0..<width).map { column in
                        let words = inline(column < cells.count ? cells[column] : "")
                        let look = "border:1px solid #9aa0a6;padding:6px 8px" + (index == 0 ? ";background-color:#e8eaed" : "")
                        return "<td style=\"\(look)\">\(index == 0 ? "<b>\(words)</b>" : words)</td>"
                    }.joined() + "</tr>"
                }
                return "<table style=\"border-collapse:collapse\"><tbody>\(lines.joined())</tbody></table><p></p>"
            }
        }.joined()
    }

    nonisolated static func plain(_ text: String) -> String {
        blocks(text).map { block in
            switch block {
            case .heading(_, let words), .paragraph(let words): return words
            case .bullets(let items): return items.map { "• " + $0 }.joined(separator: "\n")
            case .numbers(let items): return items.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            case .table(let rows): return rows.map { $0.joined(separator: "\t") }.joined(separator: "\n")
            }
        }.joined(separator: "\n").replacingOccurrences(of: "**", with: "")
    }

    // MARK: - Charts

    struct ChartData: Equatable { let kind: String, title: String, points: [Point] }
    struct Point: Equatable, Identifiable { let id: Int; let name: String, value: Double }

    /// "bar | Sales by month | Jan=120 | Feb=150"
    nonisolated static func chart(_ text: String) -> ChartData? {
        let parts = text.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 4, ["bar", "line", "pie"].contains(parts[0].lowercased()) else { return nil }
        let points = parts.dropFirst(2).enumerated().compactMap { index, part -> Point? in
            guard let cut = part.lastIndex(of: "="), let value = Double(part[part.index(after: cut)...].filter { $0.isNumber || ".-".contains($0) }), value.isFinite else { return nil }
            return Point(id: index, name: part[..<cut].trimmingCharacters(in: .whitespaces), value: value)
        }
        guard points.count == parts.count - 2, points.count <= 24, parts[0].lowercased() != "pie" || points.allSatisfy({ $0.value >= 0 }) else { return nil }
        return ChartData(kind: parts[0].lowercased(), title: parts[1], points: points)
    }

    static func picture(_ data: ChartData) -> Data? {
        let view = ChartPicture(data: data).frame(width: 620, height: 360).background(.white).environment(\.colorScheme, .light)
        let drawing = ImageRenderer(content: view)
        drawing.scale = 2
        guard let image = drawing.cgImage else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: image)
        bitmap.size = NSSize(width: 620, height: 360)
        return bitmap.representation(using: .png, properties: [:])
    }

    // MARK: - Pasting

    static func text(_ text: String, in app: NSRunningApplication) async -> Bool {
        let html = html(text), plain = plain(text)
        return await paste(in: app) { item in
            item.setString(html, forType: .html)
            item.setString(plain, forType: .string)
        }
    }

    static func image(_ png: Data, in app: NSRunningApplication) async -> Bool {
        await paste(in: app) { $0.setData(png, forType: .png) }
    }

    private static func paste(in app: NSRunningApplication, _ fill: (NSPasteboardItem) -> Void) async -> Bool {
        let board = NSPasteboard.general
        let old = (board.pasteboardItems ?? []).map { item in item.types.compactMap { type in item.data(forType: type).map { (type, $0) } } }
        let item = NSPasteboardItem()
        fill(item)
        // Clipboard histories leave out what is only passing through.
        item.setString("", forType: .init("org.nspasteboard.TransientType"))
        board.clearContents()
        guard board.writeObjects([item]), FrontApp.shared.hasKeys(app) else { return false }
        let mine = board.changeCount
        let pressed = await KeySender.press("cmd+v")
        // Pages read the clipboard a moment after the key.
        try? await Task.sleep(for: .milliseconds(900))
        // Something copied meanwhile is newer than what was there before.
        if board.changeCount == mine {
            board.clearContents()
            board.writeObjects(old.filter { !$0.isEmpty }.map { types in
                let item = NSPasteboardItem()
                for (type, data) in types { item.setData(data, forType: type) }
                return item
            })
        }
        return pressed
    }
}

private struct ChartPicture: View {
    let data: RichPaste.ChartData
    private static let colors: [Color] = [.init(red: 0.16, green: 0.42, blue: 0.86), .init(red: 0.93, green: 0.49, blue: 0.19), .init(red: 0.17, green: 0.63, blue: 0.51), .init(red: 0.78, green: 0.27, blue: 0.42), .init(red: 0.55, green: 0.42, blue: 0.78), .init(red: 0.55, green: 0.57, blue: 0.6)]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(data.title).font(.system(size: 19, weight: .semibold)).foregroundStyle(.black)
            Chart(data.points) { point in
                switch data.kind {
                case "line":
                    LineMark(x: .value("Name", point.name), y: .value("Value", point.value)).foregroundStyle(Self.colors[0]).lineStyle(.init(lineWidth: 2.5))
                    PointMark(x: .value("Name", point.name), y: .value("Value", point.value)).foregroundStyle(Self.colors[0]).annotation(position: .top) { number(point) }
                case "pie":
                    SectorMark(angle: .value("Value", point.value), angularInset: 1.5).foregroundStyle(Self.colors[point.id % Self.colors.count])
                        .annotation(position: .overlay) { Text(point.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white) }
                default:
                    BarMark(x: .value("Name", point.name), y: .value("Value", point.value), width: .ratio(0.6)).foregroundStyle(Self.colors[0]).cornerRadius(3).annotation(position: .top) { number(point) }
                }
            }
            .chartXScale(domain: data.points.map(\.name))
        }
        .padding(22)
    }

    private func number(_ point: RichPaste.Point) -> some View {
        Text(point.value.formatted(.number.precision(.fractionLength(0...2)))).font(.system(size: 12)).foregroundStyle(Color(white: 0.3))
    }
}
