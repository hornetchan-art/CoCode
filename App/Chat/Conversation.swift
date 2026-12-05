import Foundation

/// A chat thread, stored in the Messages API format so it can be sent back as is.
struct Conversation: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String = ""
    var model: String?
    var messages: [JSONValue] = []
    var updated = Date()

    var displayTitle: String { title.isEmpty ? L.t("新对话", "New chat") : title }

    /// History to send: drops old screenshots to keep requests small (only the
    /// newest two images stay).
    func apiMessages(keepImages: Int = 2) -> [JSONValue] {
        var remaining = keepImages
        var result = messages
        for m in result.indices.reversed() {
            guard var content = result[m]["content"]?.arrayValue else { continue }
            for b in content.indices.reversed() where content[b]["type"]?.stringValue == "tool_result" {
                guard let inner = content[b]["content"]?.arrayValue,
                      inner.contains(where: { $0["type"]?.stringValue == "image" }) else { continue }
                if remaining > 0 {
                    remaining -= 1
                } else {
                    content[b]["content"] = .string("[older screenshot removed]")
                }
            }
            for b in content.indices.reversed() where content[b]["type"]?.stringValue == "image" {
                if remaining > 0 { remaining -= 1 } else {
                    content[b] = ["type": "text", "text": "[older image removed]"]
                }
            }
            result[m]["content"] = .array(content)
        }
        return result
    }
}

/// Rows shown for a conversation.
enum ChatRow: Identifiable, Hashable {
    case user(id: String, text: String, images: Int)
    case assistant(id: String, text: String)
    case tool(id: String, name: String, summary: String, result: String?, isError: Bool, image: String?)

    var id: String {
        switch self {
        case let .user(id, _, _), let .assistant(id, _), let .tool(id, _, _, _, _, _): return id
        }
    }

    static func rows(for messages: [JSONValue]) -> [ChatRow] {
        var rows: [ChatRow] = []
        var toolRows: [String: Int] = [:]
        for (m, message) in messages.enumerated() {
            let blocks = message["content"]?.arrayValue ?? (message["content"]?.stringValue.map { [["type": "text", "text": .string($0)]] } ?? [])
            if message["role"]?.stringValue == "user" {
                let texts = blocks.filter { $0["type"]?.stringValue == "text" }.compactMap { $0["text"]?.stringValue }
                let images = blocks.filter { $0["type"]?.stringValue == "image" }.count
                if !texts.isEmpty || images > 0 {
                    rows.append(.user(id: "u\(m)", text: texts.joined(separator: "\n"), images: images))
                }
                for block in blocks where block["type"]?.stringValue == "tool_result" {
                    guard let id = block["tool_use_id"]?.stringValue, let index = toolRows[id],
                          case let .tool(rowID, name, summary, _, _, _) = rows[index] else { continue }
                    let (text, images) = TaskTranscript.flatten(block["content"])
                    rows[index] = .tool(id: rowID, name: name, summary: summary, result: text,
                                        isError: block["is_error"] == .bool(true), image: images.last)
                }
            } else {
                for (b, block) in blocks.enumerated() {
                    switch block["type"]?.stringValue {
                    case "text":
                        let text = block["text"]?.stringValue ?? ""
                        if !text.isEmpty { rows.append(.assistant(id: "a\(m)-\(b)", text: text)) }
                    case "tool_use":
                        let id = block["id"]?.stringValue ?? "t\(m)-\(b)"
                        let name = block["name"]?.stringValue ?? "?"
                        toolRows[id] = rows.count
                        rows.append(.tool(id: id, name: name, summary: ChatRow.describe(name, block["input"] ?? .null),
                                          result: nil, isError: false, image: nil))
                    default:
                        break
                    }
                }
            }
        }
        return rows
    }

    static func describe(_ name: String, _ input: JSONValue) -> String {
        switch name {
        case "browser_open": return L.t("打开 ", "Open ") + (input["url"]?.stringValue ?? "")
        case "browser_read": return L.t("读取页面", "Read page")
        case "browser_click": return L.t("点击 #", "Click #") + String(input["index"]?.intValue ?? 0)
        case "browser_type":
            return L.t("输入 #", "Type #") + String(input["index"]?.intValue ?? 0) + ": " + (input["text"]?.stringValue ?? "")
        case "browser_scroll": return L.t("滚动 ", "Scroll ") + (input["direction"]?.stringValue ?? "")
        case "browser_back": return L.t("返回上一页", "Back")
        case "browser_screenshot": return L.t("截图", "Screenshot")
        case "vps_list_folders": return L.t("列出 VPS 目录 ", "List VPS folder ") + (input["path"]?.stringValue ?? "~")
        case "vps_start_task": return L.t("VPS 任务：", "VPS task: ") + String((input["prompt"]?.stringValue ?? "").prefix(80))
        case "vps_task_status": return L.t("查看任务 ", "Check task ") + (input["task_id"]?.stringValue ?? "")
        default: return name
        }
    }
}
