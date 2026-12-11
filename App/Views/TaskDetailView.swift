import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// One task: Claude Code's live transcript, approvals, questions, and messages to it.
struct TaskDetailView: View {
    @StateObject private var watcher: TaskWatcher
    @EnvironmentObject private var tasks: TaskCenter
    @EnvironmentObject private var chat: ChatEngine
    /// "" is the server default.
    @State private var model = ""
    @State private var draft = ""
    @State private var mode: TaskMode = .ask
    @State private var effort: TaskEffort = .standard
    @State private var attachments: [TaskAttachment] = []
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var importingFile = false
    @State private var confirmDelete = false
    /// Whether this screen is showing; polling runs only while it is and the app is active.
    @State private var visible = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    init(id: String, center: TaskCenter) {
        _watcher = StateObject(wrappedValue: TaskWatcher(id: id, center: center))
    }

    private var active: Bool { watcher.summary?.isActive == true }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        header
                        if watcher.earlierStart > 0 {
                            Button {
                                Task {
                                    let firstRow = watcher.transcript.idBase
                                    let added = await watcher.loadEarlier()
                                    // Keep the reader where they were: the old first row moved down.
                                    if added > 0 { proxy.scrollTo(firstRow, anchor: .top) }
                                }
                            } label: {
                                Label(watcher.loadingEarlier ? L.t("加载中…", "Loading…") : L.t("加载更早的消息", "Load earlier messages"),
                                      systemImage: "arrow.up.circle")
                                    .font(Theme.text(13)).frame(maxWidth: .infinity)
                            }
                            .buttonStyle(PillButtonStyle())
                            .disabled(watcher.loadingEarlier)
                        }
                        ForEach(watcher.transcript.identifiedRows) { item in
                            rowView(item.row)
                        }
                        if active && watcher.approvals.isEmpty {
                            HStack(spacing: 8) {
                                StatusDot(busy: true)
                                Text(L.t("Claude Code 正在干活", "Claude Code is working")).font(Theme.text(13)).foregroundStyle(Theme.haze)
                            }
                        }
                        if let error = watcher.error {
                            Text(error).font(Theme.text(13)).foregroundStyle(Theme.pink).fixedSize(horizontal: false, vertical: true)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                // Opens at the newest message. Follows new ones (the last row changes), but not
                // earlier ones loaded at the top.
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                // Same as the chat: scroll to the newest row once the dock's height is known.
                .onAppear {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .onChange(of: watcher.transcript.rows.last) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
            }
            if !watcher.transcript.todos.isEmpty {
                TodoStrip(todos: watcher.transcript.todos).padding(.horizontal, 14).padding(.bottom, 6)
            }
            ForEach(watcher.approvals) { request in
                approvalCard(request).padding(.horizontal, 14).padding(.bottom, 8)
            }
        }
        .tabDock {
            if watcher.summary != nil {
                HStack {
                    modelMenu
                    Spacer(minLength: 8)
                    contextLabel
                }
            }
        } composer: {
            if watcher.summary != nil { composer }
        }
        .pageStyle()
        .navigationTitle(watcher.summary?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if active {
                        Button { Task { await watcher.interrupt() } } label: {
                            Label(L.t("打断这一步（保留会话）", "Interrupt (keeps the session)"), systemImage: "pause.circle")
                        }
                        Button(role: .destructive) { Task { await watcher.stopTask() } } label: {
                            Label(L.t("强行停止", "Force stop"), systemImage: "stop.circle")
                        }
                    } else {
                        Button(role: .destructive) { confirmDelete = true } label: {
                            Label(L.t("删除任务", "Delete task"), systemImage: "trash")
                        }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .confirmationDialog(L.t("删除这个任务的记录？代码改动不会撤销。", "Delete this task's record? Code changes stay."), isPresented: $confirmDelete) {
            Button(L.t("删除", "Delete"), role: .destructive) {
                Task {
                    do {
                        try await tasks.delete(id: watcher.id)
                        dismiss()
                    } catch {
                        // Stay on the task, so a failed delete doesn't look like a done one.
                        watcher.error = error.localizedDescription
                    }
                }
            }
        }
        .sensoryFeedback(.warning, trigger: watcher.approvals.count) { old, new in new > old }
        .sensoryFeedback(.success, trigger: active) { old, new in old && !new }
        .onAppear { visible = true; if phase == .active { watcher.start() } }
        .onDisappear { visible = false; watcher.stop() }
        // No polling in the background: each poll is an SSH command, and nobody is watching.
        .onChange(of: phase) { _, now in
            if now == .active, visible { watcher.start() } else if now == .background { watcher.stop() }
        }
        // The mode changes on the server when a plan is approved; effort is the task's own.
        .onChange(of: watcher.summary?.mode) { _, value in
            if let m = value.flatMap(TaskMode.init(rawValue:)) { mode = m }
        }
        .onChange(of: watcher.summary?.id) { _, _ in
            effort = TaskEffort(rawValue: watcher.summary?.effort ?? "") ?? .standard
            model = watcher.summary?.model ?? ""
        }
        .task { if chat.models.isEmpty { await chat.loadModels() } }
        // A model picked while it runs applies from its next step.
        .onChange(of: model) { _, value in Task { await watcher.changeModel(value) } }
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
                watcher.error = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        if let summary = watcher.summary {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    StatusDot(color: summary.status == "failed" ? Theme.pink : (summary.status == "waiting" ? Theme.yellow : Theme.ink),
                              busy: summary.isActive)
                    Text(summary.statusText).font(Theme.text(13, .medium))
                    if let cost = summary.costUsd, cost > 0 { Text(String(format: "· $%.2f", cost)).font(Theme.text(13)).foregroundStyle(Theme.haze) }
                }
                Text(summary.cwd ?? "").font(Theme.mono(12)).foregroundStyle(Theme.haze)
            }
            if let image = watcher.transcript.latestImage {
                Base64Image(data: image, maxHeight: 260)
            }
        }
    }

    @ViewBuilder
    private func rowView(_ row: TaskTranscript.Row) -> some View {
        switch row {
        case let .prompt(text, files, queued):
            VStack(alignment: .trailing, spacing: 4) {
                HStack {
                    Spacer(minLength: 40)
                    VStack(alignment: .leading, spacing: 4) {
                        if !text.isEmpty { SelectableText(text, size: 15, color: Theme.page) }
                        let photos = files.filter(RemoteImageThumb.isImage)
                        if !photos.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) { ForEach(photos, id: \.self) { RemoteImageThumb(path: $0) } }
                            }
                        }
                        ForEach(files.filter { !RemoteImageThumb.isImage($0) }, id: \.self) {
                            Label(($0 as NSString).lastPathComponent, systemImage: "paperclip").font(Theme.text(12.5))
                        }
                    }
                    .foregroundStyle(Theme.page)
                    .padding(.horizontal, 13).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.ink))
                }
                if queued { Text(L.t("运行中发送", "Sent while it worked")).font(Theme.text(11)).foregroundStyle(Theme.haze) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case let .text(text):
            MarkdownText(text: text)
        case let .thinking(text):
            DisclosureGroup(L.t("思考过程", "Thinking")) {
                SelectableText(text, size: 13, color: Theme.haze).frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(Theme.text(13)).tint(Theme.haze)
        case let .tool(call):
            ToolRow(name: call.name, summary: TaskTranscript.summary(name: call.name, input: call.input),
                    result: call.result ?? (active ? nil : ""), isError: call.isError, image: call.images.last)
        case let .result(success, text, cost, seconds):
            Card {
                HStack {
                    Image(systemName: success ? "checkmark.circle" : "exclamationmark.triangle")
                    Text(success ? L.t("完成", "Done") : L.t("这一轮没完成", "This turn didn't finish")).font(Theme.display(15))
                    Spacer()
                    Text([seconds.map { String(format: "%.0fs", $0) }, cost.map { String(format: "$%.3f", $0) }]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(Theme.text(12)).foregroundStyle(Theme.haze)
                }
                .foregroundStyle(success ? Theme.ink : Theme.pink)
                if let text, !text.isEmpty { MarkdownText(text: text) }
            }
        case let .info(text):
            Text(text).font(Theme.text(12)).foregroundStyle(Theme.haze)
        case let .error(text):
            SelectableText(text, size: 12, mono: true, color: Theme.pink)
        }
    }

    @ViewBuilder
    private func approvalCard(_ request: ApprovalRequest) -> some View {
        switch request.tool {
        case "AskUserQuestion":
            QuestionCard(request: request) { answers in
                var input = request.input
                input["answers"] = answers
                Task { await watcher.answer(request, allow: true, updatedInput: input) }
            } onSkip: {
                Task { await watcher.answer(request, allow: false, message: "The user skipped the question.") }
            }
        case "ExitPlanMode":
            PlanCard(request: request) { mode in
                Task { await watcher.answer(request, allow: true, mode: mode) }
            } onRevise: { feedback in
                Task { await watcher.answer(request, allow: false, message: feedback ?? "Keep planning; the user wants changes.") }
            }
        case "Sudo":
            SudoCard(request: request) { allow, message in
                Task { await watcher.answer(request, allow: allow, message: message) }
            }
        default:
            RemoteApprovalCard(request: request) { allow, message in
                Task { await watcher.answer(request, allow: allow, message: message) }
            }
        }
    }

    // MARK: - Composer

    /// Slash commands matching what's typed after "/".
    private var commandSuggestions: [String] {
        guard draft.hasPrefix("/"), !draft.contains(" ") else { return [] }
        let typed = draft.dropFirst().lowercased()
        return watcher.transcript.slashCommands.filter { typed.isEmpty || $0.lowercased().hasPrefix(typed) }.prefix(12).map { $0 }
    }

    /// The endpoint's Claude models, plus the task's own if the list doesn't have it.
    private var modelChoices: [String] {
        var choices = ClaudeCodeModels.choices(chat.models.map(\.id))
        if !model.isEmpty, !choices.contains(model) { choices.insert(model, at: 0) }
        return choices
    }

    /// "kiro/claude-opus-5.5" -> "opus-5.5", to keep the pill short.
    private static func shortModel(_ id: String) -> String {
        let name = id.split(separator: "/").last.map(String.init) ?? id
        return name.hasPrefix("claude-") ? String(name.dropFirst(7)) : name
    }

    /// "上下文 ~45K / 200K", from the main agent's latest request; "—" until one reports usage.
    private var contextLabel: some View {
        let used = watcher.transcript.contextTokens
        let window = watcher.transcript.contextWindow
            ?? ((watcher.summary?.model ?? model).contains("[1m]") ? 1_000_000 : 200_000)
        return Text(L.t("上下文 ", "Context ") + (used > 0 ? "~\(Self.tokens(used))" : "—") + " / \(Self.tokens(window))")
            .font(Theme.text(11.5)).monospacedDigit().lineLimit(1).fixedSize()
            .foregroundStyle(used > window * 6 / 10 ? Theme.orange : Theme.haze)
    }

    private static func tokens(_ n: Int) -> String {
        n >= 1_000_000 && n % 1_000_000 == 0 ? "\(n / 1_000_000)M" : "\(n / 1000)K"
    }

    private var canSend: Bool {
        !watcher.sending && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    /// Model and effort, shown above the composer box next to the context label.
    private var modelMenu: some View {
        Menu {
            Picker(L.t("模型", "Model"), selection: $model) {
                Text(L.t("服务器默认", "Server default")).tag("")
                ForEach(modelChoices, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.menu)
            Picker(L.t("思考强度", "Effort"), selection: $effort) {
                ForEach(TaskEffort.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu").font(.system(size: 11))
                Text((model.isEmpty ? L.t("默认模型", "Default model") : Self.shortModel(model)) + " · " + effort.title)
                    .font(Theme.text(12.5, .medium)).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(Theme.haze)
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            ModePicker(mode: mode) { m in
                mode = m
                Task { await watcher.changeMode(m) }
            }
            if active, effort.value != watcher.summary?.effort {
                Text(L.t("思考强度从下一轮开始生效。", "Effort applies from the next run."))
                    .font(Theme.text(11.5)).foregroundStyle(Theme.haze)
            }
            if !commandSuggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(commandSuggestions, id: \.self) { command in
                            Button("/" + command) { draft = "/" + command + " " }.buttonStyle(PillButtonStyle())
                        }
                    }
                }
            }
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(attachments) { attachment in
                            AttachmentChip(attachment: attachment) { attachments.removeAll { $0.id == attachment.id } }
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
                TextField(active ? L.t("插话，它下一步就会看到；/ 看命令", "Add a message; it sees it at its next step. / for commands")
                                 : L.t("接着说（同一个会话）；/ 看命令", "Follow up (same session). / for commands"),
                          text: $draft, axis: .vertical)
                    .lineLimit(1 ... 5).composerField()
                    .textInputAutocapitalization(draft.hasPrefix("/") ? .never : .sentences)
                if active && draft.isEmpty && attachments.isEmpty {
                    Button { Task { await watcher.interrupt() } } label: {
                        Image(systemName: "pause.circle.fill").font(.system(size: 30))
                    }
                    .accessibilityLabel(L.t("打断", "Interrupt"))
                } else {
                    Button {
                        let text = draft, files = attachments
                        draft = ""
                        attachments = []
                        Task { await watcher.submit(text, attachments: files, mode: mode, effort: effort, model: model) }
                    } label: {
                        Image(systemName: watcher.sending ? "ellipsis.circle" : "arrow.up.circle.fill").font(.system(size: 30))
                    }
                    .disabled(!canSend)
                    .accessibilityLabel(L.t("发送", "Send"))
                }
            }
        }
        .composerBox()
    }
}

struct AttachmentChip: View {
    let attachment: TaskAttachment
    let onRemove: () -> Void

    var body: some View {
        Group {
            if let image = attachment.thumbnail {
                Image(uiImage: image).resizable().scaledToFill().opensImage(image)
            } else {
                VStack(spacing: 2) {
                    Image(systemName: "doc")
                    Text(attachment.name).font(Theme.text(9)).lineLimit(2).multilineTextAlignment(.center)
                }
                .padding(4)
            }
        }
        .frame(width: 54, height: 54)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.wash))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.ink, Theme.page) }
                .offset(x: 6, y: -6)
        }
    }
}

