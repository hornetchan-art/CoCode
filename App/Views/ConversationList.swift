import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Every chat, searchable by its text. Swipe or hold a chat to rename, export or delete it.
/// The menu backs up all chats and bots to a file, or restores them from one.
struct ConversationList: View {
    @EnvironmentObject private var chat: ChatEngine
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var renaming: Conversation?
    @State private var newTitle = ""
    @State private var sharing: SharedText?
    @State private var exporting: BackupDocument?
    @State private var importing = false
    @State private var notice: String?

    private var shown: [Conversation] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? chat.conversations : chat.conversations.filter { $0.matches(query) }
    }

    var body: some View {
        NavigationStack {
            List {
                if let notice {
                    Text(notice).font(Theme.text(13)).foregroundStyle(Theme.haze).listRowBackground(Color.clear)
                }
                ForEach(shown) { conversation in
                    Button {
                        chat.currentID = conversation.id
                        dismiss()
                    } label: {
                        row(conversation)
                    }
                    .buttonStyle(.plain)
                    .disabled(chat.busy && conversation.id != chat.currentID)
                    .listRowBackground(conversation.id == chat.currentID ? Theme.wash : Color.clear)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { chat.delete(conversation.id) } label: {
                            Label(L.t("删除", "Delete"), systemImage: "trash")
                        }
                        Button { startRenaming(conversation) } label: {
                            Label(L.t("重命名", "Rename"), systemImage: "pencil")
                        }
                        .tint(Theme.deep)
                    }
                    .contextMenu {
                        Button { startRenaming(conversation) } label: {
                            Label(L.t("重命名", "Rename"), systemImage: "pencil")
                        }
                        Button { sharing = SharedText(text: conversation.markdown()) } label: {
                            Label(L.t("导出为 Markdown", "Export as Markdown"), systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) { chat.delete(conversation.id) } label: {
                            Label(L.t("删除", "Delete"), systemImage: "trash")
                        }
                    }
                }
                if shown.isEmpty {
                    Text(search.isEmpty ? L.t("还没有对话。", "No chats yet.") : L.t("没有找到。", "Nothing found."))
                        .font(Theme.text(14)).foregroundStyle(Theme.haze).listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: L.t("搜索对话内容", "Search chats"))
            .pageStyle()
            .foregroundStyle(Theme.ink)
            .navigationTitle(L.t("所有对话", "All chats"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L.t("关闭", "Close")) { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { exporting = BackupDocument(backup: chat.backup()) } label: {
                            Label(L.t("备份所有对话和 Bot…", "Back up all chats and bots…"), systemImage: "externaldrive")
                        }
                        Button { importing = true } label: {
                            Label(L.t("从备份恢复…", "Restore from a backup…"), systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel(L.t("备份", "Backup"))
                }
            }
            .alert(L.t("重命名对话", "Rename chat"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField(L.t("标题", "Title"), text: $newTitle)
                Button(L.t("保存", "Save")) {
                    if let renaming { chat.rename(renaming.id, to: newTitle) }
                    renaming = nil
                }
                Button(L.t("取消", "Cancel"), role: .cancel) { renaming = nil }
            }
            .sheet(item: $sharing) { shared in ActivityView(items: [shared.text]) }
            .fileExporter(isPresented: Binding(get: { exporting != nil }, set: { if !$0 { exporting = nil } }),
                          document: exporting, contentType: .json, defaultFilename: BackupDocument.filename) { result in
                switch result {
                case .success: notice = L.t("备份已保存。在另一台手机上用“从备份恢复”导入。", "Backup saved. Use Restore from a backup on another phone.")
                case let .failure(error): notice = error.localizedDescription
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let added = try chat.restore(try Data(contentsOf: url))
                    notice = L.t("恢复了 \(added.chats) 个对话、\(added.bots) 个 Bot。已有的不会被覆盖。",
                                 "Restored \(added.chats) chats and \(added.bots) bots. Ones already here were left as they are.")
                } catch {
                    notice = error.localizedDescription
                }
            }
        }
    }

    private func startRenaming(_ conversation: Conversation) {
        newTitle = conversation.title
        renaming = conversation
    }

    private func row(_ conversation: Conversation) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(conversation.bot?.emoji ?? "💬").font(.system(size: 20)).frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(conversation.displayTitle).font(Theme.text(15, .medium)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(conversation.updated, format: .dateTime.month().day()).font(Theme.text(11.5)).foregroundStyle(Theme.haze)
                }
                let preview = conversation.preview
                if !preview.isEmpty {
                    Text(preview).font(Theme.text(12.5)).foregroundStyle(Theme.haze).lineLimit(2)
                }
                if let usage = conversation.usageText {
                    Text(usage).font(Theme.text(11)).foregroundStyle(Theme.haze).monospacedDigit()
                }
            }
        }
        .contentShape(Rectangle())
    }
}

/// Text handed to the share sheet.
struct SharedText: Identifiable {
    let id = UUID()
    let text: String
}

/// The system share sheet.
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context _: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_: UIActivityViewController, context _: Context) {}
}

/// All chats and bots as one JSON file, for the Files app.
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    static var filename: String {
        "CoCode-" + Date().formatted(.iso8601.year().month().day())
    }

    let data: Data

    init(backup: ChatEngine.Backup) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        data = (try? encoder.encode(backup)) ?? Data()
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration _: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
