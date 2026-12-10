import Foundation
import UIKit

/// Conversations with Claude through the Messages API, with tools for the
/// in-app browser and the VPS. One reply can take several tool rounds.
@MainActor
final class ChatEngine: ObservableObject {
    @Published private(set) var conversations: [Conversation] = []
    @Published var currentID: UUID? {
        didSet {
            // "Continue" belongs to the chat that stopped.
            if oldValue != currentID { stoppedEarly = false }
            refreshCurrent()
        }
    }
    /// The reply as it streams in. Kept out of this object's own @Published values, so a
    /// token only redraws the row that shows it, not every screen that watches the engine.
    let stream = StreamingText()
    /// Rows for the current chat, rebuilt when its messages change rather than on every redraw.
    @Published private(set) var currentRows: [ChatRow] = []
    @Published private(set) var busy = false
    /// The chat a reply is being written for. The user can open other chats meanwhile;
    /// the streamed text and status show only in this one.
    @Published private(set) var respondingID: UUID?
    @Published private(set) var compacting = false
    /// Estimated tokens the current chat sends, refreshed when it changes.
    @Published private(set) var contextTokens = 0
    @Published var error: String?
    /// The last reply stopped before it was done (cut off, or too many steps); "Continue" picks it up.
    @Published private(set) var stoppedEarly = false
    /// A step waiting for the user's OK.
    @Published private(set) var pendingApproval: ApprovalPrompt?
    @Published private(set) var models: [AnthropicClient.Model] = []
    /// Why the model list couldn't be fetched (shown in Settings, not in the chat).
    @Published private(set) var modelsError: String?
    /// The default model, set in Settings. A chat can pick its own (`Conversation.modelOverride`).
    @Published var model: String {
        didSet { UserDefaults.standard.set(model, forKey: "chatModel") }
    }
    /// A bot from a share link, waiting for the user to look at it and add it.
    @Published var incomingBot: Bot?
    /// Chat presets, in the order shown. Saved whenever they change.
    @Published var bots: [Bot] {
        didSet { Persistence.save(bots, to: "bots.json") }
    }

    let browser: BrowserController
    let tasks: TaskCenter
    private var approvalContinuation: CheckedContinuation<String?, Never>?
    private var pendingAlwaysKey: String?
    private var pendingApprovalChat: UUID?
    /// Steps the user allowed for the rest of a chat, by conversation.
    private var allowedForChat: [UUID: Set<String>] = [:]
    private var running: Task<Void, Never>?
    static let maxRounds = 30

    init(browser: BrowserController, tasks: TaskCenter) {
        self.browser = browser
        self.tasks = tasks
        model = UserDefaults.standard.string(forKey: "chatModel") ?? ""
        bots = Persistence.load([Bot].self, from: "bots.json") ?? Bot.presets
        conversations = ConversationStore().load().sorted { $0.updated > $1.updated }
        currentID = conversations.first?.id
        refreshCurrent()
    }

    var current: Conversation? { conversations.first { $0.id == currentID } }

    /// The model the current chat uses.
    var currentModel: String { current?.modelOverride ?? model }

    /// The bot a new chat gets when none is picked: the built-in default, if it's still there.
    var defaultBot: Bot? { bots.first { $0.id == Bot.defaultID } }

    /// Starts a chat with `bot` (or the default bot). An empty current chat is reused.
    func newConversation(bot: Bot? = nil) {
        let bot = bot ?? defaultBot
        if let current, current.messages.isEmpty {
            mutate(current.id) { apply(bot, to: &$0) }
            return
        }
        var conversation = Conversation()
        conversation.model = model.isEmpty ? nil : model
        apply(bot, to: &conversation)
        conversations.insert(conversation, at: 0)
        currentID = conversation.id
    }

    private func apply(_ bot: Bot?, to conversation: inout Conversation) {
        conversation.bot = bot
        conversation.modelOverride = bot?.model
    }

    /// Picks a model for the current chat, or the default when there's no chat yet.
    /// Nil goes back to the default model.
    func setModel(_ id: String?) {
        guard let current else {
            if let id { model = id }
            return
        }
        // The first model picked also becomes the default (when the model list couldn't load,
        // there is none yet), so new chats don't start without one.
        if let id, model.isEmpty { model = id }
        // Picking the default itself means following it, also when it changes later.
        mutate(current.id) { $0.modelOverride = id == model ? nil : id }
    }

