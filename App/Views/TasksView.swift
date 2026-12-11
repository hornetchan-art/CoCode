import PhotosUI
import SwiftUI

/// Claude Code tasks on the current VPS.
struct TasksView: View {
    @EnvironmentObject private var tasks: TaskCenter
    @State private var showingNew = false
    /// Days picked in the clean-up menu, waiting for confirmation.
    @State private var pruneDays: Int?
    @State private var pruneNotice: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    if tasks.currentServer == nil {
                        Card {
                            Text(L.t("还没有服务器。到“设置 → 服务器”添加你的 VPS。", "No server yet. Add your VPS in Settings → Servers."))
                                .font(Theme.text(14.5)).foregroundStyle(Theme.haze)
                        }
                    } else if tasks.tasks.isEmpty && !tasks.refreshing {
                        Text(L.t("还没有任务。点“新任务”让 Claude Code 在服务器上干活，你关掉 App 它也会继续。",
                                 "No tasks yet. Tap New task to put Claude Code to work on the server; it keeps going after you close the app."))
                            .font(Theme.text(14.5)).foregroundStyle(Theme.haze)
                    }
                    if let error = tasks.lastError {
                        Text(error).font(Theme.text(13)).foregroundStyle(Theme.pink).fixedSize(horizontal: false, vertical: true)
                    }
                    if let pruneNotice {
                        Text(pruneNotice).font(Theme.text(13)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(tasks.tasks) { task in
                        NavigationLink(value: task.id) { TaskRow(task: task) }.buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, 28)
            }
            .refreshable { await tasks.refresh() }
            .pageStyle()
            .navigationDestination(for: String.self) { id in TaskDetailView(id: id, center: tasks) }
            .sheet(isPresented: $showingNew) { NewTaskSheet() }
            .confirmationDialog(L.t("删除 \(pruneDays ?? 0) 天前结束的任务记录？正在运行的不受影响，代码改动也不会撤销。",
                                    "Delete the records of tasks that ended over \(pruneDays ?? 0) days ago? Running tasks stay, and code changes aren't undone."),
                                isPresented: Binding(get: { pruneDays != nil }, set: { if !$0 { pruneDays = nil } }),
                                titleVisibility: .visible) {
                Button(L.t("删除", "Delete"), role: .destructive) {
                    guard let days = pruneDays else { return }
                    Task {
                        do {
                            let result = try await tasks.prune(days: days)
                            let mb = String(format: "%.1f", Double(result.freed) / 1_048_576)
                            pruneNotice = L.t("删了 \(result.deleted) 个任务，腾出 \(mb) MB。", "Deleted \(result.deleted) tasks, freed \(mb) MB.")
                        } catch {
                            pruneNotice = error.localizedDescription
                        }
                    }
                }
            }
            .task { await tasks.refresh() }
            .tabDock()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(L.t("任务", "Tasks")).font(Theme.display(34)).kerning(-0.6)
                Spacer()
                Menu {
                    Section(L.t("清理结束的旧任务", "Clean up ended tasks")) {
                        ForEach([7, 30, 90], id: \.self) { days in
                            Button(L.t("\(days) 天前的", "Older than \(days) days")) { pruneDays = days }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 20)).foregroundStyle(Theme.haze)
                }
                .disabled(tasks.currentServer == nil || tasks.tasks.isEmpty)
                .accessibilityLabel(L.t("更多", "More"))
                Button(L.t("新任务", "New task")) { showingNew = true }
                    .buttonStyle(PillButtonStyle(filled: true))
                    .disabled(tasks.currentServer == nil)
            }
            if tasks.servers.count > 1 {
                Picker(L.t("服务器", "Server"), selection: $tasks.currentServerID) {
                    ForEach(tasks.servers) { Text($0.label).tag(Optional($0.id)) }
                }
                .pickerStyle(.menu)
            } else if let server = tasks.currentServer {
                HStack(spacing: 6) {
                    StatusDot(color: tasks.lastError == nil ? Theme.ink : Theme.pink, busy: tasks.refreshing)
                    Text(server.label).font(Theme.text(13)).foregroundStyle(Theme.haze)
                }
            }
        }
        .padding(.top, 12)
    }
}

