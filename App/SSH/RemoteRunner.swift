import Foundation

/// Calls ~/.cocode/bin/cocode-run on the server. Everything typed by the user
/// travels as base64 JSON, so the remote shell never interprets it.
struct RemoteRunner {
    let session: SSHSession

    static let installURL = "https://raw.githubusercontent.com/hornetchan-art/CoCode/main/server/install.sh"
    static let installCommand = "curl -fsSL \(installURL) | bash"

    /// The installer pipeline used by Set up: works with curl or wget, optionally system parts only.
    static func installPipeline(systemOnly: Bool) -> String {
        let fetch = "{ command -v curl >/dev/null && curl -fsSL --retry 2 \(installURL) || wget -qO- \(installURL); }"
        return fetch + " | " + (systemOnly ? "COCODE_SYSTEM_ONLY=1 " : "") + "bash"
    }
    static let runner = "python3 ~/.cocode/bin/cocode-run"

    /// Runs a shell command for the chat assistant. The script travels as base64
    /// and runs in a login bash (so PATH matches an interactive login), under
    /// `timeout` so a stuck command can't hang the app. It runs from a temp file with
    /// stdin closed: piped into bash, a command that reads stdin (ssh, cat, read) would
    /// swallow the script's remaining lines.
    func shell(_ command: String, timeoutSeconds: Int) async throws -> CommandOutput {
        let script = Data((Self.sudoShim + "\n" + command).utf8).base64EncodedString()
        let seconds = max(5, min(timeoutSeconds, 1800))
        return try await run(
            "f=$(mktemp) && echo \(script) | base64 -d > \"$f\" && timeout -k 5 \(seconds) bash -l \"$f\" < /dev/null 2>&1; "
                + "code=$?; rm -f \"$f\"; echo \"__cocode_exit=$code\"",
            idempotent: false, deadline: Double(seconds) + 60)
    }


    func list() async throws -> [TaskSummary] {
        try await call("list")
    }

    func start(id: String, cwd: String, prompt: String, mode: TaskMode, browser: TaskBrowser, model: String?,
               effort: String?, attachments: [String]) async throws {
        let _: OK = try await call("start", payload: [
            "id": .string(id), "cwd": .string(cwd), "prompt": .string(prompt),
            "mode": .string(mode.rawValue), "browser": .string(browser.rawValue),
            "model": model.map(JSONValue.string) ?? .null, "effort": effort.map(JSONValue.string) ?? .null,
            "attachments": .array(attachments.map(JSONValue.string)),
        ])
    }

    /// `model` nil keeps the task's model; "" means the server default.
    func follow(id: String, prompt: String, mode: TaskMode, effort: String?, model: String?, attachments: [String]) async throws {
        // The nonce lets the server ignore a retry of the same request.
        var payload: [String: JSONValue] = ["id": .string(id), "prompt": .string(prompt), "mode": .string(mode.rawValue),
                                            "effort": effort.map(JSONValue.string) ?? .null,
                                            "attachments": .array(attachments.map(JSONValue.string)),
                                            "nonce": .string(UUID().uuidString)]
        if let model { payload["model"] = .string(model) }
        let _: OK = try await call("follow", payload: payload)
    }

    enum SendKind: String { case message, interrupt, mode, model }

    /// To the running Claude Code: a message (it reads it at the next step), an interrupt,
    /// or a new permission mode. Throws `notRunning` once the run is ending.
    func send(id: String, kind: SendKind, text: String = "", attachments: [String] = [], mode: TaskMode? = nil,
              model: String? = nil) async throws {
        do {
            let _: OK = try await call("send", payload: [
                "id": .string(id), "kind": .string(kind.rawValue), "text": .string(text),
                "attachments": .array(attachments.map(JSONValue.string)),
                "mode": mode.map { .string($0.rawValue) } ?? .null, "model": model.map(JSONValue.string) ?? .null,
                "nonce": .string(UUID().uuidString.replacingOccurrences(of: "-", with: "")),
            ])
        } catch SSHError.remote(let message) where message == "not running" {
            throw SSHError.notRunning
        }
    }

