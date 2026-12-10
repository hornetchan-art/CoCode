import SwiftUI
import UIKit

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
