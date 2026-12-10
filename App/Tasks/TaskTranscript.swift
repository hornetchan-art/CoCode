import Foundation

/// Turns Claude Code's stream-json output (plus cocode-run's own notes) into
/// rows for the task screen. Feed it lines as they arrive.
struct TaskTranscript {
    struct ToolCall: Hashable {
        var id: String
        var name: String
        var input: JSONValue
        var result: String?
        var isError = false
        /// Base64 images in the tool result (browser screenshots).
        var images: [String] = []
    }

    /// One entry of Claude Code's todo list (TodoWrite).
    struct Todo: Hashable {
        var content: String
        var status: String
        var activeForm: String?
    }

    enum Row: Hashable {
        /// queued: sent while Claude Code was working.
        case prompt(String, attachments: [String], queued: Bool)
        case text(String)
        case thinking(String)
        case tool(ToolCall)
        case result(success: Bool, text: String?, costUsd: Double?, seconds: Double?)
        case info(String)
        case error(String)
    }

    private(set) var rows: [Row] = []
    /// The id of rows[0]. Loading earlier events puts rows in front; lowering this by
    /// as many keeps every shown row's id, so SwiftUI doesn't rebuild the whole list.
    var idBase = 0

    struct IdentifiedRow: Identifiable {
        let id: Int
        let row: Row
    }

    var identifiedRows: [IdentifiedRow] {
        rows.enumerated().map { IdentifiedRow(id: idBase + $0.offset, row: $0.element) }
    }

    private var toolIndex: [String: Int] = [:]
    /// The newest screenshot, for the task header.
    private(set) var latestImage: String?
    /// Slash commands and skills the server's Claude Code offers (from its init event).
    private(set) var slashCommands: [String] = []
    /// The latest todo list Claude Code wrote.
    private(set) var todos: [Todo] = []
    /// Tokens in the main agent's latest request (input plus cache), i.e. how full its context is.
    private(set) var contextTokens = 0
    /// Whether assistant events carry real usage. Some gateways report 0 there; then
    /// `contextTokens` is estimated from each result's totals instead.
    private var hasMessageUsage = false
    /// The model's context window, from the latest result event's `modelUsage`.
    private(set) var contextWindow: Int?