/// Claude Code's todo list, newest version.
private struct TodoStrip: View {
    let todos: [TaskTranscript.Todo]
    @State private var expanded = false

    var body: some View {
        let done = todos.filter { $0.status == "completed" }.count
        let current = todos.first { $0.status == "in_progress" }
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation { expanded.toggle() } } label: {
                HStack {
                    Image(systemName: "checklist")
                    Text(L.t("待办 \(done)/\(todos.count)", "Todos \(done)/\(todos.count)")).font(Theme.text(13, .medium))
                    if let current, !expanded {
                        Text(current.activeForm ?? current.content).font(Theme.text(12.5)).foregroundStyle(Theme.haze).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.down" : "chevron.up").font(.system(size: 11))
                }
            }
            .buttonStyle(.plain)
            if expanded {
                // Up to 180pt it's a plain list; past that it scrolls, so a long list never
                // pushes the approval buttons under the dock.
                ViewThatFits(in: .vertical) {
                    todoList
                    ScrollView { todoList }
                }
                .frame(maxHeight: 180)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.wash))
    }

    private var todoList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(todos.enumerated()), id: \.offset) { _, todo in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: todo.status == "completed" ? "checkmark.circle.fill" : (todo.status == "in_progress" ? "circle.dotted" : "circle"))
                        .foregroundStyle(todo.status == "in_progress" ? Theme.yellow : Theme.ink)
                    Text(todo.content).font(Theme.text(13))
                        .strikethrough(todo.status == "completed")
                        .foregroundStyle(todo.status == "completed" ? Theme.haze : Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Claude Code asks the user to choose (AskUserQuestion).
private struct QuestionCard: View {
    let request: ApprovalRequest
    /// question text -> answer (option labels joined by ", ", or the typed answer).
    let onAnswer: (JSONValue) -> Void
    let onSkip: () -> Void
    @State private var picked: [String: Set<String>] = [:]
    @State private var typed: [String: String] = [:]

    private struct Option {
        var label: String
        var detail: String
    }

    private struct Question {
        var text: String
        var header: String
        var options: [Option]
        var multi: Bool
    }

    private var questions: [Question] {
        (request.input["questions"]?.arrayValue ?? []).compactMap { q in
            guard let text = q["question"]?.stringValue else { return nil }
            let options = (q["options"]?.arrayValue ?? []).compactMap { o -> Option? in
                o["label"]?.stringValue.map { Option(label: $0, detail: o["description"]?.stringValue ?? "") }
            }
            return Question(text: text, header: q["header"]?.stringValue ?? "", options: options, multi: q["multiSelect"] == .bool(true))
        }
    }

    private func answer(_ q: Question) -> String {
        let own = (typed[q.text] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        return q.options.map(\.label).filter { picked[q.text]?.contains($0) == true }.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StatusDot(color: Theme.yellow, busy: true)
                Text(L.t("Claude Code 问你", "Claude Code asks")).font(Theme.display(15))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(questions, id: \.text) { q in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(q.text).font(Theme.text(14, .medium)).fixedSize(horizontal: false, vertical: true)
                            ForEach(q.options, id: \.label) { option in
                                let on = picked[q.text]?.contains(option.label) == true
                                Button {
                                    var set = picked[q.text] ?? []
                                    if q.multi { if on { set.remove(option.label) } else { set.insert(option.label) } } else { set = [option.label] }
                                    picked[q.text] = set
                                    typed[q.text] = ""
                                } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: on ? (q.multi ? "checkmark.square.fill" : "largecircle.fill.circle") : (q.multi ? "square" : "circle"))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(option.label).font(Theme.text(14))
                                            if !option.detail.isEmpty, option.detail != option.label {
                                                Text(option.detail).font(Theme.text(12)).foregroundStyle(Theme.haze)
                                            }
                                        }
                                        .fixedSize(horizontal: false, vertical: true)
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            TextField(L.t("或者自己写", "Or type your own answer"), text: Binding(
                                get: { typed[q.text] ?? "" }, set: { typed[q.text] = $0 }
                            )).fieldStyle()
                        }
                    }
                }
            }
            .frame(maxHeight: 340)
            HStack {
                Button(L.t("不回答", "Skip"), action: onSkip).buttonStyle(PillButtonStyle())
                Button(L.t("回答", "Answer")) {
                    var answers: [String: JSONValue] = [:]
                    for q in questions { answers[q.text] = .string(answer(q)) }
                    onAnswer(.object(answers))
                }
                .buttonStyle(PillButtonStyle(filled: true))
                .disabled(questions.contains { answer($0).isEmpty })
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.deep))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.yellow.opacity(0.6), lineWidth: 1))
    }
}

