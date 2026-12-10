import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// OpenCat-style chat. The assistant can drive the in-app browser and hand
/// work to Claude Code on the VPS.
struct ChatView: View {
    @EnvironmentObject private var chat: ChatEngine
    @EnvironmentObject private var browser: BrowserController
    @Binding var tab: RootView.Tab
    @State private var draft = ""
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var images: [UIImage] = []
    @State private var files: [TaskAttachment] = []
    @State private var importingFile = false
    @State private var pickingModel = false
    @State private var managingBots = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                messages
                if let prompt = chat.pendingApproval {
                    ApprovalCard(prompt: prompt, onAnswer: { chat.answer($0, secret: $1) })
                        .id(prompt.id)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }
            }
            .tabDock { composer }
            .pageStyle()
            .navigationTitle(chat.current?.displayTitle ?? "CoCode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { conversationMenu }
                ToolbarItem(placement: .topBarTrailing) {
                    // Tap starts a chat with the default bot; hold to pick another.
                    Menu {
                        ForEach(chat.bots) { bot in
                            Button("\(bot.emoji) \(bot.displayName)") { chat.newConversation(bot: bot) }
                        }
                        Divider()
                        Button { managingBots = true } label: {
                            Label(L.t("管理 Bot…", "Manage bots…"), systemImage: "slider.horizontal.3")
                        }
                    } label: {
                        Image(systemName: "square.and.pencil")
                    } primaryAction: {
                        chat.newConversation()
                    }
                    .disabled(chat.busy)
                    .accessibilityLabel(L.t("新对话", "New chat"))
                }
            }
            .sheet(isPresented: $managingBots) { BotList() }
        }
    }

    // MARK: - Messages

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if chat.currentRows.isEmpty && !chat.busy {
                        emptyState
                    }
                    ForEach(chat.currentRows) { row in
                        rowView(row).id(row.id)
                    }
                    StreamingRow(stream: chat.stream, busy: chat.busy, proxy: proxy,
                                 status: chat.compacting ? L.t("正在压缩上下文", "Compacting context") : (browser.activity ?? L.t("思考中", "Thinking")))
                    if let error = chat.error {
                        Text(error).font(Theme.text(13)).foregroundStyle(Theme.pink).fixedSize(horizontal: false, vertical: true)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            // Open on the newest message, also when switching chats.
            .defaultScrollAnchor(.bottom)
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: chat.currentID) { _, _ in
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: chat.currentRows.count) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
            .onChange(of: chat.pendingApproval?.id) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CoCode").font(Theme.display(40)).kerning(-0.8)
            Text(L.t("问我任何事，或者让我在浏览器里帮你办事。有 VPS 的话，我还能把写代码的活交给那边的 Claude Code，你关掉手机它也会继续。",
                     "Ask anything, or have me do things in the browser. With a VPS, I can hand coding work to Claude Code there; it keeps going after you close the app."))
                .font(Theme.text(15))
                .foregroundStyle(Theme.haze)
                .fixedSize(horizontal: false, vertical: true)
            if AnthropicClient() == nil {
                Text(L.t("先到“设置”里填 Anthropic API Key。", "Add your Anthropic API key in Settings first."))
                    .font(Theme.text(14, .medium))
                    .foregroundStyle(Theme.yellow)
            }
            if !chat.bots.isEmpty {
                Text(L.t("用哪个 Bot", "Bot")).font(Theme.text(12.5)).foregroundStyle(Theme.haze).padding(.top, 8)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(chat.bots) { bot in
                            Button("\(bot.emoji) \(bot.displayName)") { chat.newConversation(bot: bot) }
                                .buttonStyle(PillButtonStyle(filled: chat.current?.bot?.id == bot.id))
                        }
                        Button { managingBots = true } label: { Image(systemName: "slider.horizontal.3") }
                            .buttonStyle(PillButtonStyle())
                            .accessibilityLabel(L.t("管理 Bot", "Manage bots"))
                    }
                }
                .disabled(chat.busy)
            }
        }
        .padding(.top, 30)
    }

    @ViewBuilder
    private func rowView(_ row: ChatRow) -> some View {
        switch row {
        case let .user(_, text, images, files):
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 4) {
                    if !images.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(Array(images.enumerated()), id: \.offset) { _, data in Base64Image(data: data, maxHeight: 140) }
                        }
                    }
                    ForEach(files, id: \.self) { Label($0, systemImage: "paperclip").font(Theme.text(12.5)) }
                    if !text.isEmpty {
                        SelectableText(text, color: Theme.page)
                    }
                }
                .foregroundStyle(Theme.page)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 14).fill(Theme.ink))
            }
        case let .assistant(_, text):
            MarkdownText(text: text).equatable()
        case let .marker(_, text):
            HStack(spacing: 8) {
                Rectangle().fill(Theme.faint).frame(height: 1)
                Text(text).font(Theme.text(11.5)).foregroundStyle(Theme.haze).multilineTextAlignment(.center).layoutPriority(1)
                Rectangle().fill(Theme.faint).frame(height: 1)
            }
            .padding(.vertical, 4)
        case let .tool(_, name, summary, result, isError, image):
            ToolRow(name: name, summary: summary, result: result, isError: isError, image: image) {
                if name.hasPrefix("browser_") { tab = .browser } else if name.hasPrefix("vps_") { tab = .tasks }
            }
        }
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(spacing: 8) {
            HStack {
                Button { pickingModel = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu").font(.system(size: 11))
                        Text(chat.currentModel.isEmpty ? L.t("选择模型", "Choose model") : chat.currentModel)
                            .font(Theme.text(12.5, .medium)).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .overlay(Capsule().strokeBorder(Theme.faint, lineWidth: 1))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(chat.currentModel.isEmpty ? Theme.yellow : Theme.haze)
                if let bot = chat.current?.bot {
                    Text("\(bot.emoji) \(bot.displayName)").font(Theme.text(12.5)).foregroundStyle(Theme.haze).lineLimit(1)
                }
                Spacer()
                if chat.current?.messages.isEmpty == false {
                    let used = chat.contextTokens
                    let limit = ContextLimit.current.tokens
                    Text(L.t("上下文 ", "Context ") + "~\(used / 1000)K / \(ContextLimit.current.title)")
                        .font(Theme.text(11.5)).monospacedDigit()
                        .foregroundStyle(used > limit * 6 / 10 ? Theme.orange : Theme.haze)
                }
            }
            if !images.isEmpty || !files.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(files) { file in
                            AttachmentChip(attachment: file) { files.removeAll { $0.id == file.id } }
                        }
                        ForEach(Array(images.enumerated()), id: \.offset) { index, image in
                            Image(uiImage: image).resizable().scaledToFill().frame(width: 54, height: 54)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .opensImage(image)
                                .overlay(alignment: .topTrailing) {
                                    Button { images.remove(at: index) } label: {
                                        Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.ink, Theme.page)
                                    }
                                    .offset(x: 6, y: -6)
                                }
                        }
                    }
                    .padding(.top, 6)
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button { importingFile = true } label: {
                    Image(systemName: "paperclip").font(.system(size: 18)).frame(width: 28, height: 38)
                }
                .accessibilityLabel(L.t("附加文件", "Attach a file"))
                PhotosPicker(selection: $pickerItems, maxSelectionCount: 4, matching: .images) {
                    Image(systemName: "photo.on.rectangle").font(.system(size: 18)).frame(width: 28, height: 38)
                }
                .accessibilityLabel(L.t("添加照片", "Add photos"))
                .onChange(of: pickerItems) { _, items in
                    Task {
                        for item in items {
                            if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                                images.append(image)
                            }
                        }
                        pickerItems = []
                    }
                }
                TextField(L.t("说点什么", "Message"), text: $draft, axis: .vertical)
                    .lineLimit(1 ... 6)
                    .focused($focused)
                    .composerField()
                if chat.busy {
                    Button { chat.cancel() } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 30))
                    }
                    .accessibilityLabel(L.t("停止", "Stop"))
                } else {
                    Button {
                        chat.send(draft, images: images, files: files)
                        draft = ""
                        images = []
                        files = []
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty && files.isEmpty)
                    .accessibilityLabel(L.t("发送", "Send"))
                }
            }
        }
        .composerBox()
        .sheet(isPresented: $pickingModel) {
            // In a chat this picks the chat's own model; "Default" goes back to the one in Settings.
            ModelPicker(selected: chat.current == nil ? chat.model : chat.current?.modelOverride,
                        defaultModel: chat.current == nil || chat.model.isEmpty ? nil : chat.model) { chat.setModel($0) }
        }
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            do {
                for url in try result.get() {
                    let file = try TaskAttachment(fileURL: url)
                    if let image = UIImage(data: file.data) {
                        images.append(image)
                    } else if ChatEngine.canAttach(file) {
                        files.append(file)
                    } else {
                        chat.error = L.t("\(file.name) 发不了：对话里只能附图片、PDF 和 500 KB 以内的文本文件。",
                                         "Can't attach \(file.name): chats take images, PDFs and text files up to 500 KB.")
                    }
                }
            } catch {
                chat.error = error.localizedDescription
            }
        }
    }

    private var conversationMenu: some View {
        Menu {
            Section(L.t("对话", "Chats")) {
                ForEach(chat.conversations.prefix(30)) { conversation in
                    Button {
                        chat.currentID = conversation.id
                    } label: {
                        let title = (conversation.bot.map { "\($0.emoji) " } ?? "") + conversation.displayTitle
                        if conversation.id == chat.currentID {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }
            }
            if let id = chat.currentID {
                Button { chat.compactNow() } label: {
                    Label(L.t("压缩上下文", "Compact context"), systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .disabled(chat.busy)
                Button(role: .destructive) { chat.delete(id) } label: {
                    Label(L.t("删除这个对话", "Delete this chat"), systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "list.bullet")
        }
    }
}

/// The reply while it streams, or what the assistant is doing. It watches the stream on its
/// own, so the rest of the chat isn't redrawn for every few tokens.
private struct StreamingRow: View {
    @ObservedObject var stream: StreamingText
    let busy: Bool
    let proxy: ScrollViewProxy
    let status: String

    var body: some View {
        Group {
            if !stream.text.isEmpty {
                MarkdownText(text: stream.text)
            } else if busy {
                HStack(spacing: 8) {
                    StatusDot(busy: true)
                    Text(status).font(Theme.text(13)).foregroundStyle(Theme.haze)
                }
            }
        }
        .onChange(of: stream.text) { _, _ in proxy.scrollTo("bottom") }
    }
}

/// A collapsed tool call; tap to see the result.
struct ToolRow: View {
    let name: String
    let summary: String
    let result: String?
    let isError: Bool
    let image: String?
    var onOpen: () -> Void = {}
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.snappy) { open.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon).font(.system(size: 12)).foregroundStyle(isError ? Theme.pink : Theme.haze)
                    Text(summary).font(Theme.mono(12.5)).lineLimit(open ? nil : 1).foregroundStyle(Theme.haze)
                    Spacer(minLength: 0)
                    if result == nil { ProgressView().controlSize(.mini).tint(Theme.haze) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let image { Base64Image(data: image, maxHeight: open ? 400 : 120) }
            if open, let result, !result.isEmpty {
                SelectableText(String(result.prefix(4000)), size: 11.5, mono: true, color: isError ? Theme.pink : Theme.haze)
                Button(L.t("打开", "Open"), action: onOpen).buttonStyle(PillButtonStyle())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.faint, lineWidth: 1))
    }

    private var icon: String {
        if name == "run_shortcut" { return "square.stack.3d.up" }
        if name.hasPrefix("github_") { return "chevron.left.forwardslash.chevron.right" }
        if name.hasPrefix("browser_") { return "safari" }
        if name.hasPrefix("vps_") { return "terminal" }
        return "wrench.and.screwdriver"
    }
}

/// "May the assistant do this?" with allow and deny.
struct ApprovalCard: View {
    let prompt: ApprovalPrompt
    let onAnswer: (ApprovalDecision, String?) -> Void
    @State private var secret = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                StatusDot(color: Theme.yellow, busy: true)
                Text(L.t("需要你确认：", "Needs your OK: ") + prompt.title).font(Theme.display(15))
            }
            ScrollView {
                Text(prompt.detail).font(["vps_run_command", "vps_write_file", "vps_read_file"].contains { (prompt.alwaysKey ?? "").hasPrefix($0) } ? Theme.mono(13) : Theme.text(14)).frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
            if let warning = prompt.warning {
                Text(warning).font(Theme.text(13)).foregroundStyle(Theme.orange)
            }
            if let label = prompt.secretLabel {
                SecureField(label, text: $secret)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textContentType(.password).fieldStyle()
                Text(L.t("直接发到服务器，AI 看不到。", "Goes straight to the server; the AI never sees it."))
                    .font(Theme.text(12)).foregroundStyle(Theme.haze)
            }
            HStack {
                Button(L.t("不行", "Deny")) { onAnswer(.deny, nil) }.buttonStyle(PillButtonStyle())
                Button(prompt.secretLabel == nil ? L.t("可以", "Allow") : L.t("发送", "Send")) {
                    onAnswer(.allow, prompt.secretLabel == nil ? nil : secret)
                }
                .buttonStyle(PillButtonStyle(filled: true))
                if prompt.alwaysKey != nil {
                    Button(L.t("这个对话都允许", "Allow for this chat")) { onAnswer(.allowForChat, nil) }.buttonStyle(PillButtonStyle())
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.deep))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.yellow.opacity(0.6), lineWidth: 1))
    }
}