    /// Handles cocode://bot links; returns false for other links.
    func open(_ url: URL) -> Bool {
        guard url.host == "bot" else { return false }
        incomingBot = Bot.from(link: url)
        if incomingBot == nil { error = L.t("这个 Bot 链接打不开，可能不完整。", "This bot link couldn't be read; it may be incomplete.") }
        return true
    }

    /// Puts back built-in presets the user deleted, keeping their own bots and edits.
    func restorePresets() {
        let missing = Bot.presets.filter { preset in !bots.contains { $0.id == preset.id } }
        bots.append(contentsOf: missing)
    }

    func delete(_ id: UUID) {
        conversations.removeAll { $0.id == id }
        if currentID == id { currentID = conversations.first?.id }
        dirty.remove(id)
        removed.insert(id)
        save()
    }

    /// Renames a chat without moving it to the top of the list.
    func rename(_ id: UUID, to title: String) {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[index].title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        save(changed: id)
    }

    // MARK: - Redoing the last turn

    /// Whether the current chat has a message of the user's to answer again or edit.
    var canRedo: Bool { !busy && current?.lastUserTurn != nil }

    /// Drops the reply to the last user message (tool steps included) and asks again.
    func regenerate() {
        guard !busy, let id = currentID, let index = current?.lastUserTurn else { return }
        mutate(id) { conversation in
            conversation.messages.removeSubrange((index + 1)...)
            Self.dropStaleSummary(&conversation)
        }
        error = nil
        busy = true
        running = Task { await respond(in: id) }
    }

    /// Takes the last user message and its reply out of the chat and returns what it held,
    /// so the composer can edit and send it again.
    func takeBackLastMessage() -> (text: String, images: [UIImage], files: [TaskAttachment])? {
        guard !busy, let id = currentID, let conversation = current, let index = conversation.lastUserTurn else { return nil }
        let content = conversation.messages[index]["content"]
        let blocks = content?.arrayValue ?? (content?.stringValue.map { [["type": "text", "text": .string($0)]] } ?? [])
        var texts: [String] = []
        var images: [UIImage] = []
        var files: [TaskAttachment] = []
        for block in blocks {
            switch block["type"]?.stringValue {
            case "text":
                let text = block["text"]?.stringValue ?? ""
                if let file = Self.textFile(from: text) { files.append(file) } else if !text.isEmpty { texts.append(text) }
            case "image":
                if let data = block["source"]?["data"]?.stringValue.flatMap({ Data(base64Encoded: $0) }), let image = UIImage(data: data) {
                    images.append(image)
                }
            case "document":
                if let data = block["source"]?["data"]?.stringValue.flatMap({ Data(base64Encoded: $0) }) {
                    // The name decides how it's sent again (isPDF), so it must end in .pdf.
                    var name = block["title"]?.stringValue ?? "document.pdf"
                    if !name.lowercased().hasSuffix(".pdf") { name += ".pdf" }
                    files.append(TaskAttachment(name: name, data: data))
                }
            default:
                break
            }
        }
        mutate(id) { conversation in
            conversation.messages.removeSubrange(index...)
            Self.dropStaleSummary(&conversation)
        }
        error = nil
        stoppedEarly = false
        return (texts.joined(separator: "\n"), images, files)
    }

    /// A summary of messages that were removed no longer applies.
    private static func dropStaleSummary(_ conversation: inout Conversation) {
        if conversation.summaryUpTo > conversation.messages.count {
            conversation.summary = nil
            conversation.summaryUpTo = 0
        }
    }

    /// A text file inlined by `fileBlock`, back as an attachment.
    private static func textFile(from text: String) -> TaskAttachment? {
        guard text.hasPrefix(ChatRow.fileTagPrefix), text.hasSuffix("\n</file>") else { return nil }
        let afterPrefix = text.dropFirst(ChatRow.fileTagPrefix.count)
        guard let close = afterPrefix.range(of: "\">\n") else { return nil }
        let name = String(afterPrefix[..<close.lowerBound])
        let body = afterPrefix[close.upperBound...].dropLast("\n</file>".count)
        return TaskAttachment(name: name, data: Data(body.utf8))
    }

    // MARK: - Backup

