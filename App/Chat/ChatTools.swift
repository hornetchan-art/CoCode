import Foundation

/// When the chat must ask before acting in the in-app browser.
enum BrowserConfirm: String, CaseIterable, Identifiable {
    /// Every click and every typed text.
    case every
    /// Submit-like buttons, sensitive fields, and pressing Enter (default).
    case risky
    case never

    var id: String { rawValue }
    static let key = "browserConfirm"

    static var current: BrowserConfirm {
        BrowserConfirm(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .risky
    }

    var title: String {
        switch self {
        case .every: return L.t("每一步都问", "Every step")
        case .risky: return L.t("只问提交和敏感操作", "Submits and sensitive fields")
        case .never: return L.t("不问", "Never")
        }
    }
}

/// How large the model's context window is assumed to be. Gateways don't
/// report it, so the user picks; compaction starts at 60%.
enum ContextLimit: Int, CaseIterable, Identifiable {
    case k32 = 32000, k128 = 128_000, k200 = 200_000, m1 = 1_000_000

    var id: Int { rawValue }
    var tokens: Int { rawValue }
    static let key = "contextLimit"

    static var current: ContextLimit {
        ContextLimit(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .k128
    }

    var title: String {
        switch self {
        case .k32: return "32K"
        case .k128: return "128K"
        case .k200: return "200K"
        case .m1: return "1M"
        }
    }
}

/// A question shown in the chat: may the assistant do this?
struct ApprovalPrompt: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
    let warning: String?
    /// When set, the user may allow this kind of step for the rest of the chat.
    var alwaysKey: String? = nil
    /// When set, the card asks the user to type a secret (password, passphrase) with this
    /// label; it goes straight to the server and never to the model.
    var secretLabel: String? = nil
}

enum ApprovalDecision {
    case deny, allow, allowForChat
}

/// Runs the chat model's tool calls against the in-app browser and the VPS.
@MainActor
struct ChatTools {
    let browser: BrowserController
    let tasks: TaskCenter
    /// Asks the user; returns true to go ahead.
    let ask: (ApprovalPrompt) async -> Bool
    /// Asks the user to type a secret; nil if they declined.
    let askSecret: (ApprovalPrompt) async -> String?

