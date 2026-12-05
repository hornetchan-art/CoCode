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
                let where_ = tasks.currentServer.map { "\($0.user)@\($0.host)" } ?? "VPS"
                guard await ask(ApprovalPrompt(title: L.t("在 \(where_) 上运行命令", "Run a command on \(where_)"), detail: command,
                                               warning: nil, alwaysKey: "vps_run_command")) else { return declined() }
                browser.activity = L.t("在 VPS 上运行命令", "Running on the VPS")
                defer { browser.activity = nil }
                let (code, output) = try await tasks.shell(command, timeoutSeconds: timeout)
                var text = output
                if text.count > 12000 {
                    text = String(text.prefix(4000)) + "\n…[\(text.count - 10000) characters cut]…\n" + String(text.suffix(6000))
                }
                let note = code == 124 ? " (timed out after \(timeout) s)" : ""
                return (.string("exit \(code)\(note)\n\(text)"), code != 0)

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
                let id = try await tasks.start(folder: folder, prompt: prompt, mode: mode, browser: browserChoice)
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

    private func github() throws -> GitHubClient {
        guard let client = GitHubClient() else {
            throw GitHubClient.Failure(message: "GitHub isn't connected. Ask the user to add a token in Settings → GitHub.")
        }
        return client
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