struct TaskRow: View {
    let task: TaskSummary

    var body: some View {
        Card {
            HStack(alignment: .firstTextBaseline) {
                Text(task.title ?? task.id).font(Theme.display(16)).lineLimit(2)
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    StatusDot(color: color, busy: task.isActive)
                    Text(task.statusText).font(Theme.text(12.5))
                }
                .foregroundStyle(task.status == "waiting" ? Theme.yellow : Theme.haze)
            }
            HStack(spacing: 6) {
                Text(task.cwd ?? "")
                if let mode = task.mode.flatMap(TaskMode.init(rawValue:)) { Text("· " + mode.title) }
                if let browser = task.browser.flatMap(TaskBrowser.init(rawValue:)), browser != .none { Text("· " + browser.title) }
                if let cost = task.costUsd, cost > 0 { Text(String(format: "· $%.2f", cost)) }
            }
            .font(Theme.text(12.5))
            .foregroundStyle(Theme.haze)
            .lineLimit(1)
            if let date = task.updatedDate {
                Group {
                    if task.isActive {
                        // Live counter only while it runs.
                        (Text(L.t("已运行 ", "Running for ")) + Text(date, style: .relative))
                    } else {
                        Text(Self.finished(date))
                    }
                }
                .font(Theme.text(12)).foregroundStyle(Theme.haze)
            }
        }
    }

    /// "11:18" today, otherwise "12月5日 11:18".
    static func finished(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        let when = Calendar.current.isDateInToday(date) ? time : date.formatted(.dateTime.month().day()) + " " + time
        return L.t("结束于 ", "Ended ") + when
    }

    private var color: Color {
        switch task.status {
        case "waiting": return Theme.yellow
        case "failed": return Theme.pink
        case "done": return Theme.ink
        default: return Theme.haze
        }
    }
}

