import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject private var tasks: TaskCenter
    @EnvironmentObject private var chat: ChatEngine
    @EnvironmentObject private var shortcutBridge: ShortcutBridge
    @EnvironmentObject private var browser: BrowserController
    @State private var newShortcut = ""
    @State private var newShortcutNote = ""
    @State private var githubToken = Keychain.string(for: GitHubClient.tokenAccount) ?? ""
    @State private var githubStatus: String?
    @State private var apiKey = Keychain.string(for: AnthropicClient.keyAccount) ?? ""
    @State private var baseURL = UserDefaults.standard.string(forKey: AnthropicClient.baseURLKey) ?? ""
    @AppStorage(BrowserConfirm.key) private var confirm = BrowserConfirm.risky.rawValue
    @AppStorage(ChatProtocol.key) private var chatProtocol = ChatProtocol.auto.rawValue
    @State private var loadingModels = false
    @AppStorage(ContextLimit.key) private var contextLimit = ContextLimit.k128.rawValue
    @State private var editing: Server?
    @State private var copied = false
    @State private var crash = CrashLog.last
    @State private var managingBots = false
    @AppStorage(TaskNotifier.enabledKey) private var notifyTasks = false
    @State private var notifyNote: String?
    @AppStorage(DockSettings.browserBlurKey) private var blurOverBrowser = true

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    Text(L.t("设置", "Settings")).font(Theme.display(34)).kerning(-0.6).padding(.top, 12)

                    section("Anthropic API") {
                        SecureField("sk-ant-…", text: $apiKey).textInputAutocapitalization(.never).autocorrectionDisabled().fieldStyle()
                        TextField(L.t("接口地址（可选，默认 api.anthropic.com）", "Base URL (optional, default api.anthropic.com)"), text: $baseURL)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().fieldStyle()
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L.t("模型", "Model")).font(Theme.text(12.5)).foregroundStyle(Theme.haze)
                            TextField(L.t("模型名，比如 claude-sonnet-…", "Model name, e.g. claude-sonnet-…"), text: $chat.model)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().font(Theme.mono(14)).fieldStyle()
                            if !chat.models.isEmpty {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack {
                                        ForEach(chat.models) { m in
                                            Button(m.name) { chat.model = m.id }.buttonStyle(PillButtonStyle(filled: chat.model == m.id))
                                        }
                                    }
                                }
                            }
                            Button(loadingModels ? L.t("获取中…", "Loading…") : L.t("刷新模型列表", "Refresh model list")) {
                                Keychain.setString(apiKey, for: AnthropicClient.keyAccount)
                                let trimmed = baseURL.trimmingCharacters(in: .whitespaces)
                                UserDefaults.standard.set(trimmed.isEmpty ? nil : trimmed, forKey: AnthropicClient.baseURLKey)
                                loadingModels = true
                                Task { await chat.loadModels(); loadingModels = false }
                            }
                            .buttonStyle(PillButtonStyle())
                            .disabled(loadingModels)
                            if !chat.models.isEmpty {
                                Text(L.t("共 \(chat.models.count) 个模型", "\(chat.models.count) models")).font(Theme.text(12)).foregroundStyle(Theme.haze)
                            } else if let error = chat.modelsError {
                                Text(L.t("拿不到模型列表：", "Couldn't fetch the model list: ") + error +
                                     L.t("。可以直接在上面填模型名。", ". You can type the model name above."))
                                    .font(Theme.text(12.5)).foregroundStyle(Theme.orange).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Button(L.t("保存", "Save")) {
                            chat.model = chat.model.trimmingCharacters(in: .whitespacesAndNewlines)
                            Keychain.setString(apiKey, for: AnthropicClient.keyAccount)
                            let trimmed = baseURL.trimmingCharacters(in: .whitespaces)
                            UserDefaults.standard.set(trimmed.isEmpty ? nil : trimmed, forKey: AnthropicClient.baseURLKey)
                            Task { await chat.loadModels() }
                        }
                        .buttonStyle(PillButtonStyle(filled: true))
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L.t("接口格式", "API format")).font(Theme.text(12.5)).foregroundStyle(Theme.haze)
                            HStack { ForEach(ChatProtocol.allCases) { p in Button(p.title) { chatProtocol = p.rawValue }.buttonStyle(PillButtonStyle(filled: chatProtocol == p.rawValue)) } }
                            Text(L.t("自动：名字带 claude 的模型走 Claude 格式（/v1/messages），其他模型走 OpenAI 格式（/v1/chat/completions）。现在用的是：",
                                     "Auto: models with claude in the name use the Claude format (/v1/messages); others use the OpenAI format (/v1/chat/completions). Now using: ")
                                 + (ChatProtocol(rawValue: chatProtocol) ?? .auto).resolved(for: chat.model).title)
                                .font(Theme.text(12.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                        }
                        Text(L.t("Key 只存在这台手机的钥匙串里。对话直接从手机发给 Anthropic，按用量计费。",
                                 "The key stays in this phone's Keychain. Chats go from the phone straight to Anthropic and are billed per use."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze)
                    }

                    section(L.t("上下文", "Context")) {
                        HStack { ForEach(ContextLimit.allCases) { c in Button(c.title) { contextLimit = c.rawValue }.buttonStyle(PillButtonStyle(filled: contextLimit == c.rawValue)) } }
                        Text(L.t("模型的上下文上限。对话用到 60% 时，较早的内容会自动压缩成摘要，最近两轮保留原文；旧的网页读取结果会自动缩短。手机上仍能看到完整记录。",
                                 "The model's context window. At 60%, older messages are summarized automatically and the last two exchanges stay verbatim; old page reads are shortened. The full history stays visible on the phone."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                    }

                    section("Bot") {
                        Text(L.t("Bot 是对话的预设：提示词、模型、温度和能用的工具。新对话按住右上角的按钮可以选 Bot，直接点就用“默认助手”。",
                                 "Bots are chat presets: instructions, model, temperature and which tools they may use. Hold the new-chat button to pick one; a plain tap uses Assistant."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                        Button(L.t("管理 Bot（\(chat.bots.count) 个）", "Manage bots (\(chat.bots.count))")) { managingBots = true }
                            .buttonStyle(PillButtonStyle())
                    }

                    section(L.t("快捷指令", "Shortcuts")) {
                        Text(L.t("AI 可以运行这里列出的快捷指令来操作手机（发消息、提醒、闹钟、家庭、别的 App 的动作）。先在“快捷指令”App 里建好，再把名字原样填在这里。每次运行都会先问你。",
                                 "The assistant can run the shortcuts listed here to act on the phone (messages, reminders, alarms, Home, other apps' actions). Create them in the Shortcuts app first, then add their exact names here. Each run asks you first."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                        ForEach(shortcutBridge.shortcuts) { item in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name).font(Theme.text(14.5, .medium))
                                    if !item.note.isEmpty { Text(item.note).font(Theme.text(12)).foregroundStyle(Theme.haze) }
                                }
                                Spacer()
                                Button { shortcutBridge.shortcuts.removeAll { $0.id == item.id } } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.plain).foregroundStyle(Theme.haze)
                            }
                        }
                        TextField(L.t("快捷指令名字", "Shortcut name"), text: $newShortcut).fieldStyle()
                        TextField(L.t("用途和输入（可选，给 AI 看），比如：记账，输入“项目 金额”", "What it does and its input (optional, for the AI)"), text: $newShortcutNote).fieldStyle()
                        Button(L.t("添加", "Add")) {
                            let name = newShortcut.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !name.isEmpty else { return }
                            shortcutBridge.shortcuts.append(ShortcutInfo(name: name, note: newShortcutNote.trimmingCharacters(in: .whitespacesAndNewlines)))
                            newShortcut = ""; newShortcutNote = ""
                        }
                        .buttonStyle(PillButtonStyle())
                    }

                    section("GitHub") {
                        SecureField(L.t("Personal access token（github_pat_…）", "Personal access token (github_pat_…)"), text: $githubToken)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().fieldStyle()
                        HStack {
                            Button(L.t("保存并测试", "Save and test")) {
                                Keychain.setString(githubToken, for: GitHubClient.tokenAccount)
                                Task {
                                    guard let client = GitHubClient() else { githubStatus = L.t("已断开", "Disconnected"); return }
                                    do {
                                        let list = try await client.listRepos()
                                        githubStatus = L.t("已连接，能看到 \(list.split(separator: "\n").count) 个仓库", "Connected; \(list.split(separator: "\n").count) repositories visible")
                                    } catch { githubStatus = error.localizedDescription }
                                }
                            }
                            .buttonStyle(PillButtonStyle(filled: true))
                            if !githubToken.isEmpty {
                                Button(L.t("断开", "Disconnect")) {
                                    githubToken = ""; Keychain.setString(nil, for: GitHubClient.tokenAccount); githubStatus = nil
                                }
                                .buttonStyle(PillButtonStyle())
                            }
                        }
                        if let githubStatus { Text(githubStatus).font(Theme.text(12.5)).foregroundStyle(Theme.haze) }
                        Text(L.t("在 github.com → Settings → Developer settings → Fine-grained tokens 生成，只勾你想让 AI 碰的仓库，权限给 Contents 和 Pull requests 的读写。Token 只存在这台手机的钥匙串里。AI 能看代码、建分支、提交、开 PR；要运行代码还是用 VPS。",
                                 "Create one at github.com → Settings → Developer settings → Fine-grained tokens. Pick only the repositories the AI may touch and give Contents and Pull requests read/write. The token stays in this phone's Keychain. The AI can read code, create branches, commit and open pull requests; running code still happens on the VPS."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                    }

                    section(L.t("浏览器操作前确认", "Confirm browser actions")) {
                        HStack { ForEach(BrowserConfirm.allCases) { c in Button(c.title) { confirm = c.rawValue }.buttonStyle(PillButtonStyle(filled: confirm == c.rawValue)) } }
                        Text(L.t("密码和支付输入框不管怎么设，都不会替你填。", "Password and payment fields are never filled for you, whatever this is set to."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze)
                    }

                    section(L.t("浏览器广告", "Browser ads")) {
                        Toggle(L.t("拦截广告和追踪", "Block ads and trackers"), isOn: $browser.blocksAds)
                            .font(Theme.text(14.5)).tint(Theme.ink)
                        Toggle(L.t("浏览器页的底栏用毛玻璃", "Frosted dock over web pages"), isOn: $blurOverBrowser)
                            .font(Theme.text(14.5)).tint(Theme.ink)
                        Text(L.t("拦截常见广告和追踪网站的请求，页面本身不受影响。人机验证页面不会被拦。无痕模式在浏览器里的眼睛图标上打开，关掉后它的 Cookie 和登录都会丢弃。如果打开浏览器时 App 闪退，先关掉毛玻璃底栏试试。",
                                 "Blocks requests to common ad and tracking sites; the pages themselves are unchanged. Human-check pages are never blocked. Incognito is the eye icon in the browser; leaving it discards its cookies and sign-ins. If the app crashes when you open the browser, try turning off the frosted dock."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                    }

                    section(L.t("通知", "Notifications")) {
                        Toggle(L.t("任务完成或等你确认时通知我", "Notify me when a task ends or needs me"), isOn: Binding(get: { notifyTasks }, set: { on in
                            guard on else { notifyTasks = false; notifyNote = nil; return }
                            Task {
                                let allowed = await TaskNotifier.requestPermission()
                                notifyTasks = allowed
                                notifyNote = allowed ? nil : L.t("没有通知权限。到 iPhone 的“设置 → 通知 → CoCode”里打开。",
                                                                 "Notifications aren't allowed. Turn them on in iPhone Settings → Notifications → CoCode.")
                                if allowed { TaskNotifier.schedule() }
                            }
                        }))
                        .font(Theme.text(14.5)).tint(Theme.ink)
                        if let notifyNote {
                            Text(notifyNote).font(Theme.text(12.5)).foregroundStyle(Theme.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        Text(L.t("CoCode 关着的时候，iOS 会不定时叫醒它，检查当前服务器上的任务，最快 15 分钟一次。不是实时的：手机在省电、或者你很少打开 CoCode 时，间隔会更长。",
                                 "While CoCode is closed, iOS wakes it now and then to check the current server's tasks, at most every 15 minutes. It isn't instant: in Low Power Mode, or if you rarely open CoCode, checks come less often."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                    }

                    section(L.t("服务器", "Servers")) {
                        ForEach(tasks.servers) { server in
                            Button { editing = server } label: {
                                Card {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(server.label).font(Theme.display(16))
                                            Text("\(server.user)@\(server.host):\(String(server.port))").font(Theme.mono(12)).foregroundStyle(Theme.haze)
                                        }
                                        Spacer()
                                        if server.id == tasks.currentServerID { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        Button(L.t("添加服务器", "Add server")) { editing = Server(name: "", host: "", user: "") }
                            .buttonStyle(PillButtonStyle())
                    }

                    section(L.t("这台手机的 SSH 公钥", "This phone's SSH public key")) {
                        Text(SSHKeys.publicKeyLine).font(Theme.mono(11.5)).foregroundStyle(Theme.haze).textSelection(.enabled)
                        Button(copied ? L.t("已复制", "Copied") : L.t("复制公钥", "Copy public key")) {
                            UIPasteboard.general.string = SSHKeys.publicKeyLine
                            copied = true
                        }
                        .buttonStyle(PillButtonStyle())
                        Text(L.t("在 VPS 上运行：echo '粘贴的公钥' >> ~/.ssh/authorized_keys", "On the VPS run: echo 'pasted key' >> ~/.ssh/authorized_keys"))
                            .font(Theme.mono(12)).foregroundStyle(Theme.haze)
                    }

                    section(L.t("用我的 Mac 浏览器", "Use my Mac's browser")) {
                        Text(L.t("""
                        让 VPS 上的任务操作你 Mac 上的 Chrome：
                        1. 在 Mac 上下载 mac/cocode-mac-bridge.sh（在 CoCode 的 GitHub 仓库里）。
                        2. 终端里运行：bash cocode-mac-bridge.sh 用户名@你的VPS
                        3. 它会打开一个单独的“CoCode”Chrome 窗口。需要登录的网站在这个窗口里登录一次。
                        4. 新任务里浏览器选“我的 Mac”。脚本开着的时候才能用。
                        """, """
                        Lets VPS tasks drive Chrome on your Mac:
                        1. On the Mac, download mac/cocode-mac-bridge.sh from CoCode's GitHub repository.
                        2. In Terminal run: bash cocode-mac-bridge.sh user@your-vps
                        3. It opens a separate "CoCode" Chrome window. Sign in to the sites you need there once.
                        4. Pick "My Mac" as the browser for a new task. Works while the script runs.
                        """))
                        .font(Theme.text(13.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                    }

                    if let crash {
                        section(L.t("上次闪退", "Last crash")) {
                            Text(crash).font(Theme.mono(10.5)).foregroundStyle(Theme.haze).textSelection(.enabled).lineLimit(30)
                            HStack {
                                Button(L.t("复制", "Copy")) { UIPasteboard.general.string = crash }.buttonStyle(PillButtonStyle(filled: true))
                                Button(L.t("清除", "Clear")) { CrashLog.clear(); self.crash = nil }.buttonStyle(PillButtonStyle())
                            }
                        }
                    }

                    section(L.t("关于", "About")) {
                        Text(L.t("CoCode 是开源的。对话、密钥和服务器信息只存在这台手机上，没有统计脚本。",
                                 "CoCode is open source. Chats, keys and server details stay on this phone; there's no analytics."))
                            .font(Theme.text(13)).foregroundStyle(Theme.haze)
                        Link("github.com/hornetchan-art/CoCode", destination: URL(string: "https://github.com/hornetchan-art/CoCode")!)
                            .font(Theme.text(13))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, 28)
            }
            .pageStyle()
            .sheet(item: $editing) { server in ServerEditor(server: server) }
            .sheet(isPresented: $managingBots) { BotList() }
            .tabDock()
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(Theme.display(17))
            content()
        }
    }
}
