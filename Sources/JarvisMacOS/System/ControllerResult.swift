import Foundation

enum EffectVerification: String, Sendable {
    case verified, submitted, unavailable, failed
}

struct ControllerResult: Sendable {
    let message: String
    let success: Bool
    let verification: EffectVerification
    var assistantActed: Bool?
    init(message: String, success: Bool, verification: EffectVerification? = nil) {
        self.message = message; self.success = success
        self.verification = success ? (verification ?? .submitted) : .failed
    }
    /// The app took the request, but nothing on screen shows that it worked.
    static func unchecked(_ message: String) -> Self {
        Self(message: message + " I couldn’t check the result.", success: true, verification: .unavailable)
    }
}
