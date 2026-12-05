import SwiftUI

/// One task: Claude Code's live transcript, approvals, follow-ups.
struct TaskDetailView: View {
    @StateObject private var watcher: TaskWatcher
    @EnvironmentObject private var tasks: TaskCenter
    @State private var followUp = ""
    @State private var followMode: TaskMode = .ask
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss

    init(id: String, center: TaskCenter) {
        _watcher = StateObject(wrappedValue: TaskWatcher(id: id, center: center))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        header
                        ForEach(Array(watcher.transcript.rows.enumerated()), id: \.offset) { _, row in
                            rowView(row)
                        }
                        if watcher.summary?.isActive == true && watcher.approvals.isEmpty {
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
                .onChange(of: watcher.transcript.rows.count) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
            }
            ForEach(watcher.approvals) { request in
                RemoteApprovalCard(request: request) { allow, message in
                    Task { await watcher.answer(request, allow: allow, message: message) }
                }
                .padding(.horizontal, 14).padding(.bottom, 8)
            }
            if watcher.summary.map({ !$0.isActive }) == true {
                followBar
            }
        }
        .pageStyle()
        .navigationTitle(watcher.summary?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if watcher.summary?.isActive == true {
                        Button(role: .destructive) { Task { await watcher.stopTask() } } label: {
                            Label(L.t("停止", "Stop"), systemImage: "stop.circle")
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
                Task { try? await tasks.delete(id: watcher.id); dismiss() }
            }
        }
        .onAppear {
            watcher.start()
            if let mode = watcher.summary?.mode.flatMap(TaskMode.init(rawValue:)) { followMode = mode }
        }
        .onDisappear { watcher.stop() }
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
        case let .prompt(text):
            HStack {
                Spacer(minLength: 40)
                Text(text).font(Theme.text(15)).foregroundStyle(Theme.page)
                    .padding(.horizontal, 13).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.ink))
            }
        case let .text(text):
            MarkdownText(text: text)
        case let .thinking(text):
            DisclosureGroup(L.t("思考过程", "Thinking")) {
                Text(text).font(Theme.text(13)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
            }
            .font(Theme.text(13)).tint(Theme.haze)
        case let .tool(call):
            ToolRow(name: call.name, summary: TaskTranscript.summary(name: call.name, input: call.input),
                    result: call.result ?? (watcher.summary?.isActive == true ? nil : ""), isError: call.isError, image: call.images.last)
        case let .result(success, text, cost, seconds):
            Card {
                HStack {
                    Image(systemName: success ? "checkmark.circle" : "exclamationmark.triangle")
                    Text(success ? L.t("完成", "Done") : L.t("出错了", "Failed")).font(Theme.display(15))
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
            Text(text).font(Theme.mono(12)).foregroundStyle(Theme.pink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var followBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { ForEach(TaskMode.allCases) { m in Button(m.title) { followMode = m }.buttonStyle(PillButtonStyle(filled: followMode == m)) } }
            HStack(alignment: .bottom, spacing: 10) {
                TextField(L.t("接着说（同一个会话）", "Follow up (same session)"), text: $followUp, axis: .vertical)
                    .lineLimit(1 ... 5).fieldStyle()
                Button {
                    let text = followUp
                    followUp = ""
                    Task { await watcher.follow(text, mode: followMode) }
                } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)) }
                    .disabled(followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Theme.deep.ignoresSafeArea(edges: .bottom))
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
