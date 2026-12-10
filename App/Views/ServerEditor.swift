import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Add or edit a server; test the connection and install CoCode on it.
struct ServerEditor: View {
    @EnvironmentObject private var tasks: TaskCenter
    @EnvironmentObject private var chat: ChatEngine
    @Environment(\.dismiss) private var dismiss
    @State var server: Server
    @State private var password = ""
    @State private var keyText = ""
    @State private var keyPassphrase = ""
    @State private var importingKey = false
    @State private var keyStatus: String?
    @State private var status: String?
    @State private var output: String?
    @State private var working = false
    @State private var claudeModel = ""
    @State private var steps: [SetupStep] = []
    @State private var installLog: String?

    var isNew: Bool { !tasks.servers.contains { $0.id == server.id } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    field(L.t("名字（可选）", "Name (optional)"), text: $server.name)
                    field(L.t("地址", "Host"), text: $server.host, keyboard: .URL)
                    field(L.t("端口", "Port"), text: Binding(get: { String(server.port) }, set: { server.port = Int($0) ?? 22 }), keyboard: .numberPad)
                    field(L.t("用户名", "User"), text: $server.user)
                    HStack {
                        Button(L.t("用 SSH 密钥", "SSH key")) { server.auth = .key }.buttonStyle(PillButtonStyle(filled: server.auth == .key))
                        Button(L.t("用密码", "Password")) { server.auth = .password }.buttonStyle(PillButtonStyle(filled: server.auth == .password))
                        Button(L.t("导入私钥", "Import key")) { server.auth = .imported }.buttonStyle(PillButtonStyle(filled: server.auth == .imported))
                    }
                    if server.auth == .password {
                        SecureField(L.t("密码（存在钥匙串里）", "Password (kept in the Keychain)"), text: $password).fieldStyle()
                    } else if server.auth == .imported {
                        importedKeySection
                    } else {
                        Text(L.t("先把“设置”里的公钥加到服务器的 ~/.ssh/authorized_keys。", "Add the public key from Settings to ~/.ssh/authorized_keys on the server first."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze)
                    }
                    if let key = currentHostKey {
                        Text(L.t("主机密钥：", "Host key: ") + SSHKeys.fingerprint(openSSHLine: key)).font(Theme.mono(11.5)).foregroundStyle(Theme.haze)
                        Button(L.t("忘记主机密钥", "Forget host key")) { tasks.forgetHostKey(server.id); server.hostKey = nil }
                            .buttonStyle(PillButtonStyle())
                    }
                    Button {
                        Task { await setup() }
                    } label: {
                        Text(working ? L.t("设置中…", "Setting up…") : L.t("一键设置", "Set up"))
                            .font(Theme.display(16)).frame(maxWidth: .infinity).frame(height: 46)
                            .foregroundStyle(Theme.page).background(Capsule().fill(Theme.ink))
                    }
                    .buttonStyle(.plain)
                    .disabled(working || server.host.isEmpty || server.user.isEmpty)
                    Text(L.t("连上服务器 → 没装就装 Claude Code 和 Node 24（在服务器后台装，关掉 App 也会继续）→ 把 App 的接口地址和 Key 配给 Claude Code → 检查一遍。",
                             "Connects → installs Claude Code and Node 24 if missing (runs in the background on the server, keeps going if you close the app) → gives Claude Code the app's base URL and key → checks everything."))
                        .font(Theme.text(12)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                    if !steps.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(steps) { step in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: step.icon).foregroundStyle(step.color).frame(width: 16)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(step.title).font(Theme.text(14, .medium))
                                        if let detail = step.detail {
                                            Text(detail).font(Theme.text(12.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.wash))
                    }
                    if let installLog, !installLog.isEmpty {
                        ScrollView {
                            Text(installLog).font(Theme.mono(10.5)).foregroundStyle(Theme.haze).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 180)
                        .defaultScrollAnchor(.bottom)
                    }
                    DisclosureGroup(L.t("单独操作", "Individual steps")) {
                        HStack {
                            Button(L.t("测试连接", "Test connection")) { Task { await test() } }.buttonStyle(PillButtonStyle())
                            Button(L.t("在服务器上安装", "Install on server")) { Task { await install() } }.buttonStyle(PillButtonStyle())
                        }
                        .disabled(working || server.host.isEmpty || server.user.isEmpty)
                        .padding(.top, 6)
                    }
                    .font(Theme.text(13)).tint(Theme.haze)
                    if working { ProgressView().tint(Theme.ink) }
                    if let status { Text(status).font(Theme.text(13.5)).fixedSize(horizontal: false, vertical: true) }
                    if let output {
                        ScrollView(.horizontal) {
                            Text(output).font(Theme.mono(11)).foregroundStyle(Theme.haze).textSelection(.enabled)
                        }
                        .frame(maxHeight: 260)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L.t("服务器上的 Claude Code 用哪个 Key", "Which key Claude Code on the server uses")).font(Theme.display(15))
                        Text(L.t("可以直接用 App 里填的接口地址和 Key（存到服务器的 ~/.cocode/env，权限 600，只给 CoCode 启动的任务用）。也可以用 Claude 订阅：清除后在服务器上运行一次 claude 登录。",
                                 "Use the base URL and key from this app (saved to ~/.cocode/env on the server, mode 600, used only by tasks CoCode starts). Or use a Claude subscription: clear them and run claude once on the server to sign in."))
                            .font(Theme.text(12.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
                        TextField(L.t("默认模型（可选，空着就自动从网关的列表里挑 claude 模型）", "Default model (optional; empty picks a claude model from the gateway's list)"), text: $claudeModel)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().font(Theme.mono(13)).fieldStyle()
                        HStack {
                            Button(L.t("用 App 的 Key", "Use the app's key")) { Task { await useAppKey() } }
                                .buttonStyle(PillButtonStyle(filled: true))
                            Button(L.t("清除，改用订阅", "Clear, use subscription")) { Task { await clearKey() } }
                                .buttonStyle(PillButtonStyle())
                        }
                        .disabled(working || server.host.isEmpty || server.user.isEmpty)
                    }
                    .padding(.top, 8)
                    Text(L.t("安装也可以自己在服务器上跑：", "Or install it yourself on the server:")).font(Theme.text(12.5)).foregroundStyle(Theme.haze)
                    Text(RemoteRunner.installCommand).font(Theme.mono(11)).foregroundStyle(Theme.haze).textSelection(.enabled)
                    if !isNew {
                        Button(L.t("删除这台服务器", "Delete this server"), role: .destructive) {
                            if let saved = tasks.servers.first(where: { $0.id == server.id }) { tasks.delete(saved) }
                            dismiss()
                        }
                        .buttonStyle(PillButtonStyle())
                        .padding(.top, 12)
                    }
                }
                .padding(20)
            }
            .pageStyle()
            .navigationTitle(isNew ? L.t("添加服务器", "Add server") : server.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L.t("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L.t("保存", "Save")) { persist(); dismiss() }.disabled(server.host.isEmpty || server.user.isEmpty)
                }
            }
        }
    }

