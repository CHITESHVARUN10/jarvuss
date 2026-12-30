import Foundation
import CoreFoundation

enum LocalSearchKind: String, CaseIterable, Codable {
    case any, folder, pdf, presentation, document, spreadsheet, image, audio, video, mail, note

    var contentTypes: [String] {
        switch self {
        case .any: return []
        case .folder: return ["public.folder"]
        case .pdf: return ["com.adobe.pdf"]
        case .presentation: return ["public.presentation", "com.microsoft.powerpoint.ppt", "org.openxmlformats.presentationml.presentation", "com.apple.keynote.key"]
        case .document: return ["com.microsoft.word.doc", "org.openxmlformats.wordprocessingml.document"]
        case .spreadsheet: return ["public.spreadsheet", "com.microsoft.excel.xls", "org.openxmlformats.spreadsheetml.sheet", "com.apple.iwork.numbers.numbers"]
        case .image: return ["public.image"]
        case .audio: return ["public.audio"]
        case .video: return ["public.movie"]
        case .mail: return ["public.email-message", "com.apple.mail.emlx"]
        case .note: return ["com.apple.notes.note", "net.daringfireball.markdown", "public.plain-text"]
        }
    }
}

enum LocalSearchDate: RawRepresentable, CaseIterable, Codable, Hashable {
    case any, today, yesterday, thisWeek, lastWeek, thisMonth, lastMonth, last7Days, last30Days
    /// `weekday` counts from Sunday = 1; `month` from January = 1. Both mean the most recent one.
    case lastDays(Int), weekday(Int), month(Int)

    /// Choices for the search filters. The valued cases come from speech.
    static let allCases: [LocalSearchDate] = [.any, .today, .yesterday, .thisWeek, .lastWeek, .thisMonth, .lastMonth, .last7Days, .last30Days]
    init?(rawValue: String) {
        if let named = Self.allCases.first(where: { $0.rawValue == rawValue }) { self = named; return }
        let parts = rawValue.split(separator: ":")
        guard parts.count == 2, let value = Int(parts[1]) else { return nil }
        switch parts[0] {
        case "last_days" where (1...3650).contains(value): self = .lastDays(value)
        case "weekday" where (1...7).contains(value): self = .weekday(value)
        case "month" where (1...12).contains(value): self = .month(value)
        default: return nil
        }
    }

    var rawValue: String {
        switch self {
        case .lastDays(let days): return "last_days:\(days)"
        case .weekday(let day): return "weekday:\(day)"
        case .month(let month): return "month:\(month)"
        // Spelled out: `==` on this type uses rawValue, so it can't be used here.
        case .any: return "any"
        case .today: return "today"
        case .yesterday: return "yesterday"
        case .thisWeek: return "this_week"
        case .lastWeek: return "last_week"
        case .thisMonth: return "this_month"
        case .lastMonth: return "last_month"
        case .last7Days: return "last_7_days"
        case .last30Days: return "last_30_days"
        }
    }

    func interval(now: Date, calendar: Calendar) -> DateInterval? {
        let start = calendar.startOfDay(for: now)
        switch self {
        case .any: return nil
        case .today: return DateInterval(start: start, end: calendar.date(byAdding: .day, value: 1, to: start)!)
        case .yesterday: return DateInterval(start: calendar.date(byAdding: .day, value: -1, to: start)!, end: start)
        case .thisWeek: return calendar.dateInterval(of: .weekOfYear, for: now)
        case .lastWeek: return calendar.dateInterval(of: .weekOfYear, for: calendar.date(byAdding: .weekOfYear, value: -1, to: now)!)
        case .thisMonth: return calendar.dateInterval(of: .month, for: now)
        case .lastMonth: return calendar.dateInterval(of: .month, for: calendar.date(byAdding: .month, value: -1, to: now)!)
        case .last7Days: return DateInterval(start: calendar.date(byAdding: .day, value: -7, to: now)!, end: now)
        case .last30Days: return DateInterval(start: calendar.date(byAdding: .day, value: -30, to: now)!, end: now)
        case .lastDays(let days): return DateInterval(start: calendar.date(byAdding: .day, value: -days, to: now)!, end: now)
        case .weekday(let day):
            let back = (calendar.component(.weekday, from: now) - day + 7) % 7
            return calendar.dateInterval(of: .day, for: calendar.date(byAdding: .day, value: -back, to: now)!)
        case .month(let month):
            let back = (calendar.component(.month, from: now) - month + 12) % 12
            return calendar.dateInterval(of: .month, for: calendar.date(byAdding: .month, value: -back, to: now)!)
        }
    }
}

struct LocalSearchRequest: Equatable, Codable, CustomStringConvertible {
    enum Mode: String, Codable { case name, content }
    var query = ""
    var mode: Mode = .name
    var kind: LocalSearchKind = .any
    var scopes: [String] = []
    var date: LocalSearchDate = .any
    /// Compare the day the file arrived instead of the day it changed.
    var added = false
    var minimumBytes: Int64 = 0
    var maximumBytes: Int64 = 0 // zero = no upper bound