    mutating func ingest(_ text: String) {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8), let event = try? JSONValue.decode(data) else { continue }
            ingest(event)
        }
    }

    mutating func ingest(_ event: JSONValue) {
        switch event["type"]?.stringValue {
        case "cocode":
            let text = event["text"]?.stringValue ?? ""
            switch event["subtype"]?.stringValue {
            case "prompt":
                let files = (event["attachments"]?.arrayValue ?? []).compactMap(\.stringValue)
                rows.append(.prompt(text, attachments: files, queued: event["queued"] == .bool(true)))
            case "error": rows.append(.error(text))
            default: rows.append(.info(text))
            }
        case "system":
            if event["subtype"]?.stringValue == "init" {
                let commands = (event["slash_commands"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !$0.hasPrefix("_") }
                if !commands.isEmpty { slashCommands = commands }
                let model = event["model"]?.stringValue ?? ""
                let mcp = (event["mcp_servers"]?.arrayValue ?? []).compactMap { server -> String? in
                    guard let name = server["name"]?.stringValue, let status = server["status"]?.stringValue,
                          status != "connected" else { return nil }
                    return "\(name): \(status)"
                }
                var info = L.t("开始 · \(model)", "Started · \(model)")
                if !mcp.isEmpty { info += " · " + mcp.joined(separator: ", ") }
                rows.append(.info(info))
            }
        case "assistant":
            // Subagents report their own usage; only the main agent's says how full the task's context is.
            if event["parent_tool_use_id"]?.stringValue == nil, let usage = event["message"]?["usage"] {
                let used = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                    .compactMap { usage[$0]?.intValue }.reduce(0, +)
                if used > 0 {
                    contextTokens = used
                    hasMessageUsage = true
                }
            }
            for block in event["message"]?["content"]?.arrayValue ?? [] {
                switch block["type"]?.stringValue {
                case "text":
                    if let text = block["text"]?.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        rows.append(.text(text))
                    }
                case "thinking":
                    if let text = block["thinking"]?.stringValue, !text.isEmpty { rows.append(.thinking(text)) }
                case "tool_use":
                    let id = block["id"]?.stringValue ?? UUID().uuidString
                    let call = ToolCall(id: id, name: block["name"]?.stringValue ?? "?", input: block["input"] ?? .null)
                    if call.name == "TodoWrite", let items = call.input["todos"]?.arrayValue {
                        todos = items.compactMap { item in
                            guard let content = item["content"]?.stringValue else { return nil }
                            return Todo(content: content, status: item["status"]?.stringValue ?? "pending",
                                        activeForm: item["activeForm"]?.stringValue)
                        }
                    }
                    toolIndex[id] = rows.count
                    rows.append(.tool(call))
                default:
                    break
                }
            }
        case "user":
            for block in event["message"]?["content"]?.arrayValue ?? [] where block["type"]?.stringValue == "tool_result" {
                guard let id = block["tool_use_id"]?.stringValue, let index = toolIndex[id],
                      case var .tool(call) = rows[index] else { continue }
                let (text, images) = Self.flatten(block["content"])
                call.result = text
                call.isError = block["is_error"] == .bool(true)
                call.images = images
                if let last = images.last { latestImage = last }
                rows[index] = .tool(call)
            }
        case "result":
            let success = event["subtype"]?.stringValue == "success" && event["is_error"] != .bool(true)
            let cost: Double? = { if case let .number(v)? = event["total_cost_usd"] { return v }; return nil }()
            let seconds: Double? = { if case let .number(v)? = event["duration_ms"] { return v / 1000 }; return nil }()
            var text = event["result"]?.stringValue
            if !success, text == nil {
                text = (event["errors"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: "\n")
            }
            // The result repeats Claude Code's last message, which is already shown above.
            let trimmed = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let shown = text.map(trimmed), !shown.isEmpty,
               let lastText = rows.reversed().lazy.compactMap({ row -> String? in if case let .text(t) = row { return t }; return nil }).first,
               trimmed(lastText) == shown {
                text = nil
            }
            rows.append(.result(success: success, text: text, costUsd: cost, seconds: seconds))
            if !hasMessageUsage { estimateContext(from: event) }
            if let windows = event["modelUsage"]?.objectValue?.values.compactMap({ $0["contextWindow"]?.intValue }), let window = windows.max() {
                contextWindow = window
            }
        default:
            break
        }
    }

    /// A result's usage is the sum over its `num_turns` requests, and each request
    /// resends the whole context, so the sum is roughly n × (first + last) / 2.
    /// The first request is about where the previous turn ended, which gives the last.
    private mutating func estimateContext(from result: JSONValue) {
        guard let usage = result["usage"] else { return }
        let total = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
            .compactMap { usage[$0]?.intValue }.reduce(0, +)
        let requests = max(1, result["num_turns"]?.intValue ?? 1)
        guard total > 0 else { return }
        let average = total / requests
        let start = contextTokens > 0 ? contextTokens : average
        contextTokens = max(average, 2 * average - start)
    }

    /// Tool results are a string or a list of text/image blocks.
    static func flatten(_ content: JSONValue?) -> (String, [String]) {
        guard let content else { return ("", []) }
        if let text = content.stringValue { return (text, []) }
        var texts: [String] = []
        var images: [String] = []
        for item in content.arrayValue ?? [] {
            switch item["type"]?.stringValue {
            case "text": if let t = item["text"]?.stringValue { texts.append(t) }
            case "image": if let d = item["source"]?["data"]?.stringValue { images.append(d) }
            default: break
            }
        }
        return (texts.joined(separator: "\n"), images)
    }

    /// One line describing a tool call, for the collapsed row.
    static func summary(name: String, input: JSONValue) -> String {
        func s(_ key: String) -> String? { input[key]?.stringValue }
        let short = name.replacingOccurrences(of: "mcp__playwright__browser_", with: "browser ")
            .replacingOccurrences(of: "mcp__", with: "")
        switch name {
        case "Bash": return "$ " + (s("command") ?? "")
        case "Read", "Write", "Edit", "MultiEdit", "NotebookEdit":
            return "\(name) " + (s("file_path") ?? s("notebook_path") ?? "")
        case "Glob", "Grep": return "\(name) " + (s("pattern") ?? "")
        case "WebFetch": return "WebFetch " + (s("url") ?? "")
        case "WebSearch": return "WebSearch " + (s("query") ?? "")
        case "TodoWrite":
            let items = input["todos"]?.arrayValue ?? []
            let done = items.filter { $0["status"]?.stringValue == "completed" }.count
            return L.t("待办清单 \(done)/\(items.count)", "Todo list \(done)/\(items.count)")
        case "AskUserQuestion":
            return L.t("提问：", "Question: ") + ((input["questions"]?.arrayValue ?? []).compactMap { $0["question"]?.stringValue }.joined(separator: " / "))
        case "ExitPlanMode": return L.t("提交计划", "Plan ready for approval")
        case "Task", "Agent": return "\(name) " + (s("description") ?? "")
        case "mcp__playwright__browser_navigate": return "\(short) " + (s("url") ?? "")
        case "mcp__playwright__browser_click", "mcp__playwright__browser_hover":
            return "\(short) " + (s("element") ?? s("ref") ?? "")
        case "mcp__playwright__browser_type", "mcp__playwright__browser_fill_form":
            return "\(short) " + (s("element") ?? "")
        default:
            guard let data = try? input.encoded(), var text = String(data: data, encoding: .utf8) else { return short }
            if text.count > 120 { text = String(text.prefix(120)) + "…" }
            return "\(short) \(text)"
        }
    }
}
