import Foundation

struct ToolReply: Equatable {
    let text: String
    let success: Bool
    /// False when a step ran but nothing on screen showed it.
    let isChecked: Bool

    init(_ text: String, success: Bool = true, isChecked: Bool = true) {
        self.text = text
        self.success = success
        self.isChecked = isChecked
    }

    static func refused(_ reason: String) -> Self { Self(reason, success: false) }
}

enum AgentEvent {
    case textDelta(String)
    case turnFinished
    case failed(String)
    case needsSignIn(String)
}

/// A model the program offers, with the reasoning levels it accepts.
struct AgentModel: Codable, Equatable {
    let id: String
    var name: String
    var efforts: [String] = []
}

/// An assistant that only writes text. Jarvis reads its steps and runs them.
@MainActor
protocol AgentSession: AnyObject {
    var events: AsyncStream<AgentEvent> { get }
    func warm() async
    /// Continues the same conversation. The picture is a JPEG of the app in front.
    func startTurn(text: String, image: Data?) async
    /// Late text never reaches a later turn.
    func cancel()
    /// Nil means the program's own model, and its lowest reasoning.
    func setModel(_ model: String?, effort: String?)
    func models() async -> [AgentModel]
    func shutdown()
}

extension AgentSession {
    func startTurn(text: String) async { await startTurn(text: text, image: nil) }
}
