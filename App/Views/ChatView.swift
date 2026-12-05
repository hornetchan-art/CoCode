import PhotosUI
import SwiftUI

/// OpenCat-style chat. The assistant can drive the in-app browser and hand
/// work to Claude Code on the VPS.
struct ChatView: View {
    @EnvironmentObject private var chat: ChatEngine
    @EnvironmentObject private var browser: BrowserController
    @Binding var tab: RootView.Tab
    @State private var draft = ""
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var images: [UIImage] = []
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                messages
                if let prompt = chat.pendingApproval {
                    ApprovalCard(prompt: prompt, onAnswer: chat.answer)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }
                composer
            }
            .pageStyle()
            .navigationTitle(chat.current?.displayTitle ?? "CoCode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { conversationMenu }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { chat.newConversation() } label: { Image(systemName: "square.and.pencil") }
                        .disabled(chat.busy)
                }
            }
        }
    }

    // MARK: - Messages

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if rows.isEmpty && chat.streamingText.isEmpty {
                        emptyState
                    }
                    ForEach(rows) { row in
                        rowView(row).id(row.id)
                    }
                    if !chat.streamingText.isEmpty {
                        MarkdownText(text: chat.streamingText).id("streaming")
                    } else if chat.busy {
                        HStack(spacing: 8) {
                            StatusDot(busy: true)
                            Text(browser.activity ?? L.t("思考中", "Thinking")).font(Theme.text(13)).foregroundStyle(Theme.haze)
                        }
                        .id("busy")
                    }
                    if let error = chat.error {
                        Text(error).font(Theme.text(13)).foregroundStyle(Theme.pink).fixedSize(horizontal: false, vertical: true)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: rows.count) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
            .onChange(of: chat.streamingText) { _, _ in proxy.scrollTo("bottom") }
            .onChange(of: chat.pendingApproval?.id) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
        }
    }

    private var rows: [ChatRow] { ChatRow.rows(for: chat.current?.messages ?? []) }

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
        }
        .padding(.top, 30)
    }

    @ViewBuilder
    private func rowView(_ row: ChatRow) -> some View {
        switch row {
        case let .user(_, text, images):
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 4) {
                    if images > 0 {
                        Label(L.t("\(images) 张图片", "\(images) image\(images == 1 ? "" : "s")"), systemImage: "photo")
                            .font(Theme.text(12)).foregroundStyle(Theme.page.opacity(0.7))
                    }
                    if !text.isEmpty {
                        Text(text).font(Theme.text(15.5)).textSelection(.enabled)
                    }
                }
                .foregroundStyle(Theme.page)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 14).fill(Theme.ink))
            }
        case let .assistant(_, text):
            MarkdownText(text: text)
        case let .tool(_, name, summary, result, isError, image):
            ToolRow(name: name, summary: summary, result: result, isError: isError, image: image) {
                if name.hasPrefix("browser_") { tab = .browser } else if name.hasPrefix("vps_") { tab = .tasks }
            }
        }
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(spacing: 8) {
            if !images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(Array(images.enumerated()), id: \.offset) { index, image in
                            Image(uiImage: image).resizable().scaledToFill().frame(width: 54, height: 54)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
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
            HStack(alignment: .bottom, spacing: 10) {
                PhotosPicker(selection: $pickerItems, maxSelectionCount: 4, matching: .images) {
                    Image(systemName: "photo.on.rectangle").font(.system(size: 18)).frame(width: 34, height: 38)
                }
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
                    .fieldStyle()
                if chat.busy {
                    Button { chat.cancel() } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 30))
                    }
                } else {
                    Button {
                        chat.send(draft, images: images)
                        draft = ""
                        images = []
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.deep.ignoresSafeArea(edges: .bottom))
    }

    private var conversationMenu: some View {
        Menu {
            if !chat.models.isEmpty {
                Picker(L.t("模型", "Model"), selection: $chat.model) {
                    ForEach(chat.models) { Text($0.name).tag($0.id) }
                }
            }
            Section(L.t("对话", "Chats")) {
                ForEach(chat.conversations.prefix(30)) { conversation in
                    Button {
                        chat.currentID = conversation.id
                    } label: {
                        if conversation.id == chat.currentID {
                            Label(conversation.displayTitle, systemImage: "checkmark")
                        } else {
                            Text(conversation.displayTitle)
                        }
                    }
                }
            }
            if let id = chat.currentID {
                Button(role: .destructive) { chat.delete(id) } label: {
                    Label(L.t("删除这个对话", "Delete this chat"), systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "list.bullet")
        }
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
                Text(String(result.prefix(4000)))
                    .font(Theme.mono(11.5))
                    .foregroundStyle(isError ? Theme.pink : Theme.haze)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L.t("打开", "Open"), action: onOpen).buttonStyle(PillButtonStyle())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.faint, lineWidth: 1))
    }

    private var icon: String {
        if name.hasPrefix("browser_") { return "safari" }
        if name.hasPrefix("vps_") { return "terminal" }
        return "wrench.and.screwdriver"
    }
}

/// "May the assistant do this?" with allow and deny.
struct ApprovalCard: View {
    let prompt: ApprovalPrompt
    let onAnswer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                StatusDot(color: Theme.yellow, busy: true)
                Text(L.t("需要你确认：", "Needs your OK: ") + prompt.title).font(Theme.display(15))
            }
            ScrollView {
                Text(prompt.detail).font(Theme.text(14)).frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
            if let warning = prompt.warning {
                Text(warning).font(Theme.text(13)).foregroundStyle(Theme.orange)
            }
            HStack {
                Button(L.t("不行", "Deny")) { onAnswer(false) }.buttonStyle(PillButtonStyle())
                Button(L.t("可以", "Allow")) { onAnswer(true) }.buttonStyle(PillButtonStyle(filled: true))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.deep))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.yellow.opacity(0.6), lineWidth: 1))
    }
}
