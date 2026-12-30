import Foundation

enum StatsRange: String, CaseIterable {
    case day = "Day"
    case week = "Week"
    case year = "Year"
    case lifetime = "Lifetime"
}

struct StatsSummary {
    var talkSecs: Double = 0
    var sessions: Int = 0
    var chars: Int = 0
    var tokensPrompt: Int = 0
    var tokensCompletion: Int = 0
    var copies: Int = 0
    var commandsRun: Int = 0
    var commandsFailed: Int = 0
    var timeSavedSecs: Double = 0

    static func sum(_ buckets: [DayBucket]) -> StatsSummary {
        var s = StatsSummary()
        for b in buckets {
            s.talkSecs += b.talkSecs
            s.sessions += b.sessions
            s.chars += b.charsDictated
            s.tokensPrompt += b.tokensPromptEst
            s.tokensCompletion += b.tokensCompletionEst
            s.copies += b.copies
            s.commandsRun += b.commandsRun
            s.commandsFailed += b.commandsFailed
            s.timeSavedSecs += b.timeSavedSecs
        }
        return s
    }

    var successPct: Double {
        let total = commandsRun + commandsFailed
        guard total > 0 else { return 0 }
        return Double(commandsRun) / Double(total) * 100
    }
}

struct StatsProvider {
    let dbManager: EventLogging

    func buckets(for range: StatsRange) async -> [DayBucket] {
        let sinceDays: Int
        switch range {
        case .day: sinceDays = 0
        case .week: sinceDays = 6
        case .year: sinceDays = 364
        case .lifetime: sinceDays = 3650
        }
        let today = DayBucket.dayString()
        var merged: [String: DayBucket] = [:]
        for b in await dbManager.fetchDailyStats(sinceDays: sinceDays) {
            merged[b.day] = b
        }
        for b in StatsRecorder.shared.bufferedDays() {
            if b.day < todayMinus(days: sinceDays, from: today) { continue }
            if var existing = merged[b.day] {
                existing.talkSecs += b.talkSecs
                existing.sessions += b.sessions
                existing.charsDictated += b.charsDictated
                existing.tokensPromptEst += b.tokensPromptEst
                existing.tokensCompletionEst += b.tokensCompletionEst
                existing.copies += b.copies
                existing.commandsRun += b.commandsRun
                existing.commandsFailed += b.commandsFailed
                existing.timeSavedSecs += b.timeSavedSecs
                merged[b.day] = existing
            } else {
                merged[b.day] = b
            }
        }
        let live = StatsRecorder.shared.snapshot()
        if live.day >= todayMinus(days: sinceDays, from: today) {
            if merged[live.day] == nil
                && (live.sessions > 0 || live.copies > 0 || live.commandsRun > 0 || live.tokensPromptEst > 0)
            {
                merged[live.day] = live
            }
        }
        return merged.values.sorted { $0.day < $1.day }
    }

    private func todayMinus(days: Int, from today: String) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .iso8601)
        fmt.dateFormat = "yyyy-MM-dd"
        guard let date = fmt.date(from: today) else { return today }
        let past = Calendar(identifier: .iso8601).date(byAdding: .day, value: -days, to: date) ?? date
        return fmt.string(from: past)
    }
}
