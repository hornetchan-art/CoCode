import Foundation

/// Servers, their SSH sessions, and the Claude Code tasks running on them.
@MainActor
final class TaskCenter: ObservableObject {
    @Published private(set) var servers: [Server] = []
    @Published var currentServerID: UUID? {
        didSet {
            UserDefaults.standard.set(currentServerID?.uuidString, forKey: "currentServer")
            tasks = []
            Task { await refresh() }
        }
    }
    @Published private(set) var tasks: [TaskSummary] = []
    @Published private(set) var refreshing = false
    @Published var lastError: String?

    private var sessions: [UUID: SSHSession] = [:]
    /// Servers whose CoCode scripts were checked (and updated if old) this launch.
    private var scriptsCurrent: Set<UUID> = []

    init() {
        servers = Persistence.load([Server].self, from: "servers.json") ?? []
        let saved = UserDefaults.standard.string(forKey: "currentServer").flatMap(UUID.init(uuidString:))
        currentServerID = servers.first { $0.id == saved }?.id ?? servers.first?.id
    }

    var currentServer: Server? { servers.first { $0.id == currentServerID } }
    var waitingCount: Int { tasks.filter { $0.status == "waiting" }.count }

    // MARK: - Servers

    func save(_ server: Server) {
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            let old = servers[index]
            servers[index] = server
            if old.host != server.host || old.port != server.port || old.user != server.user || old.auth != server.auth {
                dropSession(server.id)
            }
        } else {
            servers.append(server)
        }
        persist()
        if currentServerID == nil { currentServerID = server.id }
    }

    func delete(_ server: Server) {
        servers.removeAll { $0.id == server.id }
        Keychain.set(nil, for: server.passwordAccount)
        dropSession(server.id)
        persist()
        if currentServerID == server.id { currentServerID = servers.first?.id }
    }

    func forgetHostKey(_ id: UUID) {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { return }
        servers[index].hostKey = nil
        dropSession(id)
        persist()
    }

    private func persist() {
        Persistence.save(servers, to: "servers.json")
    }

    private func dropSession(_ id: UUID) {
        if let session = sessions.removeValue(forKey: id) {
            Task { await session.close() }
        }
    }

    func runner(for server: Server) -> RemoteRunner {
        if let session = sessions[server.id] { return RemoteRunner(session: session) }
        let session = SSHSession(server: server)
        sessions[server.id] = session
        return RemoteRunner(session: session)
    }

    private func currentRunner(_ target: Server? = nil) throws -> (Server, RemoteRunner) {
        guard let server = target ?? currentServer else {
            throw SSHError.remote(L.t("先在设置里添加一台服务器。", "Add a server in Settings first."))
        }
        return (server, runner(for: server))
    }

    /// A saved server by name, user@host, or host; nil or empty means the current one.
    func server(named name: String?) throws -> Server? {
        let wanted = (name ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty else { return currentServer }
        let matches = servers.filter { [$0.name, "\($0.user)@\($0.host)", $0.host, $0.label].map { $0.lowercased() }.contains(wanted) }
        if matches.count == 1 { return matches[0] }
        let known = servers.map { "\($0.label) (\($0.user)@\($0.host))" }.joined(separator: ", ")
        throw SSHError.remote(matches.isEmpty
            ? "No saved server called \(name ?? ""). Saved servers: \(known). To use another host, ask the user to add it in Settings → Servers, or ssh to it from a saved server with vps_terminal."
            : "\(name ?? "") matches several servers; use user@host. Saved servers: \(known)")
    }

    /// Saves the host key learned on first connect (trust on first use).
    func recordHostKey(for server: Server) async {
        guard server.hostKey == nil, let session = sessions[server.id], let key = await session.learnedHostKey,
              let index = servers.firstIndex(where: { $0.id == server.id }) else { return }
        servers[index].hostKey = key
        persist()
    }

    func check(_ server: Server) async throws -> ServerCheck {
        let runner = runner(for: server)
        defer { Task { await recordHostKey(for: server) } }
        return try await runner.check()
    }

    /// Updates the server's CoCode scripts from GitHub when they're older than this app
    /// needs. Checked once per server per launch, so it costs one quick command.
    private func ensureScripts(_ server: Server, _ runner: RemoteRunner) async throws {
        guard !scriptsCurrent.contains(server.id) else { return }
        if try await runner.check().version < RemoteRunner.requiredVersion {
            try await runner.updateScripts()
        }
        scriptsCurrent.insert(server.id)
    }

    func ping(_ server: Server) async throws {
        try await runner(for: server).ping()
        await recordHostKey(for: server)
    }

    /// Runs a shell command on the current server; returns exit code and combined output.
    func shell(_ command: String, timeoutSeconds: Int, on target: Server? = nil) async throws -> (exitCode: Int, output: String) {
        let (server, runner) = try currentRunner(target)
        let result = try await runner.shell(command, timeoutSeconds: timeoutSeconds)
        await recordHostKey(for: server)
        var text = result.stdout
        var code = result.exitCode
        if let range = text.range(of: "__cocode_exit=", options: .backwards) {
            code = Int(text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)) ?? code
            text = String(text[..<range.lowerBound])
        }
        return (code, text + result.stderr)
    }

    func readFile(_ path: String, maxBytes: Int, on target: Server? = nil) async throws -> RemoteRunner.RemoteFile {
        let (server, runner) = try currentRunner(target)
        defer { Task { await recordHostKey(for: server) } }
        return try await runner.readFile(path, maxBytes: maxBytes)
    }

    func writeFile(_ path: String, data: Data, on target: Server? = nil) async throws {
        let (server, runner) = try currentRunner(target)
        defer { Task { await recordHostKey(for: server) } }
        try await runner.writeFile(path, data: data)
    }

    /// Starts a detached command; returns its job id and process group id.
    func startJob(_ command: String, on target: Server? = nil) async throws -> (id: String, pid: Int) {
        let (server, runner) = try currentRunner(target)
        defer { Task { await recordHostKey(for: server) } }
        let id = "job-" + UUID().uuidString.prefix(8).lowercased()
        return (id, try await runner.startJob(id: id, command: command))
    }

    func jobState(id: String, tailBytes: Int, on target: Server? = nil) async throws -> RemoteRunner.JobState {
        let (server, runner) = try currentRunner(target)
        defer { Task { await recordHostKey(for: server) } }
        return try await runner.jobState(id: id, tailBytes: tailBytes)
    }

    func terminal(_ name: String, text: String?, keys: [String], secret: String?, waitSeconds: Double, historyLines: Int,
                  on target: Server? = nil) async throws -> RemoteRunner.TerminalScreen {
        let (server, runner) = try currentRunner(target)
        defer { Task { await recordHostKey(for: server) } }
        return try await runner.terminal(name: name, text: text, keys: keys, secret: secret, waitSeconds: waitSeconds,
                                         historyLines: historyLines)
    }

    func closeTerminal(_ name: String, on target: Server? = nil) async throws {
        try await currentRunner(target).1.closeTerminal(name: name)
    }

    func createUser(on server: Server, name: String) async throws {
        try await runner(for: server).createUser(name, publicKey: SSHKeys.publicKeyLine)
    }

    func updateScripts(on server: Server) async throws {
        try await runner(for: server).updateScripts()
    }

    func startInstall(on server: Server, systemOnly: Bool = false) async throws {
        try await runner(for: server).startInstall(systemOnly: systemOnly)
    }

    func installProgress(on server: Server) async throws -> RemoteRunner.InstallProgress {
        try await runner(for: server).installProgress()
    }

    func setClaudeEnv(on server: Server, _ values: [String: String]) async throws {
        try await runner(for: server).setEnv(values)
    }

    func install(on server: Server) async throws -> CommandOutput {
        let runner = runner(for: server)
        defer { Task { await recordHostKey(for: server) } }
        return try await runner.install()
    }

    // MARK: - Tasks

    func refresh() async {
        guard let (server, runner) = try? currentRunner() else { tasks = []; return }
        refreshing = true
        defer { refreshing = false }
        do {
            try await ensureScripts(server, runner)
            tasks = try await runner.list()
            lastError = nil
            await recordHostKey(for: server)
        } catch {
            lastError = error.localizedDescription
        }
    }

    @discardableResult
    func start(folder: String, prompt: String, mode: TaskMode, browser: TaskBrowser, model: String? = nil,
               effort: TaskEffort = .standard, attachments: [TaskAttachment] = []) async throws -> String {
        let (server, runner) = try currentRunner()
        try await ensureScripts(server, runner)
        let id = Self.newID()
        let paths = try await upload(attachments, with: runner)
        try await runner.start(id: id, cwd: folder, prompt: prompt, mode: mode, browser: browser, model: model,
                               effort: effort.value, attachments: paths)
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index].remember(folder: folder)
            persist()
        }
        await refresh()
        return id
    }

    /// `model` nil keeps the task's model; "" is the server default.
    func follow(id: String, prompt: String, mode: TaskMode, effort: TaskEffort = .standard, model: String? = nil,
                attachments: [TaskAttachment] = []) async throws {
        let runner = try currentRunner().1
        let paths = try await upload(attachments, with: runner)
        try await runner.follow(id: id, prompt: prompt, mode: mode, effort: effort.value, model: model, attachments: paths)
    }

    /// A message for the running Claude Code. Throws SSHError.notRunning once the run is ending.
    func send(id: String, text: String, attachments: [TaskAttachment] = []) async throws {
        let runner = try currentRunner().1
        let paths = try await upload(attachments, with: runner)
        try await runner.send(id: id, kind: .message, text: text, attachments: paths)
    }

    /// Stops the current step but keeps the session, like Esc in Claude Code.
    func interrupt(id: String) async throws {
        try await currentRunner().1.send(id: id, kind: .interrupt)
    }

    func setMode(id: String, mode: TaskMode) async throws {
        try await currentRunner().1.send(id: id, kind: .mode, mode: mode)
    }

    /// Switches a running task's model; "" is the server default.
    func setModel(id: String, model: String) async throws {
        try await currentRunner().1.send(id: id, kind: .model, model: model)
    }

    private func upload(_ attachments: [TaskAttachment], with runner: RemoteRunner) async throws -> [String] {
        var paths: [String] = []
        for attachment in attachments {
            paths.append(try await runner.upload(name: attachment.name, data: attachment.data))
        }
        return paths
    }

    func poll(id: String, offset: Int) async throws -> PollResult {
        try await currentRunner().1.poll(id: id, offset: offset)
    }

    func earlierEvents(id: String, from: Int, end: Int) async throws -> RemoteRunner.EarlierEvents {
        try await currentRunner().1.earlierEvents(id: id, from: from, end: end)
    }

    func answer(id: String, request: String, allow: Bool, message: String? = nil, updatedInput: JSONValue? = nil,
                mode: TaskMode? = nil) async throws {
        try await currentRunner().1.answer(id: id, request: request, allow: allow, message: message,
                                           updatedInput: updatedInput, mode: mode)
    }

    func stop(id: String) async throws {
        try await currentRunner().1.stop(id: id)
        await refresh()
    }

    func delete(id: String) async throws {
        try await currentRunner().1.delete(id: id)
        await refresh()
    }

    func folders(at path: String) async throws -> FolderListing {
        try await currentRunner().1.folders(at: path)
    }

    func clone(repo: String) async throws -> RemoteRunner.CloneResult {
        let (server, runner) = try currentRunner()
        try await ensureScripts(server, runner)
        return try await runner.clone(repo: repo, token: GitHubClient()?.token)
    }

    func file(id: String, name: String) async throws -> Data {
        try await currentRunner().1.file(id: id, name: name)
    }

    /// Status and Claude Code's latest words, for the chat's vps_task_status tool.
    func statusReport(id: String) async throws -> String {
        var offset = 0
        var transcript = TaskTranscript()
        var result: PollResult
        repeat {
            result = try await poll(id: id, offset: offset)
            transcript.ingest(result.events)
            // An older server could report `more` without moving on; don't loop forever.
            guard result.offset > offset else { break }
            offset = result.offset
        } while result.more
        var lines = ["Status: \(result.status)"]
        if !result.approvals.isEmpty {
            lines.append("Waiting for the user to approve: " + result.approvals.map(\.tool).joined(separator: ", "))
        }
        for row in transcript.rows.suffix(12) {
            switch row {
            case let .text(text): lines.append("Claude: " + String(text.prefix(1500)))
            case let .tool(call): lines.append("Tool: " + TaskTranscript.summary(name: call.name, input: call.input))
            case let .result(success, text, cost, _):
                lines.append("Finished \(success ? "successfully" : "with an error")\(cost.map { String(format: ", $%.2f", $0) } ?? ""): \(text.map { String($0.prefix(3000)) } ?? "")")
            case let .error(text): lines.append("Error: " + String(text.prefix(1000)))
            default: break
            }
        }
        return lines.joined(separator: "\n")
    }

    static func newID() -> String {
        let stamp = Int(Date().timeIntervalSince1970)
        return "t\(stamp)-\(UUID().uuidString.prefix(6).lowercased())"
    }
}