    /// Returns the tool_result content (a string or blocks) and whether it's an error.
    func run(name: String, input: JSONValue) async -> (JSONValue, Bool) {
        do {
            switch name {
            case "browser_open":
                let url = input["url"]?.stringValue ?? ""
                browser.activity = L.t("打开 \(url)", "Opening \(url)")
                defer { browser.activity = nil }
                browser.open(url)
                await browser.settle(timeout: 15)
                return (.string(try await pageSummary()), false)

            case "browser_read":
                return (.string(try await pageSummary()), false)

            case "browser_click":
                let index = input["index"]?.intValue ?? -1
                let element = try await describe(index)
                let asked = needsApproval(element: element, typing: false, submit: false)
                if asked {
                    guard await ask(ApprovalPrompt(title: L.t("点击", "Click"), detail: element?.label ?? "#\(index)",
                                                   warning: element?.warning)) else { return declined() }
                }
                browser.activity = L.t("点击 \(element?.label ?? "#\(index)")", "Clicking \(element?.label ?? "#\(index)")")
                defer { browser.activity = nil }
                let result = try await browser.run(PageScript.click, ["index": index, "recheck": recheck(asked: asked)])
                if let error = (result as? [String: Any])?["error"] as? String { return (.string(error), true) }
                await browser.settle()
                return (.string(try await pageSummary()), false)

            case "browser_type":
                let index = input["index"]?.intValue ?? -1
                let text = input["text"]?.stringValue ?? ""
                let submit = input["submit"] == .bool(true)
                let element = try await describe(index)
                if element?.sensitive == true {
                    return (.string("That field looks like a password or payment field. Ask the user to fill it in themselves in the Browser tab."), true)
                }
                let asked = needsApproval(element: element, typing: true, submit: submit)
                if asked {
                    let what = L.t("在“\(element?.label ?? "#\(index)")”输入：\(text)", "Type into “\(element?.label ?? "#\(index)")”: \(text)")
                    guard await ask(ApprovalPrompt(title: submit ? L.t("输入并提交", "Type and submit") : L.t("输入", "Type"),
                                                   detail: what, warning: element?.warning)) else { return declined() }
                }
                browser.activity = L.t("输入中", "Typing")
                defer { browser.activity = nil }
                let result = try await browser.run(PageScript.type, ["index": index, "text": text, "submit": submit,
                                                                     "recheck": recheck(asked: asked)])
                if let error = (result as? [String: Any])?["error"] as? String { return (.string(error), true) }
                if submit { await browser.settle() }
                return (.string(try await pageSummary()), false)

            case "browser_scroll":
                let direction = input["direction"]?.stringValue ?? "down"
                _ = try await browser.run(PageScript.scroll, ["direction": direction])
                return (.string(try await pageSummary()), false)

            case "browser_back":
                browser.goBack()
                await browser.settle()
                return (.string(try await pageSummary()), false)

            case "browser_screenshot":
                guard let jpeg = await browser.screenshot() else {
                    return (.string("Open the Browser tab once so the page has a size, then try again."), true)
                }
                return (.array([["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": .string(jpeg)]]]), false)

            case "vps_run_command":
                let command = input["command"]?.stringValue ?? ""
                let timeout = input["timeout_seconds"]?.intValue ?? 120
                guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return (.string("Empty command."), true) }
                let target = try resolveServer(input)
                let where_ = target.label
                let background = input["background"] == .bool(true)
                let title = background ? L.t("在 \(where_) 上后台运行", "Run in the background on \(where_)")
                                       : L.t("在 \(where_) 上运行命令", "Run a command on \(where_)")
                guard await ask(ApprovalPrompt(title: title, detail: command,
                                               warning: nil, alwaysKey: "vps_run_command" + target.key)) else { return declined() }
                browser.activity = L.t("在 \(where_) 上运行命令", "Running on \(where_)")
                defer { browser.activity = nil }
                if background {
                    let job = try await tasks.startJob(command, on: target.server)
                    return (.string("Started background job \(job.id) (process group \(job.pid)). Check it with vps_job_output; "
                                    + "stop it with vps_run_command: kill -- -\(job.pid)"), false)
                }
                let (code, output) = try await watchingSudo(on: target.server) {
                    try await tasks.shell(command, timeoutSeconds: timeout, on: target.server)
                }
                var text = output
                if text.count > 12000 {
                    text = String(text.prefix(4000)) + "\n…[\(text.count - 10000) characters cut]…\n" + String(text.suffix(6000))
                }
                let note = code == 124 ? " (timed out after \(timeout) s)" : ""
                return (.string("exit \(code)\(note)\n\(text)"), code != 0)

            case "vps_job_output":
                let id = input["job_id"]?.stringValue ?? ""
                let tail = max(500, min(input["tail_bytes"]?.intValue ?? 8000, 60000))
                let jobServer = try resolveServer(input).server
                // A job waiting on sudo gets its question shown now.
                let job = try await watchingSudo(on: jobServer) { try await tasks.jobState(id: id, tailBytes: tail, on: jobServer) }
                let state = job.running ? "running" : job.exitCode.map { "finished, exit \($0)" } ?? "stopped (killed, or the server restarted)"
                return (.string("\(id): \(state)\(job.pid.map { ", process group \($0)" } ?? "")\nOutput (end):\n\(job.log)"), false)

            case "vps_terminal":
                let target = try resolveServer(input)
                let name = input["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "main"
                if input["close"] == .bool(true) {
                    try await tasks.closeTerminal(name, on: target.server)
                    return (.string("Closed terminal \(name) on \(target.label)."), false)
                }
                var text = input["input"]?.stringValue ?? ""
                if input["enter"] != .bool(false), !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
                let keys = input["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []
                var secret: String?
                if let label = input["secret_prompt"]?.stringValue, !label.isEmpty {
                    let why = text.isEmpty ? label : label + "\n\n" + L.t("先输入：", "First types: ") + text
                    guard let typed = await askSecret(ApprovalPrompt(title: L.t("在 \(target.label) 的终端输入密码", "Type a secret in the terminal on \(target.label)"),
                                                                     detail: why, warning: nil, secretLabel: label)) else { return declined() }
                    secret = typed
                } else if !text.isEmpty || !keys.isEmpty {
                    let shown = ([text.trimmingCharacters(in: .newlines)].filter { !$0.isEmpty } + keys.map { "[\($0)]" }).joined(separator: " ")
                    guard await ask(ApprovalPrompt(title: L.t("在 \(target.label) 的终端输入", "Type in the terminal on \(target.label)"),
                                                   detail: shown, warning: nil, alwaysKey: "vps_run_command" + target.key)) else { return declined() }
                }
                var wait = 2.0
                if case let .number(n)? = input["wait_seconds"] { wait = n }
                browser.activity = L.t("终端 \(target.label)", "Terminal on \(target.label)")
                defer { browser.activity = nil }
                let screen = try await watchingSudo(on: target.server) {
                    try await tasks.terminal(name, text: text.isEmpty ? nil : text, keys: keys, secret: secret,
                                             waitSeconds: wait,
                                             historyLines: input["history_lines"]?.intValue ?? 0, on: target.server)
                }
                var shownScreen = screen.screen
                if shownScreen.count > 16000 { shownScreen = "…\n" + String(shownScreen.suffix(16000)) }
                let head = "Terminal \(name) on \(target.label)\(screen.created ? " (new session)" : "") · running: \(screen.command) · cwd: \(screen.path)"
                return (.string(head + "\n" + shownScreen), false)

            case "vps_read_file":
                let path = input["path"]?.stringValue ?? ""
                guard !path.isEmpty else { return (.string("Missing path."), true) }
                let target = try resolveServer(input)
                guard await ask(ApprovalPrompt(title: L.t("读取 \(target.label) 上的文件", "Read a file on \(target.label)"), detail: path,
                                               warning: nil, alwaysKey: "vps_read_file" + target.key)) else { return declined() }
                browser.activity = L.t("读取 \(path)", "Reading \(path)")
                defer { browser.activity = nil }
                let file = try await tasks.readFile(path, maxBytes: Self.maxFileBytes, on: target.server)
                let text = try Self.text(of: file, path: path, forEditing: false)
                return (.string(Self.numbered(text, offset: input["offset"]?.intValue ?? 1, limit: input["limit"]?.intValue ?? 2000,
                                              cut: file.size > file.data.count ? file.size : nil)), false)

            case "vps_write_file":
                let path = input["path"]?.stringValue ?? ""
                let content = input["content"]?.stringValue ?? ""
                guard !path.isEmpty else { return (.string("Missing path."), true) }
                let target = try resolveServer(input)
                guard await ask(ApprovalPrompt(title: L.t("写入 \(target.label) 上的文件", "Write a file on \(target.label)"),
                                               detail: path + "\n\n" + Self.preview(content), warning: nil,
                                               alwaysKey: "vps_write_file" + target.key)) else { return declined() }
                browser.activity = L.t("写入 \(path)", "Writing \(path)")
                defer { browser.activity = nil }
                try await tasks.writeFile(path, data: Data(content.utf8), on: target.server)
                return (.string("Wrote \(path) (\(content.utf8.count) bytes)."), false)

            case "vps_edit_file":
                let path = input["path"]?.stringValue ?? ""
                let old = input["old_text"]?.stringValue ?? ""
                let new = input["new_text"]?.stringValue ?? ""
                let all = input["replace_all"] == .bool(true)
                guard !path.isEmpty, !old.isEmpty else { return (.string("Missing path or old_text."), true) }
                guard old != new else { return (.string("old_text and new_text are the same."), true) }
                let target = try resolveServer(input)
                let file = try await tasks.readFile(path, maxBytes: Self.maxFileBytes, on: target.server)
                let text = try Self.text(of: file, path: path, forEditing: true)
                let count = text.components(separatedBy: old).count - 1
                if count == 0 { return (.string("old_text wasn't found in \(path). Read the file again and copy the text exactly."), true) }
                if count > 1, !all {
                    return (.string("old_text appears \(count) times in \(path). Add surrounding lines to make it unique, or set replace_all."), true)
                }
                let updated = all ? text.replacingOccurrences(of: old, with: new)
                                  : text.replacingCharacters(in: text.range(of: old)!, with: new)
                let diff = old.components(separatedBy: "\n").map { "- " + $0 } + new.components(separatedBy: "\n").map { "+ " + $0 }
                let detail = path + (count > 1 ? L.t("（\(count) 处）", " (\(count) places)") : "") + "\n\n" + Self.preview(diff.joined(separator: "\n"))
                guard await ask(ApprovalPrompt(title: L.t("修改 \(target.label) 上的文件", "Edit a file on \(target.label)"), detail: detail, warning: nil,
                                               alwaysKey: "vps_write_file" + target.key)) else { return declined() }
                browser.activity = L.t("修改 \(path)", "Editing \(path)")
                defer { browser.activity = nil }
                try await tasks.writeFile(path, data: Data(updated.utf8), on: target.server)
                return (.string("Edited \(path): replaced \(count) occurrence\(count == 1 ? "" : "s")."), false)

            case "run_shortcut":
                let name = (input["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let text = input["input"]?.stringValue
                guard !name.isEmpty else { return (.string("Missing shortcut name."), true) }
                let detail = text.map { "\(name)\n\n" + L.t("输入：", "Input: ") + $0 } ?? name
                guard await ask(ApprovalPrompt(title: L.t("运行快捷指令", "Run shortcut"), detail: detail, warning: nil,
                                               alwaysKey: "run_shortcut:\(name)")) else { return declined() }
                let output = try await ShortcutBridge.shared.run(name: name, input: text)
                return (.string(output.isEmpty ? "The shortcut finished (no text output)." : "Output:\n\(output)"), false)

            case "github_list_repos":
                return (.string(try await github().listRepos()), false)
            case "github_list_dir":
                return (.string(try await github().listDir(repo: input["repo"]?.stringValue ?? "", path: input["path"]?.stringValue ?? "",
                                                           ref: input["ref"]?.stringValue)), false)
            case "github_read_file":
                return (.string(try await github().readFile(repo: input["repo"]?.stringValue ?? "", path: input["path"]?.stringValue ?? "",
                                                            ref: input["ref"]?.stringValue)), false)
            case "github_write_file":
                let repo = input["repo"]?.stringValue ?? "", path = input["path"]?.stringValue ?? ""
                let branch = input["branch"]?.stringValue ?? "", content = input["content"]?.stringValue ?? ""
                let message = input["message"]?.stringValue ?? "Update \(path)"
                guard await ask(ApprovalPrompt(title: L.t("提交到 GitHub", "Commit to GitHub"),
                                               detail: "\(repo) · \(branch)\n\(path)\n\(message)\n\n" + String(content.prefix(3000)),
                                               warning: nil, alwaysKey: "github_write:\(repo):\(branch)")) else { return declined() }
                return (.string(try await github().writeFile(repo: repo, path: path, content: content, message: message, branch: branch)), false)
            case "github_create_branch":
                let repo = input["repo"]?.stringValue ?? "", branch = input["branch"]?.stringValue ?? ""
                guard await ask(ApprovalPrompt(title: L.t("新建分支", "Create branch"), detail: "\(repo): \(branch)", warning: nil)) else { return declined() }
                return (.string(try await github().createBranch(repo: repo, branch: branch, from: input["from"]?.stringValue)), false)
            case "github_create_pull_request":
                let repo = input["repo"]?.stringValue ?? "", head = input["head"]?.stringValue ?? ""
                let title = input["title"]?.stringValue ?? ""
                guard await ask(ApprovalPrompt(title: L.t("创建 Pull Request", "Open a pull request"), detail: "\(repo): \(head)\n\(title)", warning: nil)) else { return declined() }
                return (.string(try await github().createPullRequest(repo: repo, head: head, base: input["base"]?.stringValue,
                                                                     title: title, body: input["body"]?.stringValue ?? "")), false)

            case "vps_list_folders":
                let listing = try await tasks.folders(at: input["path"]?.stringValue ?? "~")
                let text = "\(listing.path)\(listing.git ? " (git repository)" : "")\n" + listing.dirs.map { "  \($0)/" }.joined(separator: "\n")
                return (.string(text), false)

            case "vps_start_task":
                let folder = input["folder"]?.stringValue ?? "~"
                let prompt = input["prompt"]?.stringValue ?? ""
                if let user = tasks.currentServer?.user, user != "root", folder == "/root" || folder.hasPrefix("/root/") {
                    return (.string("\(folder) belongs to root, and the VPS login is \(user), which can't read it. Use a folder under ~ (copy the project there as root first if needed)."), true)
                }
                let mode = TaskMode(rawValue: input["mode"]?.stringValue ?? "") ?? .ask
                let browserChoice = TaskBrowser(rawValue: input["browser"]?.stringValue ?? "") ?? .none
                let detail = "\(folder) · \(mode.title) · \(browserChoice.title)\n\n\(prompt)"
                guard await ask(ApprovalPrompt(title: L.t("在 VPS 上开始任务", "Start a VPS task"), detail: detail,
                                               warning: mode == .auto ? mode.hint : nil)) else { return declined() }
                let effort = TaskEffort(rawValue: input["effort"]?.stringValue ?? "") ?? .standard
                let id = try await tasks.start(folder: folder, prompt: prompt, mode: mode, browser: browserChoice, effort: effort)
                return (.string("Started task \(id). It runs on the VPS; check it with vps_task_status."), false)

            case "vps_task_status":
                return (.string(try await tasks.statusReport(id: input["task_id"]?.stringValue ?? "")), false)

            default:
                return (.string("Unknown tool \(name)"), true)
            }
        } catch {
            return (.string(error.localizedDescription), true)
        }
    }

    /// The server a vps_* call names (default: the current one), how to show it, and a
    /// suffix that keeps "allow for this chat" separate per server.
    /// Runs `body` while answering sudo requests from the chat's commands on `server`
    /// (cocode-sudo queues them in ~/.cocode/sudo). Each one asks the user; there is no
    /// "allow for this chat". A last check after `body` catches a sudo that started at the
    /// end (a terminal command, say), and waits for the user's answer before returning.
    private func watchingSudo<T>(on server: Server?, _ body: () async throws -> T) async throws -> T {
        let watcher = Task { @MainActor in
            var handled: Set<String> = []
            while !Task.isCancelled {
                handled.formUnion(await answerSudoRequests(on: server, skipping: handled))
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            return handled
        }
        let result: T
        do {
            result = try await body()
        } catch {
            // Wait for a sudo prompt that's already showing, so it isn't left open
            // when the next approval replaces it.
            watcher.cancel()
            _ = await watcher.value
            throw error
        }
        watcher.cancel()
        let handled = await watcher.value
        _ = await answerSudoRequests(on: server, skipping: handled)
        return result
    }

    /// Returns the ids it answered.
    private func answerSudoRequests(on server: Server?, skipping handled: Set<String>) async -> Set<String> {
        guard let requests = try? await tasks.pendingChatSudo(on: server) else { return [] }
        var answered: Set<String> = []
        let label = (server ?? tasks.currentServer).map { "\($0.user)@\($0.host)" } ?? "VPS"
        for request in requests where !handled.contains(request.id) {
            // cocode-sudo gives up after 10 minutes; older ones are left over from a killed command.
            if let time = request.time, Date().timeIntervalSince1970 - time > 600 { continue }
            answered.insert(request.id)
            guard let sudo = SudoApproval.parse(request) else {
                try? await tasks.answerChatSudo(request, allow: false, message: "The phone couldn't read this sudo request.", on: server)
                continue
            }
            let allowed = await ask(ApprovalPrompt(
                title: L.t("在 \(label) 上用 sudo 运行", "Run with sudo on \(label)"),
                detail: "# " + sudo.commandLine + "\n\n" + L.t("身份 \(sudo.user) · 目录 \(sudo.cwd)", "As \(sudo.user) · in \(sudo.cwd)"),
                warning: L.t("这条命令会以 \(sudo.user) 身份执行。", "This runs as \(sudo.user).")))
            // On failure the command's own output says why sudo didn't run.
            try? await tasks.answerChatSudo(request, allow: allowed, message: allowed ? nil : "The user declined this sudo command.", on: server)
        }
        return answered
    }

    private func resolveServer(_ input: JSONValue) throws -> (server: Server?, label: String, key: String) {
        let server = try tasks.server(named: input["server"]?.stringValue)
        let label = server.map { "\($0.user)@\($0.host)" } ?? "VPS"
        let key = server == nil || server?.id == tasks.currentServer?.id ? "" : ":" + (server?.id.uuidString ?? "")
        return (server, label, key)
    }

    private func github() throws -> GitHubClient {
        guard let client = GitHubClient() else {
            throw GitHubClient.Failure(message: "GitHub isn't connected. Ask the user to add a token in Settings → GitHub.")
        }
        return client
    }

    // MARK: - VPS files

    /// Largest file the chat reads or edits.
    private static let maxFileBytes = 4_000_000

    private struct FileProblem: LocalizedError {
        let errorDescription: String?
    }

    /// The file as UTF-8 text. A read cut at maxFileBytes may end mid-character, so up to
    /// three trailing bytes are dropped; editing a cut file isn't allowed.
    private static func text(of file: RemoteRunner.RemoteFile, path: String, forEditing: Bool) throws -> String {
        let cut = file.size > file.data.count
        if cut, forEditing {
            throw FileProblem(errorDescription: "\(path) is \(file.size) bytes, too large to edit here; use vps_run_command (for example sed or a script).")
        }
        if file.data.contains(0) {
            throw FileProblem(errorDescription: "\(path) looks like a binary file; inspect it with vps_run_command (file, xxd, …).")
        }
        for drop in 0...(cut ? 3 : 0) where file.data.count >= drop {
            if let text = String(data: file.data.dropLast(drop), encoding: .utf8) { return text }
        }
        throw FileProblem(errorDescription: "\(path) isn't UTF-8 text; inspect it with vps_run_command (file, iconv, …).")
    }

    /// Lines offset..<offset+limit, numbered like cat -n; very long lines are shortened.
    private static func numbered(_ text: String, offset: Int, limit: Int, cut: Int?) -> String {
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        if lines.isEmpty { return "(empty file)" }
        let start = max(1, offset), count = max(1, min(limit, 5000))
        guard start <= lines.count else { return "The file has only \(lines.count) lines." }
        let end = min(lines.count, start + count - 1)
        var out = ""
        var budget = 120_000
        var last = start - 1
        for n in start...end {
            var line = lines[n - 1]
            if line.hasSuffix("\r") { line.removeLast() }
            if line.count > 2000 { line = String(line.prefix(2000)) + "…[line cut]" }
            budget -= line.count
            if budget < 0, n > start { break }
            out += String(format: "%6ld\t", n) + line + "\n"
            last = n
        }
        if last < lines.count {
            out += "…[lines \(last + 1)-\(lines.count) not shown; read on with offset \(last + 1)]"
        }
        if let cut { out += "\n…[only the first \(maxFileBytes) of \(cut) bytes were read; use vps_run_command for the rest]" }
        return out
    }

    private static func preview(_ text: String) -> String {
        text.count > 3000 ? String(text.prefix(3000)) + "\n…" : text
    }

    private func declined() -> (JSONValue, Bool) {
        (.string("The user declined this step. Don't retry it; ask them how to proceed."), true)
    }

    private struct Element {
        var label: String
        var sensitive: Bool
        var submits: Bool
        var warning: String? {
            if sensitive { return L.t("这是密码或支付相关的输入框。", "This looks like a password or payment field.") }
            if submits { return L.t("这可能会提交、付款、发送或删除。", "This may submit, pay, send or delete something.") }
            return nil
        }
    }

    private func describe(_ index: Int) async throws -> Element? {
        guard let info = try await browser.run(PageScript.describe, ["index": index]) as? [String: Any] else { return nil }
        let label = (info["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "\(info["tag"] as? String ?? "") #\(index)"
        return Element(label: label, sensitive: info["sensitive"] as? Bool ?? false, submits: info["submits"] as? Bool ?? false)
    }

    /// Whether the page script must refuse a submit-like element: it wasn't one when
    /// checked, so the user wasn't asked, and the policy would have asked.
    private func recheck(asked: Bool) -> Bool {
        !asked && BrowserConfirm.current == .risky
    }

    private func needsApproval(element: Element?, typing: Bool, submit: Bool) -> Bool {
        switch BrowserConfirm.current {
        case .every: return true
        case .never: return false
        case .risky: return submit || element?.submits == true || element?.sensitive == true
        }
    }

    /// The page read result as compact text for the model.
    private func pageSummary() async throws -> String {
        guard let page = try await browser.run(PageScript.read, ["maxElements": 150, "maxText": 6000]) as? [String: Any] else {
            return "The browser has no page open."
        }
        var lines = ["URL: \(page["url"] as? String ?? "")", "Title: \(page["title"] as? String ?? "")"]
        if let y = page["scrollY"] as? Int, let height = page["pageHeight"] as? Int, let viewport = page["viewport"] as? Int {
            lines.append("Scroll: \(y) of \(max(0, height - viewport))")
        }
        lines.append("Elements:")
        for item in page["elements"] as? [[String: Any]] ?? [] {
            var parts = ["[\(item["i"] ?? "?")]", item["tag"] as? String ?? ""]
            if let type = item["type"] as? String, !type.isEmpty { parts.append(type) }
            if let label = item["label"] as? String, !label.isEmpty { parts.append("\"\(label)\"") }
            if let href = item["href"] as? String, !href.isEmpty { parts.append("→ \(href)") }
            if let value = item["value"] as? String, !value.isEmpty { parts.append("value=\"\(value)\"") }
            if let checked = item["checked"] as? Bool { parts.append(checked ? "checked" : "unchecked") }
            if let options = item["options"] as? [String] { parts.append("options: " + options.joined(separator: " | ")) }
            if item["sensitive"] as? Bool == true { parts.append("(sensitive)") }
            if item["submits"] as? Bool == true { parts.append("(submits)") }
            if item["offscreen"] as? Bool == true { parts.append("(offscreen)") }
            lines.append(parts.joined(separator: " "))
        }
        lines.append("Text:")
        lines.append(page["text"] as? String ?? "")
        return lines.joined(separator: "\n")
    }
}
