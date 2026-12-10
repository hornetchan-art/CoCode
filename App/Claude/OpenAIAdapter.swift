import Foundation

/// The result of one assistant turn, whichever API produced it. Content is
/// always in Messages API form (text and tool_use blocks), which is how
/// conversations are stored.
struct AssistantTurn {
    var content: [JSONValue]
    var stopReason: String?
    /// What the endpoint reported for this turn; 0 when it didn't say.
    var inputTokens = 0
    var outputTokens = 0

    var toolUses: [JSONValue] { content.filter { $0["type"]?.stringValue == "tool_use" } }
}

/// Which wire format to use for chat.
enum ChatProtocol: String, CaseIterable, Identifiable {
    /// Claude models use /v1/messages, everything else /v1/chat/completions.
    case auto
    case anthropic
    case openai

    var id: String { rawValue }
    static let key = "chatProtocol"

    static var current: ChatProtocol {
        ChatProtocol(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .auto
    }

    var title: String {
        switch self {
        case .auto: return L.t("自动", "Auto")
        case .anthropic: return L.t("Claude 格式", "Claude format")
        case .openai: return L.t("OpenAI 格式", "OpenAI format")
        }
    }

    /// The format actually used for `model`.
    func resolved(for model: String) -> ChatProtocol {
        guard self == .auto else { return self }
        return model.lowercased().contains("claude") ? .anthropic : .openai
    }
}

/// Converts between the stored Messages API history and OpenAI Chat Completions.
enum OpenAIAdapter {
    static func tools(_ tools: [JSONValue]) -> [JSONValue] {
        tools.map { tool in
            [
                "type": "function",
                "function": [
                    "name": tool["name"] ?? "",
                    "description": tool["description"] ?? "",
                    "parameters": tool["input_schema"] ?? ["type": "object", "properties": [:]],
                ],
            ]
        }
    }

    static func messages(system: String, history: [JSONValue]) -> [JSONValue] {
        var result: [JSONValue] = [["role": "system", "content": .string(system)]]
        for message in history {
            let blocks = message["content"]?.arrayValue ?? (message["content"]?.stringValue.map { [["type": "text", "text": .string($0)]] } ?? [])
            if message["role"]?.stringValue == "assistant" {
                let text = blocks.filter { $0["type"]?.stringValue == "text" }.compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
                let calls: [JSONValue] = blocks.filter { $0["type"]?.stringValue == "tool_use" }.map { use in
                    let arguments = (try? (use["input"] ?? .object([:])).encoded()).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                    return ["id": use["id"] ?? "", "type": "function",
                            "function": ["name": use["name"] ?? "", "arguments": .string(arguments)]]
                }
                var assistant: JSONValue = ["role": "assistant", "content": text.isEmpty ? .null : .string(text)]
                if !calls.isEmpty { assistant["tool_calls"] = .array(calls) }
                result.append(assistant)
                continue
            }
            // User turn: tool results become `tool` messages; images in them follow
            // as a user message, since tool messages can only carry text.
            var parts: [JSONValue] = []
            var toolImages: [JSONValue] = []
            for block in blocks {
                switch block["type"]?.stringValue {
                case "text":
                    parts.append(["type": "text", "text": block["text"] ?? ""])
                case "image":
                    if let part = imagePart(block) { parts.append(part) }
                case "document":
                    // Chat Completions has no common PDF input; say it was left out.
                    parts.append(["type": "text", "text": .string("[PDF \(block["title"]?.stringValue ?? "") not sent: this endpoint takes no PDFs]")])
                case "tool_result":
                    let (text, _) = TaskTranscript.flatten(block["content"])
                    let images = (block["content"]?.arrayValue ?? []).filter { $0["type"]?.stringValue == "image" }.compactMap(imagePart)
                    var body = text
                    if !images.isEmpty { body += (body.isEmpty ? "" : "\n") + "[screenshot attached below]" }
                    if block["is_error"] == .bool(true) { body = "Error: " + body }
                    result.append(["role": "tool", "tool_call_id": block["tool_use_id"] ?? "", "content": .string(body.isEmpty ? "(empty)" : body)])
                    toolImages += images
                default:
                    break
                }
            }
            if !toolImages.isEmpty {
                result.append(["role": "user", "content": .array([["type": "text", "text": "Screenshot from the tool call above:"]] + toolImages)])
            }
            if !parts.isEmpty {
                // Plain text stays a string; some gateways only accept that.
                if parts.count == 1, let text = parts[0]["text"]?.stringValue, parts[0]["type"]?.stringValue == "text" {
                    result.append(["role": "user", "content": .string(text)])
                } else {
                    result.append(["role": "user", "content": .array(parts)])
                }
            }
        }
        return result
    }