/// Claude Code finished planning (ExitPlanMode): approve and pick how it works next, or ask for changes.
private struct PlanCard: View {
    let request: ApprovalRequest
    let onApprove: (TaskMode) -> Void
    let onRevise: (String?) -> Void
    @State private var mode: TaskMode = .edits
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StatusDot(color: Theme.yellow, busy: true)
                Text(L.t("计划好了，要开始吗？", "The plan is ready. Start?")).font(Theme.display(15))
            }
            ScrollView {
                MarkdownText(text: request.input["plan"]?.stringValue ?? "").frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 300)
            Text(L.t("批准后：", "After approval:")).font(Theme.text(12.5)).foregroundStyle(Theme.haze)
            HStack {
                ForEach([TaskMode.ask, .edits, .auto]) { m in Button(m.title) { mode = m }.buttonStyle(PillButtonStyle(filled: mode == m)) }
            }
            TextField(L.t("要改什么（继续计划时告诉它）", "What to change (sent if you keep planning)"), text: $feedback, axis: .vertical)
                .lineLimit(1 ... 4).fieldStyle()
            HStack {
                Button(L.t("继续改计划", "Keep planning")) { onRevise(feedback.isEmpty ? nil : feedback) }.buttonStyle(PillButtonStyle())
                Button(L.t("批准，开始做", "Approve and start")) { onApprove(mode) }.buttonStyle(PillButtonStyle(filled: true))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.deep))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.yellow.opacity(0.6), lineWidth: 1))
    }
}