    /// A .pem / id_ed25519 file, picked or pasted. Checked before it's saved.
    @ViewBuilder
    private var importedKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let saved = try? ImportedKey.load(for: server.id) {
                Text(L.t("已导入 ", "Imported ") + ImportedKey.typeName(saved) + " · "
                     + SSHKeys.fingerprint(openSSHLine: ImportedKey.publicKeyLine(saved)))
                    .font(Theme.mono(11.5)).foregroundStyle(Theme.haze)
            }
            Button(L.t("选择密钥文件", "Choose key file")) { importingKey = true }.buttonStyle(PillButtonStyle())
            TextField(L.t("或者粘贴私钥（-----BEGIN … PRIVATE KEY-----）", "Or paste the private key (-----BEGIN … PRIVATE KEY-----)"),
                      text: $keyText, axis: .vertical)
                .lineLimit(2 ... 6).font(Theme.mono(11)).textInputAutocapitalization(.never).autocorrectionDisabled().fieldStyle()
            SecureField(L.t("密钥密码（没有就空着）", "Key passphrase (leave empty if none)"), text: $keyPassphrase).fieldStyle()
            Button(L.t("保存这把密钥", "Save this key")) { saveKey(keyText) }
                .buttonStyle(PillButtonStyle(filled: true)).disabled(keyText.isEmpty)
            if let keyStatus { Text(keyStatus).font(Theme.text(12.5)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true) }
            Text(L.t("支持 Ed25519 和 ECDSA；RSA 不支持。私钥只存在这台手机的钥匙串里。对应的公钥要在服务器的 ~/.ssh/authorized_keys 里。",
                     "Ed25519 and ECDSA work; RSA doesn't. The key stays in this phone's Keychain. Its public half must be in ~/.ssh/authorized_keys on the server."))
                .font(Theme.text(12)).foregroundStyle(Theme.haze).fixedSize(horizontal: false, vertical: true)
        }
        .fileImporter(isPresented: $importingKey, allowedContentTypes: [.item]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: url)
                guard data.count < 64 * 1024, let text = String(data: data, encoding: .utf8) else {
                    keyStatus = L.t("这不是文本格式的私钥文件。", "That isn't a text private key file.")
                    return
                }
                saveKey(text)
            } catch {
                keyStatus = error.localizedDescription
            }
        }
    }

    private func saveKey(_ text: String) {
        do {
            let key = try ImportedKey.parse(text, passphrase: keyPassphrase)
            Keychain.setString(text, for: ImportedKey.keyAccount(server.id))
            Keychain.setString(keyPassphrase.isEmpty ? nil : keyPassphrase, for: ImportedKey.passphraseAccount(server.id))
            tasks.resetConnection(server.id)
            keyText = ""
            keyStatus = L.t("已保存 \(ImportedKey.typeName(key))。公钥：\n", "Saved \(ImportedKey.typeName(key)). Public key:\n") + ImportedKey.publicKeyLine(key)
        } catch {
            keyStatus = error.localizedDescription
        }
    }

    private var currentHostKey: String? {
        tasks.servers.first { $0.id == server.id }?.hostKey ?? server.hostKey
    }

    private func persist() {
        server.host = server.host.trimmingCharacters(in: .whitespaces)
        server.user = server.user.trimmingCharacters(in: .whitespaces)
        if let saved = tasks.servers.first(where: { $0.id == server.id }) { server.hostKey = saved.hostKey }
        if server.auth == .password, !password.isEmpty { Keychain.setString(password, for: server.passwordAccount) }
        tasks.save(server)
    }

    private func test() async {
        persist()
        working = true
        defer { working = false }
        output = nil
        do {
            let check = try await tasks.check(server)
            status = describe(check)
        } catch {
            status = error.localizedDescription
        }
    }

    private func describe(_ check: ServerCheck) -> String {
            var lines: [String] = [L.t("连接成功。", "Connected.")]
            if check.version < RemoteRunner.requiredVersion {
                lines.append(L.t("CoCode 脚本是旧版（\(check.version)），点“一键设置”会自动更新。", "CoCode's scripts are old (v\(check.version)); Set up updates them."))
            }
            lines.append(check.claude != nil ? "Claude Code: \(check.claudeVersion ?? "✓")" : L.t("没找到 Claude Code，点“在服务器上安装”。", "Claude Code not found; tap Install on server."))
            if check.apiKey {
                lines.append(L.t("Claude Code 用 Key：\(check.baseUrl ?? "api.anthropic.com")", "Claude Code uses a key: \(check.baseUrl ?? "api.anthropic.com")")
                    + (check.model.map { " · \($0)" } ?? ""))
            } else {
                lines.append(L.t("Claude Code 没配 Key：用订阅登录过就没问题，否则点下面的“用 App 的 Key”。", "No key set for Claude Code: fine if you signed in with a subscription, otherwise tap “Use the app's key” below."))
            }
            let major = Int((check.nodeVersion ?? "").dropFirst().split(separator: ".").first ?? "") ?? 0
            if check.npx == nil {
                lines.append(L.t("Node.js：没有（浏览器功能不可用，点“在服务器上安装”装 Node 24）", "Node.js: missing (no browser features; Install on server adds Node 24)"))
            } else if major < 24 {
                lines.append(L.t("Node.js \(check.nodeVersion ?? "")：太旧，点“在服务器上安装”升级到 24", "Node.js \(check.nodeVersion ?? ""): too old; Install on server upgrades it to 24"))
            } else {
                lines.append("Node.js \(check.nodeVersion ?? "")" + L.t("（浏览器功能可用）", " (browser features available)"))
            }
            if check.root { lines.append(L.t("你在用 root 登录：“全部放行”模式会被 Claude Code 拒绝，建议另建一个普通用户。", "You're logged in as root: Claude Code refuses Allow all mode; a regular user is better.")) }
            lines.append(check.macBridge ? L.t("Mac 浏览器桥接：已连上", "Mac bridge: connected") : L.t("Mac 浏览器桥接：没开", "Mac bridge: not running"))
            return lines.joined(separator: "\n")
    }

    /// Starts (or rejoins) the background installer and follows its log. Returns the exit code.
    /// -2 means it stopped making progress.
    private func runInstall(systemOnly: Bool = false) async throws -> Int {
        try await tasks.startInstall(on: server, systemOnly: systemOnly)
        var lastLog = ""
        var lastChange = Date()
        while true {
            try await Task.sleep(nanoseconds: 2_500_000_000)
            let progress: RemoteRunner.InstallProgress
            do {
                progress = try await tasks.installProgress(on: server)
            } catch {
                // The app was suspended or the network blinked; the install continues on the server.
                continue
            }
            installLog = progress.log
            if !progress.running {
                return progress.exitCode ?? -1
            }
            if progress.log != lastLog {
                lastLog = progress.log
                lastChange = Date()
            } else if Date().timeIntervalSince(lastChange) > 20 * 60 {
                // The installer's own steps time out sooner; this is a last resort.
                return -2
            }
        }
    }

    private func set(_ index: Int, _ state: SetupStep.State, _ detail: String? = nil) {
        guard steps.indices.contains(index) else { return }
        steps[index].state = state
        steps[index].detail = detail
    }

    private func step(_ title: String) -> Int {
        steps.append(SetupStep(title: title))
        return steps.count - 1
    }

    private static let regularUser = "cocode"

    private func setup() async {
        persist()
        working = true
        status = nil
        installLog = nil
        steps = []
        let background = UIApplication.shared.beginBackgroundTask(withName: "CoCode setup", expirationHandler: nil)
        defer {
            working = false
            UIApplication.shared.endBackgroundTask(background)
        }

        var i = step(L.t("连接服务器", "Connect"))
        set(i, .running)
        do {
            try await tasks.ping(server)
            set(i, .done, "\(server.user)@\(server.host)")
        } catch {
            set(i, .failed, error.localizedDescription)
            return
        }

        // Logged in as root: install the system parts (Node, Chrome) as root, then
        // move to a regular user, because Claude Code refuses "allow everything" as root.
        if server.user == "root" {
            i = step(L.t("用 root 安装系统组件（Node 24、Chrome）", "Install system parts as root (Node 24, Chrome)"))
            guard await installStep(i, skipIfReady: false, systemOnly: true) else { return }

            i = step(L.t("创建普通用户 \(Self.regularUser)", "Create regular user \(Self.regularUser)"))
            set(i, .running)
            do {
                try await tasks.createUser(on: server, name: Self.regularUser)
                // Still root here: let the new user's sudo go through this phone.
                let sudoStep = step(L.t("sudo 改成手机确认", "Make sudo ask this phone"))
                set(sudoStep, .running)
                var phoneSudo = false
                do {
                    let warnings = try await tasks.installSudoApproval(on: server, user: Self.regularUser)
                    phoneSudo = true
                    set(sudoStep, .done, ([L.t("任务里每条 sudo 命令都要你在手机上点“允许”才会执行。", "Every sudo command in a task runs only after you tap Allow on this phone.")]
                                          + warnings).joined(separator: "\n"))
                } catch {
                    // Not fatal: without it the user simply has no sudo.
                    set(sudoStep, .failed, error.localizedDescription + "\n" + L.t("\(Self.regularUser) 不会有 sudo。", "\(Self.regularUser) won't have sudo."))
                }
                // Same host and host key; log in as the new user with this phone's key from now on.
                server.user = Self.regularUser
                server.auth = .key
                if let saved = tasks.servers.first(where: { $0.id == server.id }) { server.hostKey = saved.hostKey }
                tasks.save(server)
                try await tasks.ping(server)
                set(i, .done, phoneSudo
                    ? L.t("以后用 \(Self.regularUser) + 这台手机的密钥登录（sudo 要手机确认）。任务的目录在 /home/\(Self.regularUser)。",
                          "From now on this server logs in as \(Self.regularUser) with this phone's key (sudo asks this phone). Task folders live in /home/\(Self.regularUser).")
                    : L.t("以后用 \(Self.regularUser) + 这台手机的密钥登录（没有 sudo）。任务的目录在 /home/\(Self.regularUser)。",
                          "From now on this server logs in as \(Self.regularUser) with this phone's key (no sudo). Task folders live in /home/\(Self.regularUser)."))
            } catch {
                set(i, .failed, error.localizedDescription)
                return
            }
        }

        i = step(L.t("安装 Claude Code 和 CoCode 脚本", "Install Claude Code and CoCode's scripts"))
        guard await installStep(i, skipIfReady: true) else { return }

        i = step(L.t("给 Claude Code 配 Key", "Give Claude Code a key"))
        set(i, .running)
        if let (env, summary) = await claudeEnv() {
            do {
                try await tasks.setClaudeEnv(on: server, env)
                set(i, .done, summary)
            } catch {
                set(i, .failed, error.localizedDescription)
                return
            }
        } else {
            set(i, .skipped, L.t("App 里没填 Key。用 Claude 订阅的话，在服务器上以 \(server.user) 运行一次 claude 登录。", "No key in the app. With a Claude subscription, run claude once on the server as \(server.user) to sign in."))
        }

        i = step(L.t("检查", "Check"))
        set(i, .running)
        do {
            let check = try await tasks.check(server)
            set(i, check.claude != nil ? .done : .failed, describe(check))
        } catch {
            set(i, .failed, error.localizedDescription)
        }
    }

    /// Runs (or rejoins) the background installer for the current login.
    /// With skipIfReady, skips when Claude Code and Node 24 are already there.
    private func installStep(_ i: Int, skipIfReady: Bool, systemOnly: Bool = false) async -> Bool {
        set(i, .running)
        if skipIfReady, let check = try? await tasks.check(server), check.claude != nil {
            let major = Int((check.nodeVersion ?? "").dropFirst().split(separator: ".").first ?? "") ?? 0
            if check.npx != nil, major >= 24 {
                // Claude Code is there; still refresh CoCode's own scripts if they're older than the app.
                if check.version < RemoteRunner.requiredVersion {
                    do {
                        try await tasks.updateScripts(on: server)
                        set(i, .done, L.t("已经装好了；CoCode 脚本更新到了新版", "Already installed; CoCode's scripts updated"))
                    } catch {
                        set(i, .failed, error.localizedDescription)
                        return false
                    }
                } else {
                    set(i, .skipped, L.t("已经装好了", "Already installed"))
                }
                return true
            }
        }
        set(i, .running, L.t("在服务器后台安装中，几分钟。关掉 App 也会继续；回来再点“一键设置”会接着看进度。",
                             "Installing in the background on the server, a few minutes. It keeps going if you close the app; tap Set up again to follow it."))
        do {
            let code = try await runInstall(systemOnly: systemOnly)
            if code == 0 {
                set(i, .done)
                return true
            }
            let tip = L.t("可以在“对话”里让 AI 接着排查：把这段日志的最后几行发给它，或者直接说“帮我把服务器配好”。",
                          "You can have the chat finish it: tell it \"set up my server\" and it will look into this.")
            set(i, .failed, (code == -2
                ? L.t("安装 20 分钟没有新进展，可能卡住了。", "The install made no progress for 20 minutes; it may be stuck.")
                : L.t("安装出错（退出码 \(code)），看下面的日志。", "Install failed (exit \(code)); see the log below.")) + "\n" + tip)
        } catch {
            set(i, .failed, error.localizedDescription)
        }
        return false
    }

    /// Base URL, key and model names for Claude Code, from the app's settings and
    /// the endpoint's model list. Returns nil without a key.
    private func claudeEnv() async -> (env: [String: String], summary: String)? {
        guard let key = Keychain.string(for: AnthropicClient.keyAccount) else { return nil }
        if chat.models.isEmpty { await chat.loadModels() }
        let base = AnthropicClient.normalize(UserDefaults.standard.string(forKey: AnthropicClient.baseURLKey)).absoluteString
        let typed = claudeModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferred = typed.isEmpty ? chat.model : typed
        var env = ClaudeCodeModels.env(available: chat.models.map(\.id), main: preferred)
        env["ANTHROPIC_BASE_URL"] = base == "https://api.anthropic.com" ? "" : base
        env["ANTHROPIC_API_KEY"] = key
        env["ANTHROPIC_AUTH_TOKEN"] = ""
        let model = env["ANTHROPIC_MODEL"] ?? ""
        let summary = base + (model.isEmpty ? L.t("（没找到 claude 模型，Claude Code 会用它的默认模型名）", " (no claude model found; Claude Code uses its default name)")
                                            : L.t("，默认模型 \(model)", ", default model \(model)"))
        return (env, summary)
    }

    private func useAppKey() async {
        persist()
        working = true
        defer { working = false }
        guard let (env, summary) = await claudeEnv() else {
            status = L.t("App 里还没填 Key，先在“设置 → Anthropic API”填好保存。", "No key in the app yet; save one under Settings → Anthropic API first.")
            return
        }
        do {
            try await tasks.setClaudeEnv(on: server, env)
            status = L.t("配好了：\(summary)。新开的任务生效。", "Done: \(summary). Applies to new tasks.")
        } catch {
            status = error.localizedDescription
        }
    }

    private func clearKey() async {
        persist()
        working = true
        defer { working = false }
        do {
            try await tasks.setClaudeEnv(on: server, ClaudeCodeModels.env(available: [], main: nil).mapValues { _ in "" }
                .merging(["ANTHROPIC_BASE_URL": "", "ANTHROPIC_API_KEY": "", "ANTHROPIC_AUTH_TOKEN": ""]) { a, _ in a })
            status = L.t("清除了。在服务器上运行一次 claude，用 Claude 订阅登录。", "Cleared. Run claude once on the server and sign in with your Claude subscription.")
        } catch {
            status = error.localizedDescription
        }
    }

    private func install() async {
        persist()
        working = true
        defer { working = false }
        status = L.t("正在服务器后台安装，可能要几分钟。关掉 App 也会继续，回来再打开这里能看到进度。", "Installing in the background on the server; this can take a few minutes. It keeps going if you close the app; come back here to see progress.")
        do {
            let code = try await runInstall()
            status = code == 0
                ? L.t("装好了。再点下面的“用 App 的 Key”，或者在服务器上运行一次 claude 用订阅登录。", "Installed. Now tap “Use the app's key” below, or run claude once on the server to sign in with a subscription.")
                : L.t("安装出错了（退出码 \(code)），看上面的安装日志。", "The installer failed (exit \(code)); see the install log above.")
        } catch {
            status = error.localizedDescription
        }
    }

    private func field(_ title: String, text: Binding<String>, keyboard: UIKeyboardType = .default) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Theme.text(12.5)).foregroundStyle(Theme.haze)
            TextField("", text: text).keyboardType(keyboard).textInputAutocapitalization(.never).autocorrectionDisabled().fieldStyle()
        }
    }
}


struct SetupStep: Identifiable {
    enum State { case pending, running, done, skipped, failed }
    let id = UUID()
    var title: String
    var state: State = .pending
    var detail: String?

    var icon: String {
        switch state {
        case .pending: return "circle"
        case .running: return "arrow.triangle.2.circlepath"
        case .done: return "checkmark.circle.fill"
        case .skipped: return "minus.circle"
        case .failed: return "xmark.circle.fill"
        }
    }

    var color: Color {
        switch state {
        case .done: return Theme.ink
        case .failed: return Theme.pink
        case .running: return Theme.yellow
        default: return Theme.haze
        }
    }
}
