import SwiftUI

/// The bot list: reorder, delete, add, restore the built-in presets.
struct BotList: View {
    @EnvironmentObject private var chat: ChatEngine
    @Environment(\.dismiss) private var dismiss
    @State private var editing: Bot?
    @State private var sharing: SharedText?

    var body: some View {
        NavigationStack {
            List {
                ForEach(chat.bots) { bot in
                    Button { editing = bot } label: {
                        HStack(spacing: 12) {
                            Text(bot.emoji).font(.system(size: 22)).frame(width: 30)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bot.displayName).font(Theme.text(15, .medium))
                                Text(summary(bot)).font(Theme.text(12)).foregroundStyle(Theme.haze).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(Theme.haze)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .contextMenu {
                        Button { sharing = SharedText(text: bot.shareLink) } label: {
                            Label(L.t("分享链接", "Share link"), systemImage: "link")
                        }
                        Button {
                            var copy = bot
                            copy.id = UUID()
                            copy.name += L.t(" 副本", " copy")
                            chat.bots.append(copy)
                        } label: {
                            Label(L.t("复制一份", "Duplicate"), systemImage: "plus.square.on.square")
                        }
                    }
                }
                .onDelete { chat.bots.remove(atOffsets: $0) }
                .onMove { chat.bots.move(fromOffsets: $0, toOffset: $1) }

                Section {
                    Button(L.t("恢复内置 Bot", "Restore built-in bots")) { chat.restorePresets() }
                        .disabled(Bot.presets.allSatisfy { preset in chat.bots.contains { $0.id == preset.id } })
                        .listRowBackground(Color.clear)
                } footer: {
                    Text(L.t("新对话会复制 Bot 的设置，之后改或删 Bot 不影响已经开始的对话。向左滑删除，点“编辑”排序，长按可以分享链接或复制一份。别人点你分享的链接，会先看到完整设置再决定要不要添加。",
                             "A new chat copies the bot's settings, so editing or deleting a bot doesn't change chats already started. Swipe left to delete, tap Edit to reorder, touch and hold to share a link or duplicate. Someone opening your link sees the full settings before adding it."))
                        .font(Theme.text(12)).foregroundStyle(Theme.haze)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .pageStyle()
            .foregroundStyle(Theme.ink)
            .navigationTitle("Bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L.t("关闭", "Close")) { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { editing = Bot(name: "", emoji: "🤖") } label: { Image(systemName: "plus") }
                        .accessibilityLabel(L.t("新建 Bot", "New bot"))
                }
                // Reordering is in edit mode, so it doesn't fight the touch-and-hold menu.
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            .sheet(item: $sharing) { shared in ActivityView(items: [shared.text]) }
            .sheet(item: $editing) { bot in
                BotForm(bot: bot) { saved in
                    if let index = chat.bots.firstIndex(where: { $0.id == saved.id }) {
                        chat.bots[index] = saved
                    } else {
                        chat.bots.append(saved)
                    }
                }
            }
        }
    }

    private func summary(_ bot: Bot) -> String {
        var parts = [bot.model ?? L.t("默认模型", "Default model")]
        if let t = bot.temperature { parts.append(L.t("温度 ", "temp ") + String(format: "%.1f", t)) }
        let tools = bot.tools
        if tools == .off {
            parts.append(L.t("无工具", "no tools"))
        } else if tools != .all {
            parts.append(L.t("部分工具", "some tools"))
        }
        return parts.joined(separator: " · ")
    }
}

/// Edits a copy of a bot; Save hands it back.
struct BotForm: View {
    @EnvironmentObject private var chat: ChatEngine
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Bot
    @State private var pickingModel = false
    /// Replaces the bot's name as the title (for a bot shared from a link).
    let title: String?
    let onSave: (Bot) -> Void

    init(bot: Bot, title: String? = nil, onSave: @escaping (Bot) -> Void) {
        _draft = State(initialValue: bot)
        self.title = title
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    section(L.t("名字", "Name")) {
                        HStack(spacing: 10) {
                            TextField("🤖", text: emoji).multilineTextAlignment(.center).frame(width: 56).fieldStyle()
                            TextField(L.t("比如：英语老师", "e.g. English tutor"), text: $draft.name).fieldStyle()
                        }
                    }

                    section(L.t("提示词", "Instructions")) {
                        TextEditor(text: $draft.systemPrompt)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 140)
                            .fieldStyle()
                        Text(L.t("加在 CoCode 自己的说明后面。安全规则（比如不替你输入密码）始终有效。",
                                 "Added after CoCode's own instructions. Its safety rules (like never typing passwords for you) always apply."))
                            .font(Theme.text(12)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                    }

                    section(L.t("模型", "Model")) {
                        HStack {
                            TextField(L.t("留空就用设置里的模型", "Empty uses the model in Settings"), text: model)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().font(Theme.mono(14)).fieldStyle()
                            Button { pickingModel = true } label: { Image(systemName: "list.bullet") }
                                .buttonStyle(PillButtonStyle())
                                .accessibilityLabel(L.t("从列表选", "Pick from list"))
                        }
                    }

                    section(L.t("温度", "Temperature")) {
                        Toggle(L.t("自己设定", "Set it myself"), isOn: customTemperature).font(Theme.text(14.5)).tint(Theme.ink)
                        if let t = draft.temperature {
                            HStack {
                                Slider(value: temperature, in: 0 ... 1, step: 0.1).tint(Theme.ink)
                                Text(String(format: "%.1f", t)).font(Theme.mono(13)).frame(width: 34)
                            }
                            Text(L.t("低一些更稳定，高一些更有变化。", "Lower is steadier, higher varies more."))
                                .font(Theme.text(12)).foregroundStyle(Theme.haze)
                        }
                    }

                    section(L.t("工具", "Tools")) {
                        Toggle(L.t("浏览器", "Browser"), isOn: $draft.tools.browser)
                        Toggle(L.t("快捷指令", "Shortcuts"), isOn: $draft.tools.shortcuts)
                        Toggle("VPS", isOn: $draft.tools.vps)
                        Toggle("GitHub", isOn: $draft.tools.github)
                        Text(L.t("没设置好的（没有服务器、没连 GitHub）开了也用不了。",
                                 "Ones that aren't set up (no server, GitHub not connected) stay unavailable either way."))
                            .font(Theme.text(12)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(Theme.text(14.5))
                    .tint(Theme.ink)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .pageStyle()
            .foregroundStyle(Theme.ink)
            .navigationTitle(title ?? (draft.name.isEmpty ? L.t("新 Bot", "New bot") : draft.name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L.t("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L.t("保存", "Save")) {
                        var bot = draft
                        bot.name = bot.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if bot.emoji.isEmpty { bot.emoji = "🤖" }
                        onSave(bot)
                        dismiss()
                    }
                    .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .sheet(isPresented: $pickingModel) {
                ModelPicker(selected: draft.model, defaultModel: chat.model.isEmpty ? nil : chat.model) { draft.model = $0 }
            }
        }
    }

    /// One character: the last one typed replaces the previous.
    private var emoji: Binding<String> {
        Binding(get: { draft.emoji }, set: { draft.emoji = $0.last.map(String.init) ?? "" })
    }

    private var model: Binding<String> {
        Binding(get: { draft.model ?? "" }, set: {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.model = trimmed.isEmpty ? nil : trimmed
        })
    }

    private var customTemperature: Binding<Bool> {
        Binding(get: { draft.temperature != nil }, set: { draft.temperature = $0 ? (draft.temperature ?? 0.7) : nil })
    }

    private var temperature: Binding<Double> {
        Binding(get: { draft.temperature ?? 0.7 }, set: { draft.temperature = $0 })
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(Theme.display(17))
            content()
        }
    }
}