/// A command Claude Code wants to run with sudo. What's shown is decoded from the same
/// bytes the approval signs, so a request edited on the server can't show one command
/// and run another.
private struct SudoCard: View {
    let request: ApprovalRequest
    let onAnswer: (Bool, String?) -> Void
    @State private var reason = ""

    var body: some View {
        let sudo = SudoApproval.parse(request)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                StatusDot(color: Theme.pink, busy: true)
                Text(L.t("Claude Code 想用 sudo 运行", "Claude Code wants to run with sudo")).font(Theme.display(15))
            }
            if let sudo {
                ScrollView {
                    Text("# " + sudo.commandLine).font(Theme.mono(12.5)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 180)
                Text(L.t("身份 \(sudo.user) · 目录 \(sudo.cwd)", "As \(sudo.user) · in \(sudo.cwd)"))
                    .font(Theme.text(12)).foregroundStyle(Theme.haze)
                TextField(L.t("拒绝理由（可选，会告诉它）", "Reason if denying (optional, sent to Claude)"), text: $reason).fieldStyle()
                HStack {
                    Button(L.t("不行", "Deny")) { onAnswer(false, reason.isEmpty ? nil : reason) }.buttonStyle(PillButtonStyle())
                    Button(L.t("允许这一次", "Allow once")) { onAnswer(true, nil) }.buttonStyle(PillButtonStyle(filled: true))
                }
            } else {
                Text(L.t("这个请求读不懂，只能拒绝。", "This request can't be read, so it can only be denied."))
                    .font(Theme.text(13)).foregroundStyle(Theme.haze)
                Button(L.t("拒绝", "Deny")) { onAnswer(false, "The phone couldn't read this sudo request.") }.buttonStyle(PillButtonStyle())
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.deep))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.pink.opacity(0.7), lineWidth: 1))
    }
}