    /// Every chat and bot, for saving as a file and restoring on another phone.
    struct Backup: Codable {
        var app = "CoCode"
        var version = 1
        var exported = Date()
        var conversations: [Conversation]
        var bots: [Bot]
    }

    func backup() -> Backup {
        flush()
        return Backup(conversations: conversations, bots: bots)
    }

    /// Adds chats and bots from a backup. Ones already here (same id) are kept as they are.
    /// Returns how many chats and bots were added.
    func restore(_ data: Data) throws -> (chats: Int, bots: Int) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let backup = try? decoder.decode(Backup.self, from: data), backup.app == "CoCode" else {
            throw AnthropicError.api(L.t("这不是 CoCode 的备份文件。", "This isn't a CoCode backup file."))
        }
        let haveChats = Set(conversations.map(\.id))
        let newChats = backup.conversations.filter { !haveChats.contains($0.id) }
        let haveBots = Set(bots.map(\.id))
        let newBots = backup.bots.filter { !haveBots.contains($0.id) }
        conversations = (conversations + newChats).sorted { $0.updated > $1.updated }
        bots += newBots
        dirty.formUnion(newChats.map(\.id))
        save()
        return (newChats.count, newBots.count)
    }

    func loadModels() async {
        guard let client = AnthropicClient() else { return }
        do {
            models = try await client.models()
            modelsError = nil
            // Keep a model the user typed in, even if the list doesn't include it.
            if model.isEmpty {
                // Prefer a Sonnet-class model for everyday chat; fall back to the newest.
                model = models.first { $0.id.contains("sonnet") }?.id ?? models.first?.id ?? model
            }
        } catch {
            // Some proxies don't serve /v1/models. Chat still works with a typed model name.
            models = []
            modelsError = error.localizedDescription
        }
    }

    // MARK: - Sending

    func send(_ text: String, images: [UIImage] = [], files: [TaskAttachment] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !trimmed.isEmpty || !images.isEmpty || !files.isEmpty else { return }
        if current == nil { newConversation() }
        guard let id = currentID else { return }

        var content: [JSONValue] = images.compactMap { image in
            guard let data = Self.jpeg(image) else { return nil }
            return ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": .string(data.base64EncodedString())]]
        }
        content += files.map(Self.fileBlock)
        if !trimmed.isEmpty { content.append(["type": "text", "text": .string(trimmed)]) }
        mutate(id) { conversation in
            conversation.messages.append(["role": "user", "content": .array(content)])
            if conversation.title.isEmpty { conversation.title = String((trimmed.isEmpty ? files.first?.name ?? "" : trimmed).prefix(40)) }
        }
        // Busy right away, so a second tap can't start another loop while models load.
        busy = true
        running = Task { await respond(in: id) }
    }

    /// Summarizes the older part of the current chat now.
    func compactNow() {
        guard !busy, let id = currentID else { return }
        busy = true
        running = Task {
            defer { busy = false; save() }
            guard let client = AnthropicClient() else { error = AnthropicError.noKey.localizedDescription; return }
            let done = await compact(id, client: client, force: true)
            if !done { error = L.t("现在还没有可以压缩的内容（至少要有两轮对话）。", "Nothing to compact yet (needs at least two exchanges).") }
        }
    }

    /// Replaces older messages with a summary when the history nears the
    /// context limit (or when forced). Returns true if it summarized.
    @discardableResult
    private func compact(_ id: UUID, client: AnthropicClient, force: Bool) async -> Bool {
        guard let conversation = conversations.first(where: { $0.id == id }) else { return false }
        let limit = ContextLimit.current.tokens
        if !force, conversation.estimatedTokens() < limit * 6 / 10 { return false }
        guard let cut = conversation.compactionCut() else { return false }
        compacting = true
        defer { compacting = false }
        var prompt = """
        Summarize this conversation between a user and an assistant (which has browser and VPS tools) so it can \
        continue without the original messages. Keep: what the user wants, decisions and preferences, facts and \
        numbers found, URLs and page states, VPS task ids and folders, what was done, and what is still open. \
        Write it in the conversation's language. Be complete but compact; no preamble.
        """
        if let previous = conversation.summary { prompt += "\n\nSummary of the part before this:\n\(previous)" }
        prompt += "\n\nConversation:\n" + conversation.transcript(from: conversation.summaryUpTo, to: cut)
        do {
            let turn = try await client.stream(model: conversation.modelOverride ?? model, system: "You write faithful, compact conversation summaries.",
                                               messages: [["role": "user", "content": .string(prompt)]], tools: [],
                                               maxTokens: 4000) { _ in }
            let text = turn.content.compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return false }
            mutate(id) {
                $0.summary = text
                $0.summaryUpTo = cut
                $0.inputTokens += turn.inputTokens
                $0.outputTokens += turn.outputTokens
            }
            return true
        } catch {
            // Not fatal: the turn still goes out, just longer.
            self.error = L.t("压缩上下文失败：", "Couldn't compact the context: ") + error.localizedDescription
            return false
        }
    }

    func cancel() {
        running?.cancel()
        answer(false)
    }

    func answer(_ allow: Bool) {
        answer(allow ? .allow : .deny)
    }

    func answer(_ decision: ApprovalDecision) {
        answer(decision, secret: nil)
    }

    /// For a secret prompt, `secret` is what the user typed (allow) or nil (deny).
    func answer(_ decision: ApprovalDecision, secret: String?) {
        // Remembered for the chat that asked, even if the user switched chats meanwhile.
        if decision == .allowForChat, let key = pendingAlwaysKey, let id = pendingApprovalChat {
            allowedForChat[id, default: []].insert(key)
        }
        pendingApproval = nil
        pendingAlwaysKey = nil
        pendingApprovalChat = nil
        approvalContinuation?.resume(returning: decision == .deny ? nil : (secret ?? ""))
        approvalContinuation = nil
    }

    private func ask(_ prompt: ApprovalPrompt, in id: UUID) async -> Bool {
        if Task.isCancelled { return false }
        if prompt.secretLabel == nil, let key = prompt.alwaysKey, allowedForChat[id]?.contains(key) == true { return true }
        return await prompted(prompt, in: id) != nil
    }

    /// What the user typed for a secret prompt, or nil if they declined.
    private func askSecret(_ prompt: ApprovalPrompt, in id: UUID) async -> String? {
        if Task.isCancelled { return nil }
        var prompt = prompt
        prompt.alwaysKey = nil
        if prompt.secretLabel == nil { prompt.secretLabel = L.t("密码", "Password") }
        return await prompted(prompt, in: id)
    }

    private func prompted(_ prompt: ApprovalPrompt, in id: UUID) async -> String? {
        await withCheckedContinuation { continuation in
            // Only one prompt shows at a time; a prompt it replaces counts as declined.
            approvalContinuation?.resume(returning: nil)
            pendingApprovalChat = id
            pendingAlwaysKey = prompt.alwaysKey
            approvalContinuation = continuation
            pendingApproval = prompt
        }
    }

    private func respond(in id: UUID) async {
        busy = true
        respondingID = id
        defer {
            busy = false
            respondingID = nil
            stream.clear()
            save()
        }
        guard let client = AnthropicClient() else {
            error = AnthropicError.noKey.localizedDescription
            return
        }
        let override = conversations.first { $0.id == id }?.modelOverride
        if override == nil, model.isEmpty { await loadModels() }
        guard let activeModel = override ?? (model.isEmpty ? nil : model) else {
            error = L.t("没拿到模型列表（\(modelsError ?? "")）。请到“设置”里手动填一个模型名。",
                        "Couldn't get the model list (\(modelsError ?? "")). Type a model name in Settings.")
            return
        }
        error = nil
        stoppedEarly = false
        // Settings fixed when the chat started; chats from before bots behave as they did.
        let bot = conversations.first { $0.id == id }?.bot
        let allowed = bot?.tools ?? .all
        let hasVPS = allowed.vps && tasks.currentServer != nil
        let hasGitHub = allowed.github && GitHubClient() != nil
        let shortcutList = ShortcutBridge.shared.shortcuts
        let current = tasks.currentServer
        let serverList = ([current].compactMap { $0 } + tasks.servers.filter { $0.id != current?.id })
            .map { $0.name.isEmpty ? "\($0.user)@\($0.host)" : "\($0.name) (\($0.user)@\($0.host))" }
        let tools = (allowed.browser ? ToolDefinitions.browser : []) + (allowed.shortcuts ? ToolDefinitions.shortcuts : [])
            + (hasVPS ? ToolDefinitions.vps : []) + (hasGitHub ? ToolDefinitions.github : [])
        let toolNames = Set(tools.compactMap { $0["name"]?.stringValue })
        let runner = ChatTools(browser: browser, tasks: tasks, ask: { [weak self] in await self?.ask($0, in: id) ?? false },
                               askSecret: { [weak self] in await self?.askSecret($0, in: id) })

        for _ in 0 ..< Self.maxRounds {
            await compact(id, client: client, force: false)
            guard let conversation = conversations.first(where: { $0.id == id }) else { return }
            stream.clear()
            let reply: AssistantTurn
            do {
                reply = try await client.stream(model: activeModel,
                                                system: ToolDefinitions.systemPrompt(hasVPS: hasVPS, model: activeModel, shortcuts: shortcutList, hasGitHub: hasGitHub,
                                                                                 hasBrowser: allowed.browser, hasShortcuts: allowed.shortcuts,
                                                                                 botPrompt: bot?.systemPrompt,
                                                                                 vpsUser: tasks.currentServer?.user,
                                                                                 phoneKey: tasks.currentServer.map { _ in SSHKeys.publicKeyLine },
                                                                                 servers: serverList),
                                                messages: conversation.apiMessages(), tools: tools,
                                                temperature: bot?.temperature) { [weak self] delta in
                    self?.stream.append(delta)
                }
            } catch is CancellationError {
                return
            } catch let urlError as URLError where urlError.code == .cancelled {
                return
            } catch {
                self.error = error.localizedDescription
                return
            }
            let content = reply.content
            mutate(id) { conversation in
                if !content.isEmpty { conversation.messages.append(["role": "assistant", "content": .array(content)]) }
                conversation.inputTokens += reply.inputTokens
                conversation.outputTokens += reply.outputTokens
            }
            stream.clear()
            guard !reply.toolUses.isEmpty else { return }
            guard reply.stopReason == "tool_use" else {
                // Cut off mid-call (max_tokens, or the stream ended early). The tool_use still
                // needs a tool_result, or every later request in this chat fails.
                let results: [JSONValue] = reply.toolUses.map { use -> JSONValue in
                    ["type": "tool_result", "tool_use_id": .string(use["id"]?.stringValue ?? ""),
                     "content": "Not run: the reply was cut off before this call was complete.", "is_error": true]
                }
                mutate(id) { $0.messages.append(["role": "user", "content": .array(results)]) }
                stoppedEarly = true
                error = L.t("回复被截断了，最后一步没有执行。说“继续”可以接着做。",
                            "The reply was cut off, so its last step didn't run. Say “continue” to go on.")
                return
            }

            var results: [JSONValue] = []
            for use in reply.toolUses {
                let toolID = use["id"]?.stringValue ?? ""
                if Task.isCancelled {
                    results.append(["type": "tool_result", "tool_use_id": .string(toolID), "content": "Cancelled by the user.", "is_error": true])
                    continue
                }
                let name = use["name"]?.stringValue ?? ""
                // A bot with tools turned off must not reach them, even if the model asks by name.
                guard toolNames.contains(name) else {
                    results.append(["type": "tool_result", "tool_use_id": .string(toolID),
                                    "content": .string("Tool \(name) isn't available in this chat."), "is_error": true])
                    continue
                }
                let (output, isError) = await runner.run(name: name, input: use["input"] ?? .null)
                results.append(["type": "tool_result", "tool_use_id": .string(toolID), "content": output, "is_error": .bool(isError)])
            }
            // Every tool_use must get a tool_result, or the next request fails.
            mutate(id) { $0.messages.append(["role": "user", "content": .array(results)]) }
            if Task.isCancelled { return }
        }
        stoppedEarly = true
        error = L.t("这一轮操作太多，先停在这里。说“继续”可以接着做。", "Stopped after many steps. Say “continue” to keep going.")
    }

    // MARK: - Helpers

    private func mutate(_ id: UUID, _ change: (inout Conversation) -> Void) {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        change(&conversations[index])
        conversations[index].updated = Date()
        save(changed: id)
    }

    /// Refreshes what the screen shows now and writes the changed chats at most 0.4 s after
    /// the first change, so the several changes of one tool round become one write.
    private func save(changed id: UUID? = nil) {
        if let id { dirty.insert(id) }
        refreshCurrent()
        guard writing == nil else { return }
        writing = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, !Task.isCancelled else { return }
            self.writeSoon()
        }
    }

    private var writing: Task<Void, Never>?
    /// Chats changed or deleted since the last write. Each chat is its own file
    /// (ConversationStore), so only these are written.
    private var dirty: Set<UUID> = []
    private var removed: Set<UUID> = []
    /// One queue, so writes land in order. Encoding chats (images included) and writing
    /// them run here instead of on the main thread.
    private static let writer = DispatchQueue(label: "CoCode.conversations", qos: .utility)

    private func writeSoon() {
        writing = nil
        let (changed, gone) = takePending()
        guard !changed.isEmpty || !gone.isEmpty else { return }
        Self.writer.async { [weak self] in
            let ok = Self.write(changed, removing: gone)
            if !ok { Task { @MainActor in self?.reportWriteFailure(changed) } }
        }
    }

    /// The chats stay in memory and are tried again with the next change.
    private func reportWriteFailure(_ chats: [Conversation]) {
        dirty.formUnion(chats.map(\.id))
        error = L.t("对话没能保存到手机上，可能是存储空间满了。腾出空间后，下一次改动会再保存。",
                    "Couldn't save chats on this phone; storage may be full. They'll be saved again with the next change once there's room.")
    }

    private func takePending() -> ([Conversation], Set<UUID>) {
        let changed = conversations.filter { dirty.contains($0.id) }
        // A chat deleted and then restored from a backup before the write is kept.
        let gone = removed.subtracting(changed.map(\.id))
        dirty = []
        removed = []
        return (changed, gone)
    }

    /// False if a chat couldn't be written.
    @discardableResult
    private nonisolated static func write(_ changed: [Conversation], removing gone: Set<UUID>) -> Bool {
        let store = ConversationStore()
        var ok = true
        for conversation in changed where !store.write(conversation) { ok = false }
        for id in gone { store.remove(id) }
        return ok
    }

    /// Writes pending changes before the app is suspended; waits until they're on disk,
    /// including a write that was already queued.
    func flush() {
        writing?.cancel()
        writing = nil
        let (changed, gone) = takePending()
        Self.writer.sync { Self.write(changed, removing: gone) }
    }

    private func refreshCurrent() {
        let conversation = current
        currentRows = conversation.map(ChatRow.rows(for:)) ?? []
        contextTokens = conversation?.estimatedTokens() ?? 0
    }

    /// Whether a picked file can go into a chat: a PDF, or text (UTF-8).
    static func canAttach(_ file: TaskAttachment) -> Bool {
        file.isPDF || (file.data.count <= maxTextFileBytes && String(data: file.data, encoding: .utf8) != nil)
    }

    /// 500 KB of text is roughly 170K tokens, about a whole context.
    static let maxTextFileBytes = 500 * 1024

    /// A PDF becomes a document block; text is inlined, wrapped in a <file> tag that
    /// `ChatRow` shows as the file's name.
    private static func fileBlock(_ file: TaskAttachment) -> JSONValue {
        if file.isPDF {
            return ["type": "document", "title": .string(file.name),
                    "source": ["type": "base64", "media_type": "application/pdf", "data": .string(file.data.base64EncodedString())]]
        }
        let text = String(decoding: file.data, as: UTF8.self)
        return ["type": "text", "text": .string("\(ChatRow.fileTagPrefix)\(file.name)\">\n\(text)\n</file>")]
    }

    /// Downscaled to 1568 px on the long side, the size Claude reads images at.
    private static func jpeg(_ image: UIImage) -> Data? {
        TaskAttachment.downscaled(image).jpegData(compressionQuality: 0.75)
    }
}

/// Streamed reply text. Deltas are gathered and published about every 50 ms, so a fast
/// stream re-renders its Markdown 20 times a second at most instead of once per token.
@MainActor
final class StreamingText: ObservableObject {
    @Published private(set) var text = ""
    private var pending = ""
    private var flushing: Task<Void, Never>?

    func append(_ delta: String) {
        pending += delta
        guard flushing == nil else { return }
        flushing = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard let self, !Task.isCancelled else { return }
            self.text += self.pending
            self.pending = ""
            self.flushing = nil
        }
    }

    func clear() {
        flushing?.cancel()
        flushing = nil
        pending = ""
        if !text.isEmpty { text = "" }
    }
}