    /// Uploads a file for a task message to ~/.cocode/uploads/<random>/<name>; returns its path.
    func upload(name: String, data: Data) async throws -> String {
        var safe = String(name.map { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) ? $0 : "_" }.prefix(80))
        if safe.isEmpty || safe.hasPrefix(".") { safe = "file" + safe }
        let path = "~/.cocode/uploads/\(UUID().uuidString.prefix(8).lowercased())/\(safe)"
        try await writeFile(path, data: data)
        return path
    }

    /// A negative offset -N asks for the last N bytes (cocode-run 6+; older ones start at 0).
    func poll(id: String, offset: Int) async throws -> PollResult {
        try await call("poll", Self.id(id), String(offset))
    }

    struct EarlierEvents: Decodable {
        var start: Int
        var events: String
    }

    /// Whole event lines from about `from` up to `end`, for scrolling back.
    func earlierEvents(id: String, from: Int, end: Int) async throws -> EarlierEvents {
        try await call("poll", Self.id(id), String(from), String(end))
    }

    /// updatedInput carries AskUserQuestion's answers; mode is how freely Claude Code
    /// works after an approved plan.
    /// `signature` is this phone's approval of a sudo request (SudoApproval).
    func answer(id: String, request: String, allow: Bool, message: String?, updatedInput: JSONValue? = nil,
                mode: TaskMode? = nil, signature: String? = nil) async throws {
        var payload: [String: JSONValue] = ["allow": .bool(allow), "message": .string(message ?? "")]
        if let updatedInput { payload["updatedInput"] = updatedInput }
        if let signature { payload["signature"] = .string(signature) }
        if let mode { payload["mode"] = .string(mode.rawValue) }
        let _: OK = try await call("answer", Self.id(id), Self.id(request), Self.encode(payload))
    }

    func stop(id: String) async throws {
        let _: OK = try await call("stop", Self.id(id))
    }

    struct PruneResult: Decodable {
        var deleted: Int
        var freed: Int
    }

    /// Deletes tasks that ended more than `days` days ago (cocode-run 9+).
    func prune(days: Int) async throws -> PruneResult {
        try await call("prune", String(max(1, days)))
    }

    func delete(id: String) async throws {
        let _: OK = try await call("delete", Self.id(id))
    }

    func folders(at path: String) async throws -> FolderListing {
        try await call("ls", payload: ["path": .string(path)])
    }

    struct CloneResult: Decodable {
        var path: String
        var cloned: Bool
        var warning: String?
    }

    /// Clones github.com/<repo> to ~/repos/<name> on the server, or pulls it if it's there.
    /// The token (if any) is saved in the server's git credentials so tasks can push;
    /// it travels on stdin, out of the process list.
    func clone(repo: String, token: String?) async throws -> CloneResult {
        var payload: [String: JSONValue] = ["repo": .string(repo)]
        if let token, !token.isEmpty { payload["token"] = .string(token) }
        let encoded = Self.encode(payload)
        var output = try await session.run(Self.runner + " clone", input: encoded + "\n", idempotent: false)
        var text = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("usage:") {
            // An older cocode-run without clone.
            try await updateScripts()
            output = try await session.run(Self.runner + " clone", input: encoded + "\n", idempotent: false)
            text = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.contains("no input on stdin") {
            output = try await session.run(Self.runner + " clone " + encoded, idempotent: false)
            text = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let data = Data(text.utf8)
        if let remote = try? JSONDecoder().decode(RemoteError.self, from: data) { throw SSHError.remote(remote.error) }
        guard let result = try? JSONDecoder().decode(CloneResult.self, from: data) else {
            throw SSHError.remote(output.stderr.isEmpty ? (text.isEmpty ? "exit \(output.exitCode)" : text) : output.stderr)
        }
        return result
    }

    func file(id: String, name: String) async throws -> Data {
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) else { throw SSHError.badReply(name) }
        // Files can be large; give the transfer longer than other calls.
        let reply: FileReply = try await call(timeout: 180, "file", Self.id(id), name)
        return Data(base64Encoded: reply.data) ?? Data()
    }


    // MARK: - Plumbing

    struct OK: Decodable { var ok: Bool }
    private struct FileReply: Decodable { var data: String }
    struct RemoteError: Decodable { var error: String }

    func call<T: Decodable>(_ command: String, payload: [String: JSONValue]) async throws -> T {
        try await call(command, Self.encode(payload))
    }

    /// Runs cocode-run with `args`. Its commands answer within seconds; one that doesn't
    /// within `timeout` (which also covers connecting and one reconnect) is on a dead
    /// connection: a half-open TCP link after a network switch never errors on its own.
    /// The session is then dropped, so the next call reconnects.
    func call<T: Decodable>(timeout: Double = 90, _ args: String...) async throws -> T {
        let output = try await run(([Self.runner] + args).joined(separator: " "), deadline: timeout)
        let text = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = Data(text.utf8)
        if let remote = try? JSONDecoder().decode(RemoteError.self, from: data) {
            throw SSHError.remote(remote.error)
        }
        if output.exitCode != 0 {
            // python3 exits 2 when the script file is missing; the shell exits 127 when python3 is.
            let missing = text.isEmpty && (output.exitCode == 2 || output.exitCode == 127)
            if missing || output.stderr.contains("No such file") || output.stderr.contains("can't open file") {
                throw SSHError.remote(L.t("服务器上还没装 CoCode。在服务器设置里点“在服务器上安装”。",
                                          "CoCode isn't installed on this server. Tap “Install on server” in the server settings."))
            }
            throw SSHError.remote(output.stderr.isEmpty ? "exit \(output.exitCode)" : output.stderr)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw SSHError.badReply(text.isEmpty ? output.stderr : text)
        }
    }

    /// `session.run`, given up after `deadline` seconds, which also covers connecting and
    /// one reconnect. Only a dead connection takes that long: a half-open TCP link after a
    /// network switch never errors on its own, and its reads don't stop when cancelled. The
    /// session is then closed, so the next command reconnects. For a command that changes
    /// things (`idempotent: false`), the error says it may have run.
    func run(_ command: String, input: String? = nil, idempotent: Bool = true, deadline: Double) async throws -> CommandOutput {
        let session = session
        do {
            return try await Self.withDeadline(seconds: deadline) {
                try await session.run(command, input: input, idempotent: idempotent)
            }
        } catch is DeadlineExceeded {
            await session.close()
            var text = L.t("服务器 \(Int(deadline)) 秒没有回应，连接可能断了。已断开，下次会重新连接。",
                           "The server didn't answer for \(Int(deadline)) seconds; the connection may have dropped. It was closed and will reconnect next time.")
            if !idempotent { text += "\n" + L.t("命令可能已经执行了。", "The command may have run.") }
            throw SSHError.connection(text)
        }
    }

    struct DeadlineExceeded: Error {}

    /// `body`'s result, or `DeadlineExceeded` after `seconds`. A task group can't do this:
    /// it waits for every child to finish, and an SSH read on a dead connection doesn't stop
    /// when cancelled. Here the caller gets its answer on time; `body` is cancelled and left
    /// to end on its own. Whichever finishes first cancels the other.
    static func withDeadline<T>(seconds: Double, _ body: @escaping () async throws -> T) async throws -> T {
        let race = Race()
        return try await withCheckedThrowingContinuation { continuation in
            race.add(Task {
                do {
                    let value = try await body()
                    if race.finish() { continuation.resume(returning: value) }
                } catch {
                    if race.finish() { continuation.resume(throwing: error) }
                }
            })
            race.add(Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if race.finish() { continuation.resume(throwing: DeadlineExceeded()) }
            })
        }
    }

    /// Lets exactly one of two racing tasks resume a continuation, and cancels the other.
    private final class Race: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var tasks: [Task<Void, Never>] = []

        /// True for the first caller only. Cancelling happens outside the lock, in case a
        /// cancellation handler runs right away.
        func finish() -> Bool {
            lock.lock()
            guard !done else { lock.unlock(); return false }
            done = true
            let running = tasks
            tasks = []
            lock.unlock()
            running.forEach { $0.cancel() }
            return true
        }

        func add(_ task: Task<Void, Never>) {
            lock.lock()
            let late = done
            if !late { tasks.append(task) }
            lock.unlock()
            if late { task.cancel() }
        }
    }

    static func encode(_ payload: [String: JSONValue]) -> String {
        ((try? JSONValue.object(payload).encoded()) ?? Data("{}".utf8)).base64EncodedString()
    }

    /// Ids are generated by the app; this keeps them shell-safe regardless.
    static func id(_ value: String) -> String {
        String(value.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(64))
    }
}