/// Claude Code on the VPS asks to use a tool.
struct RemoteApprovalCard: View {
    let request: ApprovalRequest
    let onAnswer: (Bool, String?) -> Void
    @State private var reason = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                StatusDot(color: Theme.yellow, busy: true)
                Text(L.t("Claude Code 想要：", "Claude Code wants to: ") + request.tool).font(Theme.display(15))
            }
            ScrollView {
                Text(detail).font(Theme.mono(12.5)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .frame(maxHeight: 180)
            TextField(L.t("拒绝理由（可选，会告诉它）", "Reason if denying (optional, sent to Claude)"), text: $reason).fieldStyle()
            HStack {
                Button(L.t("不行", "Deny")) { onAnswer(false, reason.isEmpty ? nil : reason) }.buttonStyle(PillButtonStyle())
                Button(L.t("可以", "Allow")) { onAnswer(true, nil) }.buttonStyle(PillButtonStyle(filled: true))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.deep))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.yellow.opacity(0.6), lineWidth: 1))
    }

    private var detail: String {
        let input = request.input
        switch request.tool {
        case "Bash": return "$ " + (input["command"]?.stringValue ?? "")
        case "Write": return (input["file_path"]?.stringValue ?? "") + "\n\n" + String((input["content"]?.stringValue ?? "").prefix(3000))
        case "Edit":
            return (input["file_path"]?.stringValue ?? "") + "\n\n- " + (input["old_string"]?.stringValue ?? "") + "\n+ " + (input["new_string"]?.stringValue ?? "")
        default:
            return (try? input.encoded(pretty: true)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }
}
