import Foundation

/// A VPS the app logs in to over SSH.
struct Server: Codable, Identifiable, Hashable {
    enum Auth: String, Codable, CaseIterable {
        /// The app's own Ed25519 key (recommended).
        case key
        /// Password, stored in the Keychain.
        case password
        /// A private key file the user imported (.pem, id_ed25519), stored in the Keychain.
        case imported
    }

    var id = UUID()
    var name: String
    var host: String
    var port: Int = 22
    var user: String
    var auth: Auth = .key
    /// Host key seen on first connect (`ssh-ed25519 AAAA…`). Later connects
    /// must present the same key, like ~/.ssh/known_hosts.
    var hostKey: String?
    /// Folders recently used for tasks, newest first.
    var recentFolders: [String] = []

    var passwordAccount: String { "password-\(id.uuidString)" }

    var label: String { name.isEmpty ? "\(user)@\(host)" : name }

    /// Recent folders usable by this login: root's home is off limits to others.
    var usableFolders: [String] {
        user == "root" ? recentFolders : recentFolders.filter { !($0 == "/root" || $0.hasPrefix("/root/")) }
    }

    mutating func remember(folder: String) {
        recentFolders.removeAll { $0 == folder }
        recentFolders.insert(folder, at: 0)
        if recentFolders.count > 8 { recentFolders.removeLast(recentFolders.count - 8) }
    }
}

/// How much a VPS task may do without asking. Raw values match cocode-run.
enum TaskMode: String, Codable, CaseIterable, Identifiable {
    case plan, ask, edits, auto
    var id: String { rawValue }

    var title: String {
        switch self {
        case .plan: return L.t("只出方案", "Plan only")
        case .ask: return L.t("每步确认", "Ask first")
        case .edits: return L.t("可改文件", "Edit files")
        case .auto: return L.t("全部放行", "Allow all")
        }
    }

    var hint: String {
        switch self {
        case .plan: return L.t("只读代码、给出方案，不改任何东西。", "Reads and proposes a plan. Changes nothing.")
        case .ask: return L.t("改文件、跑命令前都在手机上问你。", "Asks on your phone before editing files or running commands.")
        case .edits: return L.t("直接改文件；跑命令、用网络前问你。", "Edits files freely; asks before commands and network use.")
        case .auto: return L.t("什么都不问。只在你信得过的目录里用。", "Never asks. Only use it on folders you can afford to lose.")
        }
    }
}

/// Which browser a VPS task can use. Raw values match cocode-run.
enum TaskBrowser: String, Codable, CaseIterable, Identifiable {
    case none, vps, mac
    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return L.t("不用浏览器", "No browser")
        case .vps: return L.t("VPS 浏览器", "VPS browser")
        case .mac: return L.t("我的 Mac", "My Mac")
        }
    }
}

/// How hard Claude Code thinks (claude --effort). Empty raw value: Claude Code's default.
enum TaskEffort: String, CaseIterable, Identifiable {
    case standard = "", low, medium, high, xhigh, max
    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return L.t("默认", "Default")
        case .low: return L.t("低", "Low")
        case .medium: return L.t("中", "Medium")
        case .high: return L.t("高", "High")
        case .xhigh: return L.t("很高", "X-high")
        case .max: return L.t("最高", "Max")
        }
    }

    /// The value cocode-run takes; nil for the default.
    var value: String? { rawValue.isEmpty ? nil : rawValue }
}

/// A task as `cocode-run list` / `poll` reports it.
struct TaskSummary: Codable, Identifiable, Hashable {
    var id: String
    var title: String?
    var cwd: String?
    var mode: String?
    var browser: String?
    var status: String
    var created: Double?
    var updated: Double?
    var sessionId: String?
    var costUsd: Double?
    var exitCode: Int?
    var effort: String?
    /// The task's --model; nil is the server default.
    var model: String?
    /// The running Claude Code takes new messages (cocode-run 4+); nil from older servers.
    var accepting: Bool?

    var isActive: Bool { status == "running" || status == "waiting" }

    var statusText: String {
        switch status {
        case "running": return L.t("运行中", "Running")
        case "waiting": return L.t("等你确认", "Needs you")
        case "done": return L.t("完成", "Done")
        case "stopped": return L.t("已停止", "Stopped")
        case "failed": return L.t("失败", "Failed")
        default: return status
        }
    }

    var updatedDate: Date? { (updated ?? created).map { Date(timeIntervalSince1970: $0) } }
}

/// A tool call waiting for the user's answer.
struct ApprovalRequest: Codable, Identifiable, Hashable {
    var id: String
    var tool: String
    var input: JSONValue
    var time: Double?
}

/// Reply of `cocode-run poll`.
struct PollResult: Codable {
    var id: String
    var title: String?
    var cwd: String?
    var mode: String?
    var browser: String?
    var status: String
    var created: Double?
    var updated: Double?
    var sessionId: String?
    var costUsd: Double?
    var exitCode: Int?
    var effort: String?
    var model: String?
    var accepting: Bool?
    var approvals: [ApprovalRequest]
    var offset: Int
    var more: Bool
    var events: String
    /// Where `events` begin when the poll asked for the newest part only (cocode-run 6+).
    var start: Int?

    var summary: TaskSummary {
        TaskSummary(id: id, title: title, cwd: cwd, mode: mode, browser: browser, status: status,
                    created: created, updated: updated, sessionId: sessionId, costUsd: costUsd, exitCode: exitCode,
                    effort: effort, model: model, accepting: accepting)
    }
}

/// Reply of `cocode-run version`.
struct ServerCheck: Codable {
    var version: Int
    var claude: String?
    var claudeVersion: String?
    var node: String?
    var nodeVersion: String?
    var npx: String?
    var apiKey: Bool
    var baseUrl: String?
    var model: String?
    var root: Bool
    var home: String
    var macBridge: Bool
}

struct FolderListing: Codable {
    var path: String
    var parent: String
    var dirs: [String]
    var git: Bool
}
