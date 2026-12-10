import Foundation

/// Native adapters only. Parsing, precedence, literals and schema validation
/// have one owner in Rust; these methods retain the existing test seam.
extension ActionPlanner {
    func ruleBasedPlan(cleaned: String, lower: String) -> [PlannedAction]? {
        coreRuleCommand(raw: cleaned).map(RustPipeline.map)
    }
    func parseMediaCommand(_ text: String) -> PlannedAction? {
        coreParseMediaCommand(raw: text).flatMap(RustPipeline.map)
    }
    func parseFileQuery(_ text: String) -> PlannedAction? {
        coreParseFileQuery(raw: text).flatMap(RustPipeline.map)
    }
    func splitByConjunction(_ text: String) -> [String] { coreCommandParts(raw: text) }
}