/// Searchable model list; a typed name can be used even if it isn't listed.
struct ModelPicker: View {
    @EnvironmentObject private var chat: ChatEngine
    @Environment(\.dismiss) private var dismiss
    /// The model shown with a checkmark; nil means the default row.
    let selected: String?
    /// When set, a first row offers going back to this default (chooses nil).
    var defaultModel: String?
    let onChoose: (String?) -> Void
    @State private var search = ""
    @State private var loading = false

    private var filtered: [AnthropicClient.Model] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return chat.models }
        return chat.models.filter { $0.id.lowercased().contains(q) || $0.name.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                let typed = search.trimmingCharacters(in: .whitespaces)
                if let defaultModel, typed.isEmpty {
                    Button { choose(nil) } label: {
                        HStack {
                            Label(L.t("跟随默认（\(defaultModel)）", "Default (\(defaultModel))"), systemImage: "arrow.uturn.backward")
                            Spacer()
                            if selected == nil { Image(systemName: "checkmark") }
                        }
                    }
                    .listRowBackground(Color.clear)
                }
                if !typed.isEmpty, !chat.models.contains(where: { $0.id == typed }) {
                    Button { choose(typed) } label: {
                        Label(L.t("使用“\(typed)”", "Use “\(typed)”"), systemImage: "keyboard")
                    }
                    .listRowBackground(Theme.wash)
                }
                ForEach(filtered) { model in
                    Button { choose(model.id) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.name).font(Theme.text(15))
                                if model.name != model.id { Text(model.id).font(Theme.mono(11.5)).foregroundStyle(Theme.haze) }
                            }
                            Spacer()
                            Text(ChatProtocol.current.resolved(for: model.id) == .anthropic ? "Claude" : "OpenAI")
                                .font(Theme.text(11)).foregroundStyle(Theme.haze)
                            if model.id == selected { Image(systemName: "checkmark") }
                        }
                    }
                    .listRowBackground(Color.clear)
                }
                if chat.models.isEmpty {
                    Text(chat.modelsError.map { L.t("拿不到模型列表：", "Couldn't fetch models: ") + $0 }
                         ?? L.t("还没有模型列表。可以直接在上面输入模型名。", "No model list yet. Type a model name above."))
                        .font(Theme.text(13)).foregroundStyle(Theme.haze)
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: L.t("搜索或输入模型名", "Search or type a model name"))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .pageStyle()
            .foregroundStyle(Theme.ink)
            .navigationTitle(L.t("模型", "Model"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L.t("关闭", "Close")) { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { loading = true; Task { await chat.loadModels(); loading = false } } label: {
                        if loading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                    }
                }
            }
            .task { if chat.models.isEmpty { await chat.loadModels() } }
        }
        .presentationDetents([.medium, .large])
    }

    private func choose(_ id: String?) {
        onChoose(id)
        dismiss()
    }
}