/// Start a Claude Code task: folder, what to do, how much it may do alone.
struct NewTaskSheet: View {
    @EnvironmentObject private var tasks: TaskCenter
    @EnvironmentObject private var chat: ChatEngine
    @Environment(\.dismiss) private var dismiss
    @State private var folder = "~"
    @State private var model = ""
    @State private var prompt = ""
    @State private var mode: TaskMode = .ask
    @State private var browser: TaskBrowser = .none
    @State private var effort: TaskEffort = .standard
    @State private var attachments: [TaskAttachment] = []
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var importingFile = false
    @State private var starting = false
    @State private var error: String?
    @State private var listing: FolderListing?
    @State private var repos: [GitHubClient.Repo]?
    @State private var repoFilter = ""
    @State private var cloning: String?
    @State private var notice: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    section(L.t("在哪个目录", "Folder")) {
                        TextField("~/project", text: $folder)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .font(Theme.mono(14)).fieldStyle()
                        let recent = tasks.currentServer?.usableFolders ?? []
                        if !recent.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack { ForEach(recent, id: \.self) { f in Button(f) { folder = f }.buttonStyle(PillButtonStyle(filled: f == folder)) } }
                            }
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            folderBrowser
                            if repos == nil { githubButton }
                        }
                        repoPicker
                        if let notice { Text(notice).font(Theme.text(12.5)).foregroundStyle(Theme.haze) }
                    }
                    section(L.t("要做什么", "What to do")) {
                        TextField(L.t("比如：修好登录页的报错，跑一遍测试，提交到新分支并推送", "e.g. Fix the login page error, run the tests, commit to a new branch and push"),
                                  text: $prompt, axis: .vertical)
                            .lineLimit(4 ... 12).fieldStyle()
                        HStack {
                            PhotosPicker(selection: $pickerItems, maxSelectionCount: 4, matching: .images) {
                                Label(L.t("图片", "Photos"), systemImage: "photo.on.rectangle")
                            }
                            .buttonStyle(PillButtonStyle())
                            Button { importingFile = true } label: { Label(L.t("文件", "File"), systemImage: "paperclip") }
                                .buttonStyle(PillButtonStyle())
                        }
                        ForEach(attachments) { attachment in
                            HStack {
                                if let image = attachment.thumbnail {
                                    Image(uiImage: image).resizable().scaledToFill().frame(width: 44, height: 44)
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                        .opensImage(image)
                                    Text(attachment.name).font(Theme.text(13)).lineLimit(1)
                                } else {
                                    Label(attachment.name, systemImage: "doc").font(Theme.text(13)).lineLimit(1)
                                }
                                Spacer()
                                Button { attachments.removeAll { $0.id == attachment.id } } label: { Image(systemName: "xmark.circle") }
                            }
                        }
                    }
                    section(L.t("权限", "Permissions")) {
                        ModePicker(mode: mode) { mode = $0 }
                        Text(mode.hint).font(Theme.text(12.5)).foregroundStyle(mode == .auto ? Theme.orange : Theme.haze)
                    }
                    section(L.t("模型", "Model")) {
                        let choices = ClaudeCodeModels.choices(chat.models.map(\.id))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                Button(L.t("服务器默认", "Server default")) { model = "" }.buttonStyle(PillButtonStyle(filled: model.isEmpty))
                                ForEach(choices, id: \.self) { m in Button(m) { model = m }.buttonStyle(PillButtonStyle(filled: model == m)) }
                            }
                        }
                        Text(L.t("“服务器默认”是一键设置时配的模型。", "Server default is the model set up by Set up."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze)
                    }
                    section(L.t("思考强度", "Effort")) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack { ForEach(TaskEffort.allCases) { e in Button(e.title) { effort = e }.buttonStyle(PillButtonStyle(filled: effort == e)) } }
                        }
                    }
                    section(L.t("浏览器", "Browser")) {
                        HStack { ForEach(TaskBrowser.allCases) { b in Button(b.title) { browser = b }.buttonStyle(PillButtonStyle(filled: browser == b)) } }
                        if browser == .mac {
                            Text(L.t("需要 Mac 上开着桥接脚本，见“设置 → 用我的 Mac 浏览器”。", "Needs the bridge running on your Mac; see Settings → Use my Mac's browser."))
                                .font(Theme.text(12.5)).foregroundStyle(Theme.haze)
                        }
                    }
                    if let error { Text(error).font(Theme.text(13)).foregroundStyle(Theme.pink) }
                }
                .padding(20)
            }
            .pageStyle()
            .navigationTitle(L.t("新任务", "New task"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L.t("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(starting ? L.t("启动中", "Starting") : L.t("开始", "Start")) { Task { await start() } }
                        .disabled(starting || (prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty))
                }
            }
            .onAppear { folder = tasks.currentServer?.usableFolders.first ?? "~" }
            .onChange(of: pickerItems) { _, items in
                Task {
                    for item in items {
                        if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data),
                           let attachment = TaskAttachment(image: image) {
                            attachments.append(attachment)
                        }
                    }
                    pickerItems = []
                }
            }
            .fileImporter(isPresented: $importingFile, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                do {
                    for url in try result.get() { attachments.append(try TaskAttachment(fileURL: url)) }
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    @ViewBuilder
    private var folderBrowser: some View {
        if let listing {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Button { Task { await browse(listing.parent) } } label: { Image(systemName: "arrow.up") }
                    Text(listing.path + (listing.git ? "  (git)" : "")).font(Theme.mono(12)).foregroundStyle(Theme.haze).lineLimit(1)
                }
                ForEach(listing.dirs.prefix(40), id: \.self) { dir in
                    Button {
                        let path = (listing.path as NSString).appendingPathComponent(dir)
                        folder = path
                        Task { await browse(path) }
                    } label: {
                        Label(dir, systemImage: "folder").font(Theme.text(14)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.wash))
        } else {
            Button(L.t("浏览服务器上的目录", "Browse folders on the server")) { Task { await browse(folder) } }
                .buttonStyle(PillButtonStyle())
        }
    }

    private var githubButton: some View {
        Button { Task { await loadRepos() } } label: { Label(L.t("从 GitHub 选仓库", "From GitHub"), systemImage: "arrow.down.circle") }
            .buttonStyle(PillButtonStyle())
    }

    @ViewBuilder
    private var repoPicker: some View {
        if let repos {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    TextField(L.t("筛选仓库", "Filter repositories"), text: $repoFilter)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().font(Theme.text(14))
                    Button { self.repos = nil; repoFilter = "" } label: { Image(systemName: "xmark") }
                }
                let shown = repos.filter { repoFilter.isEmpty || $0.fullName.localizedCaseInsensitiveContains(repoFilter) }
                ForEach(shown.prefix(40)) { repo in
                    Button { Task { await clone(repo.fullName) } } label: {
                        HStack {
                            Image(systemName: repo.isPrivate ? "lock" : "book.closed")
                            VStack(alignment: .leading, spacing: 1) {
                                Text(repo.fullName).font(Theme.text(14))
                                if let d = repo.description, !d.isEmpty {
                                    Text(d).font(Theme.text(12)).foregroundStyle(Theme.haze).lineLimit(1)
                                }
                            }
                            Spacer()
                            if cloning == repo.fullName { ProgressView() }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .disabled(cloning != nil)
                }
                Text(L.t("选中后服务器会把仓库 clone 到 ~/repos/<名字>（已有就 git pull），并保存你的 GitHub token 供任务推送。",
                         "The server clones it to ~/repos/<name> (or pulls if it's there) and keeps your GitHub token so tasks can push."))
                    .font(Theme.text(12)).foregroundStyle(Theme.haze)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.wash))
        }
    }

    private func loadRepos() async {
        guard let client = GitHubClient() else {
            error = L.t("还没连接 GitHub，先在“设置 → GitHub”里填 token。", "GitHub isn't connected. Add a token in Settings → GitHub.")
            return
        }
        do { repos = try await client.repos(); error = nil } catch { self.error = error.localizedDescription }
    }

    private func clone(_ repo: String) async {
        cloning = repo
        defer { cloning = nil }
        do {
            let result = try await tasks.clone(repo: repo)
            folder = result.path
            listing = nil
            repos = nil
            repoFilter = ""
            error = nil
            notice = (result.cloned ? L.t("已 clone 到 ", "Cloned to ") : L.t("已更新 ", "Updated ")) + result.path
                + (result.warning.map { "\n" + $0 } ?? "")
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func browse(_ path: String) async {
        do { listing = try await tasks.folders(at: path) } catch { self.error = error.localizedDescription }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Theme.display(15))
            content()
        }
    }

    private func start() async {
        starting = true
        defer { starting = false }
        do {
            try await tasks.start(folder: folder.trimmingCharacters(in: .whitespaces), prompt: prompt, mode: mode, browser: browser,
                                  model: model.isEmpty ? nil : model, effort: effort, attachments: attachments)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// The four task modes side by side, sized to fit their row so none wraps or is cut off.
struct ModePicker: View {
    let mode: TaskMode
    let onPick: (TaskMode) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(TaskMode.allCases) { m in
                Button { onPick(m) } label: {
                    Text(m.title)
                        .font(Theme.text(12.5, .medium)).lineLimit(1).minimumScaleFactor(0.75)
                        .foregroundStyle(mode == m ? Theme.page : Theme.ink)
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .background(Capsule().fill(mode == m ? Theme.ink : Color.clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(mode == m ? .isSelected : [])
            }
        }
        .padding(3)
        .overlay(Capsule().strokeBorder(Theme.faint, lineWidth: 1))
    }
}
