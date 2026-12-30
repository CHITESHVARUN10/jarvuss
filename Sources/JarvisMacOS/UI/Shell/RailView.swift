import Foundation

/// Rail navigation sections, in mock order. About is pinned to the rail bottom.
enum RailSection: String, CaseIterable, Identifiable {
    case setup
    case assistant
    case voice
    case insights
    case routines
    case system
    case appearance
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .setup:       return "Setup"
        case .assistant:   return "Assistant"
        case .voice:       return "Voice"
        case .insights:    return "Insights"
        case .routines:    return "Routines"
        case .system:      return "Settings"
        case .appearance: return "Appearance"
        case .about:       return "About"
        }
    }

    var icon: String {
        switch self {
        case .setup:       return "wand.and.stars"
        case .assistant:   return "message"
        case .voice:       return "mic"
        case .insights:    return "chart.xyaxis.line"
        case .routines:    return "bolt"
        case .system:      return "gearshape"
        case .appearance: return "paintpalette"
        case .about:       return "info.circle"
        }
    }

    /// Sections shown in the main nav column (about is pinned to the bottom).
    static var main: [RailSection] {
        [.setup, .assistant, .voice, .insights, .routines, .system, .appearance]
    }
}
