import Foundation

/// Assembles a streamed Messages API response (server-sent events) into
/// content blocks. Feed it `data:` payloads one at a time.
struct MessageStream {
    enum Update {
        case text(index: Int, delta: String)
        case blockStarted(index: Int, type: String)
        case finished
    }

    private(set) var blocks: [JSONValue] = []
    private var partialJSON: [Int: String] = [:]
    private(set) var stopReason: String?
    private(set) var inputTokens = 0
    private(set) var outputTokens = 0
    private(set) var error: String?

    /// Handles one event payload (the JSON after `data: `).
    @discardableResult
    mutating func handle(_ payload: String) -> Update? {
        guard let event = try? JSONValue.decode(Data(payload.utf8)) else { return nil }
        switch event["type"]?.stringValue {
        case "message_start":
            // Cached and newly cached input count too: they're part of what the model read.
            let usage = event["message"]?["usage"]
            inputTokens = (usage?["input_tokens"]?.intValue ?? 0) + (usage?["cache_read_input_tokens"]?.intValue ?? 0)
                + (usage?["cache_creation_input_tokens"]?.intValue ?? 0)
        case "content_block_start":
            guard let index = event["index"]?.intValue, var block = event["content_block"] else { return nil }
            while blocks.count <= index { blocks.append(.null) }
            if block["type"]?.stringValue == "tool_use" {
                block["input"] = .object([:])
                partialJSON[index] = ""
            }
            blocks[index] = block
            return .blockStarted(index: index, type: block["type"]?.stringValue ?? "")
        case "content_block_delta":
            guard let index = event["index"]?.intValue, index < blocks.count, let delta = event["delta"] else { return nil }
            switch delta["type"]?.stringValue {
            case "text_delta":
                let text = delta["text"]?.stringValue ?? ""
                blocks[index]["text"] = .string((blocks[index]["text"]?.stringValue ?? "") + text)
                return .text(index: index, delta: text)
            case "input_json_delta":
                partialJSON[index, default: ""] += delta["partial_json"]?.stringValue ?? ""
            case "thinking_delta":
                blocks[index]["thinking"] = .string((blocks[index]["thinking"]?.stringValue ?? "") + (delta["thinking"]?.stringValue ?? ""))
            case "signature_delta":
                blocks[index]["signature"] = .string((blocks[index]["signature"]?.stringValue ?? "") + (delta["signature"]?.stringValue ?? ""))
            default:
                break
            }
        case "content_block_stop":
            guard let index = event["index"]?.intValue, let json = partialJSON.removeValue(forKey: index) else { return nil }
            let input = json.isEmpty ? JSONValue.object([:]) : ((try? JSONValue.decode(Data(json.utf8))) ?? .object([:]))
            blocks[index]["input"] = input
        case "message_delta":
            stopReason = event["delta"]?["stop_reason"]?.stringValue ?? stopReason
            outputTokens = event["usage"]?["output_tokens"]?.intValue ?? outputTokens
        case "message_stop":
            return .finished
        case "error":
            error = event["error"]?["message"]?.stringValue ?? "API error"
            return .finished
        default:
            break
        }
        return nil
    }

    /// Blocks suitable to send back as the assistant turn.
    var content: [JSONValue] { blocks.filter { $0 != .null } }

    var toolUses: [JSONValue] { content.filter { $0["type"]?.stringValue == "tool_use" } }
}

/// Splits a byte stream of server-sent events into `data:` payloads.
struct SSEParser {
    private var buffer = ""

    /// Returns complete event payloads found in `chunk`.
    mutating func feed(_ chunk: String) -> [String] {
        buffer += chunk
        var payloads: [String] = []
        while let range = buffer.range(of: "\n\n") ?? buffer.range(of: "\r\n\r\n") {
            let event = buffer[..<range.lowerBound]
            buffer = String(buffer[range.upperBound...])
            let data = event.split(whereSeparator: \.isNewline)
                .filter { $0.hasPrefix("data:") }
                .map { $0.dropFirst(5).drop(while: { $0 == " " }) }
                .joined(separator: "\n")
            if !data.isEmpty { payloads.append(String(data)) }
        }
        return payloads
    }
}
