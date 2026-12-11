import Foundation

/// Picks model names for Claude Code from the endpoint's model list.
/// Claude Code asks for names like "claude-opus-…"; gateways often call them
/// something else ("kiro/claude-opus-5.5"), and an unknown name fails the task.
enum ClaudeCodeModels {
    /// Environment for ~/.cocode/env. `main` is what tasks use by default;
    /// the opus/sonnet/haiku aliases map to the gateway's own Claude names when found.
    /// Any other model can be `main`, since the gateway serves them over /v1/messages.
    static func env(available: [String], main preferred: String?) -> [String: String] {
        let claude = available.filter { $0.lowercased().contains("claude") }
        func first(_ word: String) -> String? { claude.first { $0.lowercased().contains(word) } }
        let opus = first("opus"), sonnet = first("sonnet"), haiku = first("haiku")
        let main = preferred.flatMap { $0.isEmpty ? nil : $0 } ?? sonnet ?? opus ?? claude.first ?? available.first ?? ""
        return [
            "ANTHROPIC_MODEL": main,
            "ANTHROPIC_DEFAULT_OPUS_MODEL": opus ?? "",
            "ANTHROPIC_DEFAULT_SONNET_MODEL": sonnet ?? "",
            "ANTHROPIC_DEFAULT_HAIKU_MODEL": haiku ?? "",
            // Older Claude Code versions read this for background work.
            "ANTHROPIC_SMALL_FAST_MODEL": haiku ?? "",
        ]
    }

    /// Models offered for a Claude Code task: every model the endpoint lists.
    static func choices(_ available: [String]) -> [String] {
        available
    }
}
