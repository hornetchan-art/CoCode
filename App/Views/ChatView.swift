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
    @State private var listingChats = false
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var sharing: SharedText?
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
            .sheet(isPresented: $listingChats) { ConversationList() }
            .sheet(item: $sharing) { shared in ActivityView(items: [shared.text]) }
            .alert(L.t("重命名对话", "Rename chat"), isPresented: $renaming) {
                TextField(L.t("标题", "Title"), text: $newTitle)
                Button(L.t("保存", "Save")) { if let id = chat.currentID { chat.rename(id, to: newTitle) } }
                Button(L.t("取消", "Cancel"), role: .cancel) {}
            }
            // A light tap when a reply is done, a warning when something needs the user's OK.
            .sensoryFeedback(.success, trigger: chat.busy) { old, new in old && !new && chat.error == nil }
            .sensoryFeedback(.warning, trigger: chat.pendingApproval?.id) { _, new in new != nil }
            .sensoryFeedback(.error, trigger: chat.error) { _, new in new != nil }
        }
    }

    // MARK: - Messages

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if chat.currentRows.isEmpty {
                        emptyState
                    }
                    ForEach(chat.currentRows) { row in
                        rowView(row).id(row.id)
                    }
                    if chat.canRedo, !chat.currentRows.isEmpty {
                        redoBar
                    }
                    // Compaction from the menu has no respondingID; it's for the chat that was open.
                    if chat.respondingID == nil || chat.respondingID == chat.currentID {
                        StreamingRow(stream: chat.stream, busy: chat.busy, proxy: proxy,
                                     status: chat.compacting ? L.t("正在压缩上下文", "Compacting context") : (browser.activity ?? L.t("思考中", "Thinking")))
                    }
                    if let error = chat.error {
                        Text(error).font(Theme.text(13)).foregroundStyle(Theme.pink).fixedSize(horizontal: false, vertical: true)
                        if chat.stoppedEarly, !chat.busy {
                            Button(L.t("继续", "Continue")) { chat.send(L.t("继续", "Continue")) }
                                .buttonStyle(PillButtonStyle())
                        }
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

    /// Under the last reply: copy it, ask again, or edit the last message and resend.
    private var redoBar: some View {
        HStack(spacing: 18) {
            // Only when the reply is the last row; after a failed request it would be an older one.
            if case let .assistant(_, text)? = chat.currentRows.last {
                Button { UIPasteboard.general.string = text } label: {
                    Label(L.t("复制", "Copy"), systemImage: "doc.on.doc")
                }
            }
            Button { chat.regenerate() } label: {
                Label(L.t("重新回答", "Regenerate"), systemImage: "arrow.clockwise")
            }
            Button {
                guard let back = chat.takeBackLastMessage() else { return }
                draft = back.text
                images = back.images
                files = back.files
                focused = true
            } label: {
                Label(L.t("编辑上一条", "Edit last message"), systemImage: "pencil")
            }
        }
        .labelStyle(.titleAndIcon)
        .font(Theme.text(12.5))
        .foregroundStyle(Theme.haze)
        .buttonStyle(.plain)
        .padding(.top, -4)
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
            Section(L.t("最近的对话", "Recent chats")) {
                ForEach(chat.conversations.prefix(8)) { conversation in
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
            Button { listingChats = true } label: {
                Label(L.t("所有对话、搜索和备份…", "All chats, search and backup…"), systemImage: "magnifyingglass")
            }
            if let id = chat.currentID, let current = chat.current {
                Section {
                    if let usage = current.usageText {
                        Text(usage)
                    }
                    Button { newTitle = current.title; renaming = true } label: {
                        Label(L.t("重命名", "Rename"), systemImage: "pencil")
                    }
                    Button { sharing = SharedText(text: current.markdown()) } label: {
                        Label(L.t("导出为 Markdown", "Export as Markdown"), systemImage: "square.and.arrow.up")
                    }
                    .disabled(current.messages.isEmpty)
                }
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
        if !stream.text.isEmpty {
            MarkdownText(text: stream.text)
                .onAppear { proxy.scrollTo("bottom") }
                .onChange(of: stream.text) { _, _ in proxy.scrollTo("bottom") }
        } else if busy {
            HStack(spacing: 8) {
                StatusDot(busy: true)
                Text(status).font(Theme.text(13)).foregroundStyle(Theme.haze)
            }
        }
    }
}