    private static func imagePart(_ block: JSONValue) -> JSONValue? {
        guard let data = block["source"]?["data"]?.stringValue else { return nil }
        let type = block["source"]?["media_type"]?.stringValue ?? "image/jpeg"
        return ["type": "image_url", "image_url": ["url": .string("data:\(type);base64,\(data)")]]
    }
}

/// Assembles a streamed Chat Completions response.
struct ChatCompletionStream {
    enum Update {
        case text(String)
        case finished
    }

    private var text = ""
    private var calls: [Int: (id: String, name: String, arguments: String)] = [:]
    private(set) var finishReason: String?
    private(set) var error: String?
    /// From a `usage` object, which some endpoints add to the last chunk.
    private(set) var inputTokens = 0
    private(set) var outputTokens = 0

    mutating func handle(_ payload: String) -> Update? {
        if payload.trimmingCharacters(in: .whitespaces) == "[DONE]" { return .finished }
        guard let event = try? JSONValue.decode(Data(payload.utf8)) else { return nil }
        if let message = event["error"]?["message"]?.stringValue ?? event["error"]?.stringValue {
            error = message
            return .finished
        }
        if let usage = event["usage"], usage != .null {
            inputTokens = usage["prompt_tokens"]?.intValue ?? inputTokens
            outputTokens = usage["completion_tokens"]?.intValue ?? outputTokens
        }
        guard let choice = event["choices"]?.arrayValue?.first else { return nil }
        if let reason = choice["finish_reason"]?.stringValue { finishReason = reason }
        let delta = choice["delta"] ?? choice["message"] ?? .null
        var update: Update?
        if let piece = delta["content"]?.stringValue, !piece.isEmpty {
            text += piece
            update = .text(piece)
        }
        for call in delta["tool_calls"]?.arrayValue ?? [] {
            let index = call["index"]?.intValue ?? calls.count
            var entry = calls[index] ?? (id: "", name: "", arguments: "")
            if let id = call["id"]?.stringValue, !id.isEmpty { entry.id = id }
            if let name = call["function"]?["name"]?.stringValue, !name.isEmpty, entry.name.isEmpty { entry.name = name }
            entry.arguments += call["function"]?["arguments"]?.stringValue ?? ""
            calls[index] = entry
        }
        return update
    }

    var turn: AssistantTurn {
        var content: [JSONValue] = []
        if !text.isEmpty { content.append(["type": "text", "text": .string(text)]) }
        for index in calls.keys.sorted() {
            guard let call = calls[index], !call.name.isEmpty else { continue }
            let input = (try? JSONValue.decode(Data(call.arguments.utf8))) ?? .object([:])
            let id = call.id.isEmpty ? "call_\(index)_\(UUID().uuidString.prefix(8))" : call.id
            content.append(["type": "tool_use", "id": .string(id), "name": .string(call.name), "input": input])
        }
        let hasTools = content.contains { $0["type"]?.stringValue == "tool_use" }
        return AssistantTurn(content: content, stopReason: hasTools ? "tool_use" : (finishReason == "length" ? "max_tokens" : "end_turn"),
                             inputTokens: inputTokens, outputTokens: outputTokens)
    }
}

/// Reads model lists in the shapes gateways return: Anthropic or OpenAI
/// (`data[].id`), or Gemini (`models[].name`, "models/…").
enum ModelListParser {
    static func parse(_ data: Data) -> [AnthropicClient.Model] {
        guard let json = try? JSONValue.decode(data) else { return [] }
        let items = json["data"]?.arrayValue ?? json["models"]?.arrayValue ?? json.arrayValue ?? []
        var seen = Set<String>()
        var models: [AnthropicClient.Model] = []
        for item in items {
            var id = item["id"]?.stringValue ?? item["name"]?.stringValue ?? item.stringValue ?? ""
            if id.hasPrefix("models/") { id.removeFirst("models/".count) }
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            let name = item["display_name"]?.stringValue ?? item["displayName"]?.stringValue
            models.append(AnthropicClient.Model(id: id, display_name: name))
        }
        return models
    }
}
