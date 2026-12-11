import Foundation

/// A chat thread, stored in the Messages API format so it can be sent back as is.
struct Conversation: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String = ""
    var model: String?
    var messages: [JSONValue] = []
    var updated = Date()
    /// Summary that stands in for messages[0..<summaryUpTo] when talking to the model.
    var summary: String?
    var summaryUpTo = 0
    /// The bot this chat started with, copied so later edits to the bot don't change it.
    var bot: Bot?
    /// The model picked for this chat; nil uses the one in Settings. `model` above is
    /// an older field that was written but never used, so it's left alone.
    var modelOverride: String?
    /// Tokens the endpoint reported for this chat, summed over every request.
    var inputTokens = 0
    var outputTokens = 0

    init() {}

    /// Every field is optional on decode, so chats saved by older versions still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model)
        messages = try c.decodeIfPresent([JSONValue].self, forKey: .messages) ?? []
        updated = try c.decodeIfPresent(Date.self, forKey: .updated) ?? Date()
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        summaryUpTo = try c.decodeIfPresent(Int.self, forKey: .summaryUpTo) ?? 0
        // A bot that can't be read only drops the bot, not the whole chat list.
        bot = (try? c.decodeIfPresent(Bot.self, forKey: .bot)) ?? nil
        modelOverride = try c.decodeIfPresent(String.self, forKey: .modelOverride)
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0
    }

    /// "Used 340K in · 12K out", or nil before any reply reported usage.
    var usageText: String? {
        guard inputTokens + outputTokens > 0 else { return nil }
        return L.t("已用 输入 \(Self.short(inputTokens)) · 输出 \(Self.short(outputTokens)) tokens",
                   "Used \(Self.short(inputTokens)) in · \(Self.short(outputTokens)) out tokens")
    }

    /// 950, 12K, 1.2M.
    static func short(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1000 { return "\(count / 1000)K" }
        return "\(count)"
    }

    /// Index of the last message the user typed (not a tool result).
    var lastUserTurn: Int? {
        messages.indices.last { index in
            guard messages[index]["role"]?.stringValue == "user" else { return false }
            return !(messages[index]["content"]?.arrayValue ?? []).contains { $0["type"]?.stringValue == "tool_result" }
        }
    }

    /// Whether any text in the chat (title included) contains `query`, ignoring case.
    func matches(_ query: String) -> Bool {
        if title.localizedCaseInsensitiveContains(query) { return true }
        for message in messages {
            if let text = message["content"]?.stringValue, text.localizedCaseInsensitiveContains(query) { return true }
            for block in message["content"]?.arrayValue ?? [] where block["type"]?.stringValue == "text" {
                if block["text"]?.stringValue?.localizedCaseInsensitiveContains(query) == true { return true }
            }
        }
        return false
    }

    /// The newest text in the chat, for a one-line preview.
    var preview: String {
        for message in messages.reversed() {
            if let text = message["content"]?.stringValue, !text.isEmpty { return text }
            if let text = (message["content"]?.arrayValue ?? []).reversed()
                .compactMap({ $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil })
                .first(where: { !$0.isEmpty && !$0.hasPrefix(ChatRow.fileTagPrefix) }) { return text }
        }
        return ""
    }

    /// The chat as Markdown, for sharing: what was said, with tool steps as one line each.
    func markdown() -> String {
        var parts = ["# \(displayTitle)"]
        if let bot { parts.append("_\(bot.emoji) \(bot.displayName)_") }
        for row in ChatRow.rows(for: messages) {
            switch row {
            case let .user(_, text, images, files):
                var lines = ["**" + L.t("我", "Me") + "**"]
                if !images.isEmpty { lines.append(L.t("[\(images.count) 张图片]", "[\(images.count) image(s)]")) }
                lines += files.map { "📎 " + $0 }
                if !text.isEmpty { lines.append(text) }
                parts.append(lines.joined(separator: "\n\n"))
            case let .assistant(_, text):
                parts.append(text)
            case let .tool(_, _, summary, _, isError, _):
                parts.append("> " + (isError ? "⚠️ " : "🔧 ") + summary.replacingOccurrences(of: "\n", with: " "))
            case .marker:
                break
            }
        }
        return parts.joined(separator: "\n\n")
    }

    var displayTitle: String { title.isEmpty ? L.t("新对话", "New chat") : title }

    /// History to send. Three things keep it small:
    /// 1. Messages covered by `summary` are replaced by it.
    /// 2. Long tool results older than the newest `keepToolResults` are cut short.
    /// 3. Only the newest `keepImages` images stay.
    /// The full history stays in `messages` for display.
    func apiMessages(keepImages: Int = 2, keepToolResults: Int = 4, trimTo: Int = 400) -> [JSONValue] {
        var result = Self.pairingToolResults(Array(messages[min(summaryUpTo, messages.count)...]))
        var remainingImages = keepImages
        var remainingResults = keepToolResults
        for m in result.indices.reversed() {
            guard var content = result[m]["content"]?.arrayValue else { continue }
            for b in content.indices.reversed() {
                switch content[b]["type"]?.stringValue {
                case "tool_result":
                    let inner = content[b]["content"]
                    if inner?.arrayValue?.contains(where: { $0["type"]?.stringValue == "image" }) == true {
                        if remainingImages > 0 {
                            remainingImages -= 1
                        } else {
                            content[b]["content"] = .string("[older screenshot removed]")
                        }
                    }
                    if remainingResults > 0 {
                        remainingResults -= 1
                    } else if let text = content[b]["content"]?.stringValue, text.count > trimTo + 100 {
                        content[b]["content"] = .string(String(text.prefix(trimTo)) + "\n…[older result trimmed, \(text.count) characters]")
                    }
                case "image":
                    if remainingImages > 0 { remainingImages -= 1 } else {
                        content[b] = ["type": "text", "text": "[older image removed]"]
                    }
                default:
                    break
                }
            }
            result[m]["content"] = .array(content)
        }
        if let summary, !result.isEmpty {
            // Merged into the first kept user message, so roles still alternate.
            var content = result[0]["content"]?.arrayValue ?? []
            content.insert(["type": "text", "text": .string("[Summary of the earlier conversation]\n\(summary)\n[End of summary]")], at: 0)
            result[0]["content"] = .array(content)
        }
        return result
    }

    /// Every tool_use needs a tool_result in the next message, or the API rejects the
    /// whole history. A chat saved mid-tool (the app was closed, or the reply was cut
    /// off) lacks some; this adds stand-ins so the chat keeps working.
    static func pairingToolResults(_ messages: [JSONValue]) -> [JSONValue] {
        var result: [JSONValue] = []
        var index = 0
        while index < messages.count {
            let message = messages[index]
            result.append(message)
            index += 1
            guard message["role"]?.stringValue == "assistant",
                  let blocks = message["content"]?.arrayValue else { continue }
            let ids = blocks.filter { $0["type"]?.stringValue == "tool_use" }.compactMap { $0["id"]?.stringValue }
            guard !ids.isEmpty else { continue }
            let next = index < messages.count && messages[index]["role"]?.stringValue == "user" ? messages[index] : nil
            var nextContent = next?["content"]?.arrayValue
                ?? (next?["content"]?.stringValue).map { [["type": "text", "text": .string($0)]] } ?? []
            let answered = Set(nextContent.filter { $0["type"]?.stringValue == "tool_result" }
                .compactMap { $0["tool_use_id"]?.stringValue })
            let missing: [JSONValue] = ids.filter { !answered.contains($0) }.map { id -> JSONValue in
                ["type": "tool_result", "tool_use_id": .string(id), "is_error": true,
                 "content": "Not run: the app was closed or the step was interrupted."]
            }
            guard !missing.isEmpty else { continue }
            if var next {
                // Tool results go first in the user message.
                nextContent.insert(contentsOf: missing, at: 0)
                next["content"] = .array(nextContent)
                result.append(next)
                index += 1
            } else {
                result.append(["role": "user", "content": .array(missing)])
            }
        }
        return result
    }

    /// Rough token count of what `apiMessages()` sends: UTF-8 bytes / 3 (about
    /// right for Chinese, generous for English), plus ~1600 per image.
    func estimatedTokens() -> Int {
        let messages = apiMessages()
        var bytes = 0
        var images = 0
        for message in messages {
            for block in message["content"]?.arrayValue ?? [] {
                if block["type"]?.stringValue == "image" { images += 1; continue }
                // A PDF page is ~1500-3000 tokens; base64 bytes / 3 would count it many times over.
                if block["type"]?.stringValue == "document" {
                    bytes += (block["source"]?["data"]?.stringValue?.count ?? 0) / 20
                    continue
                }
                if let inner = block["content"]?.arrayValue {
                    images += inner.filter { $0["type"]?.stringValue == "image" }.count
                }
                if let data = try? block.encoded() { bytes += data.count }
            }
        }
        return bytes / 3 + images * 1600
    }

    /// Where a summary can end: the start of the second-to-last real user turn,
    /// so the latest exchange stays verbatim and tool calls keep their results.
    func compactionCut() -> Int? {
        let starts = messages.indices.filter { index in
            guard messages[index]["role"]?.stringValue == "user" else { return false }
            let blocks = messages[index]["content"]?.arrayValue ?? []
            return !blocks.contains { $0["type"]?.stringValue == "tool_result" }
        }
        guard starts.count >= 2 else { return nil }
        let cut = starts[starts.count - 2]
        return cut > summaryUpTo ? cut : nil
    }

    /// Plain-text transcript of messages[from..<to], for the summarizer.
    func transcript(from: Int, to: Int, maxResult: Int = 600) -> String {
        var lines: [String] = []
        for message in messages[from ..< to] {
            let role = message["role"]?.stringValue == "assistant" ? "Assistant" : "User"
            for block in message["content"]?.arrayValue ?? [] {
                switch block["type"]?.stringValue {
                case "text": lines.append("\(role): \(block["text"]?.stringValue ?? "")")
                case "image": lines.append("\(role): [image]")
                case "document": lines.append("\(role): [PDF \(block["title"]?.stringValue ?? "")]")
                case "tool_use":
                    let input = (try? (block["input"] ?? .null).encoded()).map { String(decoding: $0, as: UTF8.self) } ?? ""
                    lines.append("Assistant called \(block["name"]?.stringValue ?? "?")(\(input.prefix(300)))")
                case "tool_result":
                    let (text, images) = TaskTranscript.flatten(block["content"])
                    lines.append("Tool result: \(text.prefix(maxResult))\(text.count > maxResult ? "…" : "")\(images.isEmpty ? "" : " [screenshot]")")
                default: break
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// Rows shown for a conversation.
enum ChatRow: Identifiable, Hashable {
    /// `images` are the base64 JPEGs still in the conversation.
    /// `files` are the names of attached PDFs and text files.
    case user(id: String, text: String, images: [String], files: [String])
    case assistant(id: String, text: String)
    case tool(id: String, name: String, summary: String, result: String?, isError: Bool, image: String?)
    /// "Earlier messages were summarized" divider.
    case marker(id: String, text: String)

    var id: String {
        switch self {
        case let .user(id, _, _, _), let .assistant(id, _), let .tool(id, _, _, _, _, _), let .marker(id, _): return id
        }
    }

    /// Rows for a conversation, with a divider where the summary ends.
    static func rows(for conversation: Conversation) -> [ChatRow] {
        let all = rows(for: conversation.messages)
        guard conversation.summary != nil, conversation.summaryUpTo > 0 else { return all }
        let marker = ChatRow.marker(id: "summary-\(conversation.summaryUpTo)",
                                    text: L.t("以上 \(conversation.summaryUpTo) 条消息已压缩成摘要，模型现在看到的是摘要", "The \(conversation.summaryUpTo) messages above were summarized; the model now sees the summary"))
        // Rows from messages before the cut have ids u<m>/a<m>-… with m < summaryUpTo.
        let index = all.firstIndex { row in
            switch row {
            case let .user(id, _, _, _): return Int(id.dropFirst()) ?? 0 >= conversation.summaryUpTo
            case let .assistant(id, _): return Int(id.dropFirst().split(separator: "-").first ?? "") ?? 0 >= conversation.summaryUpTo
            default: return false
            }
        } ?? all.count
        var rows = all
        rows.insert(marker, at: index)
        return rows
    }

    /// How an attached text file starts in the message: `<file name="notes.md">`.
    static let fileTagPrefix = "<file name=\""

    static func rows(for messages: [JSONValue]) -> [ChatRow] {
        var rows: [ChatRow] = []
        var toolRows: [String: Int] = [:]
        for (m, message) in messages.enumerated() {
            let blocks = message["content"]?.arrayValue ?? (message["content"]?.stringValue.map { [["type": "text", "text": .string($0)]] } ?? [])
            if message["role"]?.stringValue == "user" {
                let allTexts = blocks.filter { $0["type"]?.stringValue == "text" }.compactMap { $0["text"]?.stringValue }
                let texts = allTexts.filter { !$0.hasPrefix(fileTagPrefix) }
                let images = blocks.filter { $0["type"]?.stringValue == "image" }.compactMap { $0["source"]?["data"]?.stringValue }
                let files = blocks.filter { $0["type"]?.stringValue == "document" }.map { $0["title"]?.stringValue ?? "PDF" }
                    + allTexts.filter { $0.hasPrefix(fileTagPrefix) }.map { text in
                        String(text.dropFirst(fileTagPrefix.count).prefix { $0 != "\"" })
                    }
                if !texts.isEmpty || !images.isEmpty || !files.isEmpty {
                    rows.append(.user(id: "u\(m)", text: texts.joined(separator: "\n"), images: images, files: files))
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
        case "vps_run_command":
            return (input["background"] == .bool(true) ? L.t("后台 ", "Background ") : "") + "$ " + (input["command"]?.stringValue ?? "")
        case "vps_job_output": return L.t("查看后台命令 ", "Check job ") + (input["job_id"]?.stringValue ?? "")
        case "vps_read_file": return L.t("读取 ", "Read ") + (input["path"]?.stringValue ?? "")
        case "vps_write_file": return L.t("写入 ", "Write ") + (input["path"]?.stringValue ?? "")
        case "vps_edit_file": return L.t("修改 ", "Edit ") + (input["path"]?.stringValue ?? "")
        case "run_shortcut": return L.t("快捷指令：", "Shortcut: ") + (input["name"]?.stringValue ?? "")
        case "github_list_repos": return L.t("GitHub 仓库列表", "GitHub repositories")
        case "github_list_dir", "github_read_file":
            return "GitHub \(input["repo"]?.stringValue ?? "")/\(input["path"]?.stringValue ?? "")"
        case "github_write_file": return L.t("提交 ", "Commit ") + (input["path"]?.stringValue ?? "") + " → " + (input["branch"]?.stringValue ?? "")
        case "github_create_branch": return L.t("新建分支 ", "Branch ") + (input["branch"]?.stringValue ?? "")
        case "github_create_pull_request": return "PR: " + (input["title"]?.stringValue ?? "")
        case "vps_list_folders": return L.t("列出 VPS 目录 ", "List VPS folder ") + (input["path"]?.stringValue ?? "~")
        case "vps_start_task": return L.t("VPS 任务：", "VPS task: ") + String((input["prompt"]?.stringValue ?? "").prefix(80))
        case "vps_task_status": return L.t("查看任务 ", "Check task ") + (input["task_id"]?.stringValue ?? "")
        default: return name
        }
    }
}