    private static let numberWords = ["zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10"]
    var nameTokens: [[String]] {
        query.split(whereSeparator: \.isWhitespace).map { token in
            let literal = String(token)
            if let digit = Self.numberWords[literal.lowercased()] { return [literal, digit] }
            return [literal]
        }
    }
    static func normalizedSpokenName(_ name: String) -> String {
        name.lowercased().split(whereSeparator: \.isWhitespace).map { numberWords[String($0)] ?? String($0) }.joined(separator: " ")
    }
    func matchesName(_ name: String) -> Bool {
        nameTokens.allSatisfy { alternatives in
            alternatives.contains { name.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    var arguments: [String: Any] {
        ["query": query, "mode": mode.rawValue, "kind": kind.rawValue,
         "scope": scopes.joined(separator: "|"), "date": date.rawValue,
         "min_bytes": minimumBytes, "max_bytes": maximumBytes]
    }

    var description: String {
        let data = try! JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    init(query: String = "", mode: Mode = .name, kind: LocalSearchKind = .any, scopes: [String] = [],
         date: LocalSearchDate = .any, added: Bool = false, minimumBytes: Int64 = 0, maximumBytes: Int64 = 0) {
        self.query = query; self.mode = mode; self.kind = kind; self.scopes = scopes
        self.date = date; self.added = added; self.minimumBytes = minimumBytes; self.maximumBytes = maximumBytes
    }

    init?(arguments: [String: Any]) {
        guard let query = arguments["query"] as? String,
              let mode = Mode(rawValue: arguments["mode"] as? String ?? ""),
              let kind = LocalSearchKind(rawValue: arguments["kind"] as? String ?? ""),
              let scope = arguments["scope"] as? String,
              let date = LocalSearchDate(rawValue: arguments["date"] as? String ?? ""),
              let minimum = Self.integer(arguments["min_bytes"]),
              let maximum = Self.integer(arguments["max_bytes"]),
              minimum >= 0, maximum >= 0, maximum == 0 || maximum >= minimum,
              query.count <= 512, scope.count <= 2048 else { return nil }
        self.init(query: query, mode: mode, kind: kind, scopes: scope.split(separator: "|").map(String.init),
                  date: date, minimumBytes: minimum, maximumBytes: maximum)
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0, double < Double(Int64.max), double.rounded() == double else { return nil }
        return number.int64Value
    }

    func predicate(now: Date = Date(), calendar: Calendar = .current) -> NSPredicate {
        var terms: [NSPredicate] = []
        // Build predicates with bound values. A spoken query never becomes predicate syntax.
        if !query.isEmpty {
            let field = mode == .content ? "kMDItemTextContent" : "kMDItemFSName"
            // A multiword filename can contain separators or extra words between tokens.
            let tokens = mode == .name ? nameTokens : query.split(whereSeparator: \.isWhitespace).map { [String($0)] }
            for alternatives in tokens {
                let predicates = alternatives.map { NSPredicate(format: "%K CONTAINS[cd] %@", field, $0) }
                terms.append(predicates.count == 1 ? predicates[0] : NSCompoundPredicate(orPredicateWithSubpredicates: predicates))
            }
        }
        if !kind.contentTypes.isEmpty {
            let types = kind.contentTypes.map {
                NSPredicate(format: "kMDItemContentTypeTree == %@", $0)
            }
            // NSMetadataQuery rejects one-child OR/AND predicates even
            // though NSPredicate.evaluate accepts them (PDF has one UTI).
            terms.append(types.count == 1 ? types[0] : NSCompoundPredicate(orPredicateWithSubpredicates: types))
        }
        if let interval = date.interval(now: now, calendar: calendar) {
            let field = added ? "kMDItemDateAdded" : "kMDItemFSContentChangeDate"
            terms.append(NSPredicate(format: "%K >= %@ AND %K < %@", field, interval.start as NSDate, field, interval.end as NSDate))
        }
        if minimumBytes > 0 { terms.append(NSPredicate(format: "kMDItemFSSize >= %@", NSNumber(value: minimumBytes))) }
        if maximumBytes > 0 { terms.append(NSPredicate(format: "kMDItemFSSize <= %@", NSNumber(value: maximumBytes))) }
        if kind != .folder { terms.append(NSPredicate(format: "kMDItemContentType != %@", "public.folder")) }
        if terms.isEmpty { return NSPredicate(value: true) }
        return terms.count == 1 ? terms[0] : NSCompoundPredicate(andPredicateWithSubpredicates: terms)
    }
}

enum FileResultOperation: String, Codable { case open, preview, reveal }

struct FileResultSelection: Equatable {
    let operation: FileResultOperation
    let index: Int // one-based; zero refers to the selected row
}
