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
    private static let runner = "python3 ~/.cocode/bin/cocode-run"

    /// Runs a shell command for the chat assistant. The script travels as base64
    /// and runs in a login bash (so PATH matches an interactive login), under
    /// `timeout` so a stuck command can't hang the app.
    func shell(_ command: String, timeoutSeconds: Int) async throws -> CommandOutput {
        let script = Data(command.utf8).base64EncodedString()
        let seconds = max(5, min(timeoutSeconds, 1800))
        return try await session.run("echo \(script) | base64 -d | timeout -k 5 \(seconds) bash -l 2>&1; echo \"__cocode_exit=$?\"",
                                     idempotent: false)
    }

    // MARK: - Interactive terminal for the chat assistant (tmux, plain shell)

    struct TerminalScreen {
        var screen: String
        /// The program in the foreground (bash, vim, ssh, …).
        var command: String
        var path: String
        var created: Bool
    }

    /// Types into (or just reads) a tmux session that keeps running between calls, so
    /// cd, environment, ssh to other hosts, prompts and full-screen programs all work.
    /// `keys` are tmux key names (Enter, C-c, Up, …). A secret goes in through stdin and
    /// a tmux buffer, so it never appears in a process list or in the returned text.
    func terminal(name: String, text: String?, keys: [String], secret: String?, waitSeconds: Double,
                  historyLines: Int) async throws -> TerminalScreen {
        let session = "cocode-" + String(name.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(32))
        guard session != "cocode-" else { throw SSHError.remote("bad terminal name") }
        guard keys.allSatisfy({ $0.range(of: "^[A-Za-z0-9-]{1,12}$", options: .regularExpression) != nil }) else {
            throw SSHError.remote("Keys must be tmux key names like Enter, C-c, Up, Tab, Escape, BSpace.")
        }
        var lines = ["command -v tmux >/dev/null || { echo __cocode_no_tmux; exit 3; }",
                     "S='\(session)'; T=\"=$S:\"; new=0",
                     "tmux has-session -t \"=$S\" 2>/dev/null || { cd ~ && tmux new-session -d -s \"$S\" -x 200 -y 50 && new=1 && sleep 0.6; }"]
        if let text, !text.isEmpty {
            let b64 = Data(text.utf8).base64EncodedString()
            lines.append("t=$(printf %s '\(b64)' | base64 -d; echo x); tmux send-keys -t \"$T\" -l -- \"${t%x}\"")
        }
        if secret != nil {
            lines.append("IFS= read -r s; printf %s \"$s\" | base64 -d | tmux load-buffer -b cocode-secret - && tmux paste-buffer -d -b cocode-secret -t \"$T\"; unset s; tmux send-keys -t \"$T\" Enter")
        }
        for key in keys { lines.append("tmux send-keys -t \"$T\" \(key)") }
        let wait = max(0.3, min(waitSeconds, 60))
        // Wait until the screen stops changing (or the time is up).
        lines.append("""
        end=$(( $(date +%s) + \(Int(wait.rounded(.up))) )); prev=; sleep 0.3
        while :; do cur=$(tmux capture-pane -p -t "$T" | cksum); [ "$cur" = "$prev" ] && break; prev=$cur; [ $(date +%s) -ge $end ] && break; sleep 0.5; done
        """)
        lines.append("echo \"__cocode_meta $new $(tmux display -p -t \"$T\" '#{pane_current_command}|#{pane_current_path}')\"")
        lines.append("tmux capture-pane -p -J -t \"$T\" -S -\(max(0, min(historyLines, 3000)))")
        let typed = (text?.isEmpty == false) || secret != nil || !keys.isEmpty
        let input = secret.map { Data($0.utf8).base64EncodedString() + "\n" }
        let output = try await self.session.run(lines.joined(separator: "\n"), input: input, idempotent: !typed)
        if output.stdout.contains("__cocode_no_tmux") {
            throw SSHError.remote("tmux isn't installed on this server. Install it as root (apt-get install -y tmux, dnf install -y tmux, …) with vps_run_command, or ask the user to.")
        }
        guard let metaRange = output.stdout.range(of: "__cocode_meta ") else {
            throw SSHError.remote(output.stderr.isEmpty ? String(output.stdout.prefix(400)) : output.stderr)
        }
        let rest = output.stdout[metaRange.upperBound...]
        let metaLine = rest.prefix { $0 != "\n" }
        var screen = String(rest.dropFirst(metaLine.count + 1))
        while screen.hasSuffix("\n") || screen.hasSuffix(" ") { screen.removeLast() }
        let parts = metaLine.split(separator: " ", maxSplits: 1)
        let info = (parts.count > 1 ? String(parts[1]) : "").split(separator: "|", maxSplits: 1).map(String.init)
        return TerminalScreen(screen: screen, command: info.first ?? "", path: info.count > 1 ? info[1] : "",
                              created: parts.first == "1")
    }

    func closeTerminal(name: String) async throws {
        let session = "cocode-" + String(name.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(32))
        _ = try await self.session.run("tmux kill-session -t '=\(session)' 2>/dev/null; true")
    }

    // MARK: - Files and background jobs for the chat assistant (plain shell, no CoCode scripts needed)

    /// A path for the remote shell: single-quoted, with a leading ~ turned into $HOME.
    /// Relative paths are relative to the home folder, where SSH commands start.
    static func shellPath(_ path: String) -> String {
        let quote = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        if path == "~" { return "\"$HOME\"" }
        if path.hasPrefix("~/") { return "\"$HOME\"/" + quote(String(path.dropFirst(2))) }
        return quote(path)
    }

    struct RemoteFile {
        var data: Data
        /// Full size on the server; larger than data.count when the read was cut.
        var size: Int
    }

    /// Reads up to maxBytes of a regular file.
    func readFile(_ path: String, maxBytes: Int) async throws -> RemoteFile {
        let script = """
        f=\(Self.shellPath(path)); \
        if [ ! -e "$f" ]; then echo "ERR:No such file: $f"; elif [ -d "$f" ]; then echo "ERR:$f is a folder"; \
        elif [ ! -r "$f" ]; then echo "ERR:Not readable by this user: $f"; else \
        echo "SIZE:$(wc -c < "$f" | tr -d ' ')"; head -c \(maxBytes) "$f" | base64 | tr -d '\\n'; echo; fi
        """
        let lines = try await session.run(script).stdout.components(separatedBy: "\n")
        let first = lines.first ?? ""
        if first.hasPrefix("ERR:") { throw SSHError.remote(String(first.dropFirst(4))) }
        guard first.hasPrefix("SIZE:"), let size = Int(first.dropFirst(5)), lines.count > 1,
              let data = Data(base64Encoded: lines[1]) else { throw SSHError.badReply(String(first.prefix(300))) }
        return RemoteFile(data: data, size: size)
    }

    /// Creates or replaces a file (and its parent folders). Content goes in base64 chunks
    /// that stay under Linux's 128 KB limit for one command argument, into a temporary file
    /// first, so a dropped connection never leaves the target half written. An existing
    /// file keeps its permissions.
    func writeFile(_ path: String, data: Data) async throws {
        let tmp = "\"$HOME\"/.cocode/tmp/write-" + UUID().uuidString.prefix(8).lowercased()
        let encoded = data.base64EncodedString()
        let chunkSize = 64_000 // A multiple of 4, so each chunk decodes on its own.
        var chunks: [Substring] = []
        var start = encoded.startIndex
        while start < encoded.endIndex {
            let end = encoded.index(start, offsetBy: chunkSize, limitedBy: encoded.endIndex) ?? encoded.endIndex
            chunks.append(encoded[start..<end])
            start = end
        }
        if chunks.isEmpty { chunks = [""] }
        for (i, chunk) in chunks.enumerated() {
            var script = i == 0 ? "mkdir -p ~/.cocode/tmp && : > \(tmp) && " : ""
            script += "printf %s '\(chunk)' | base64 -d >> \(tmp)"
            if i == chunks.count - 1 {
                script += """
                 && f=\(Self.shellPath(path)) && mkdir -p "$(dirname "$f")" \
                && if cat \(tmp) > "$f"; then rm -f \(tmp); echo written; else rm -f \(tmp); fi
                """
            }
            let output = try await session.run("{ " + script + "; } 2>&1", idempotent: false)
            if i == chunks.count - 1, !output.stdout.contains("written") {
                throw SSHError.remote(L.t("写入失败：", "Couldn't write the file: ") + (output.stdout + output.stderr).prefix(400))
            } else if i < chunks.count - 1, output.exitCode != 0 {
                _ = try? await session.run("rm -f \(tmp)")
                throw SSHError.remote(L.t("上传失败：", "Upload failed: ") + (output.stdout + output.stderr).prefix(400))
            }
        }
    }

    /// Starts a command detached in its own process group, so it keeps running after the
    /// app closes. Output goes to ~/.cocode/jobs/<id>.log.
    func startJob(id: String, command: String) async throws -> Int {
        let id = Self.id(id)
        let script = Data(command.utf8).base64EncodedString()
        let dir = "\"$HOME\"/.cocode/jobs"
        let output = try await session.run("""
            mkdir -p \(dir) && cd \(dir) && echo \(script) | base64 -d > \(id).sh || exit 1
            setsid nohup sh -c 'cd; bash -l "$0" < /dev/null; echo $? > "$0.status"' "$PWD/\(id).sh" > \(id).log 2>&1 < /dev/null & \
            echo $! > \(id).pid; echo "PID:$!"
            """, idempotent: false)
        guard let line = output.stdout.components(separatedBy: "\n").first(where: { $0.hasPrefix("PID:") }),
              let pid = Int(line.dropFirst(4)) else {
            throw SSHError.remote(L.t("后台命令没能启动：", "The background command didn't start: ") + (output.stdout + output.stderr).prefix(400))
        }
        return pid
    }

    struct JobState {
        var running: Bool
        var exitCode: Int?
        var pid: Int?
        var log: String
    }

    func jobState(id: String, tailBytes: Int) async throws -> JobState {
        let id = Self.id(id)
        let output = try await session.run("""
            cd "$HOME"/.cocode/jobs 2>/dev/null && [ -f \(id).sh ] || { echo NONE; exit 0; }; \
            p=$(cat \(id).pid 2>/dev/null); \
            if [ ! -f \(id).sh.status ] && [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then echo RUNNING; else echo STOPPED; fi; \
            echo "PID:$p"; echo "STATUS:$(cat \(id).sh.status 2>/dev/null)"; tail -c \(tailBytes) \(id).log 2>/dev/null
            """).stdout
        var lines = output.components(separatedBy: "\n")
        let state = lines.isEmpty ? "NONE" : lines.removeFirst()
        if state == "NONE" { throw SSHError.remote("No background job \(id) on this server.") }
        let pid = lines.isEmpty ? nil : Int(lines.removeFirst().dropFirst(4))
        let status = lines.isEmpty ? nil : Int(lines.removeFirst().dropFirst(7).trimmingCharacters(in: .whitespaces))
        return JobState(running: state == "RUNNING", exitCode: status, pid: pid, log: lines.joined(separator: "\n"))
    }

    /// Logs in and runs `echo`; true if the server answered.
    func ping() async throws {
        let ping = try await session.run("echo cocode-ok")
        guard ping.stdout.contains("cocode-ok") else {
            throw SSHError.remote(L.t("登录成功，但最简单的命令 echo 都没有正常返回。", "Logged in, but even a plain echo didn't come back.")
                                  + "\nexit \(ping.exitCode)\n" + String((ping.stdout + ping.stderr).prefix(600)))
        }
    }

    /// cocode-run version this app needs and ships (server/cocode-run VERSION).
    static let requiredVersion = 6
    private static let rawBase = "https://raw.githubusercontent.com/hornetchan-art/CoCode/main/server/"

    static let scriptNames = ["cocode-run", "cocode-approve"]

    /// Replaces ~/.cocode/bin's scripts with the ones bundled in the app, so the server
    /// always matches this build. Fast; leaves Claude Code, settings and tasks alone.
    func updateScripts() async throws {
        let bundled = Self.scriptNames.compactMap { name in
            Bundle.main.url(forResource: name, withExtension: nil).flatMap { try? Data(contentsOf: $0) }.map { (name, $0) }
        }
        guard bundled.count == Self.scriptNames.count else { return try await downloadScripts() }
        for (name, data) in bundled {
            try await writeFile("~/.cocode/bin/\(name).tmp", data: data)
        }
        let install = Self.scriptNames.map { "chmod 755 ~/.cocode/bin/\($0).tmp && mv ~/.cocode/bin/\($0).tmp ~/.cocode/bin/\($0)" }
        let output = try await session.run(install.joined(separator: " && ") + " && echo scripts-updated")
        guard output.stdout.contains("scripts-updated") else {
            throw SSHError.remote(L.t("更新 CoCode 脚本失败：", "Couldn't update CoCode's scripts: ") + (output.stderr + output.stdout).prefix(400))
        }
    }

    /// The same from GitHub, for a build without the scripts bundled.
    private func downloadScripts() async throws {
        let fetch = { (name: String) in
            "{ command -v curl >/dev/null && curl -fsSL --retry 2 \(Self.rawBase)\(name) || wget -qO- \(Self.rawBase)\(name); } > ~/.cocode/bin/\(name).tmp && mv ~/.cocode/bin/\(name).tmp ~/.cocode/bin/\(name) && chmod 755 ~/.cocode/bin/\(name)"
        }
        let script = "mkdir -p ~/.cocode/bin && " + fetch("cocode-run") + " && " + fetch("cocode-approve") + " && echo scripts-updated"
        let output = try await session.run(script)
        guard output.stdout.contains("scripts-updated") else {
            throw SSHError.remote(L.t("更新 CoCode 脚本失败：", "Couldn't update CoCode's scripts: ") + (output.stderr + output.stdout).prefix(400))
        }
    }

    func check() async throws -> ServerCheck {
        // A plain command first, so a broken SSH setup isn't mistaken for a CoCode problem.
        let ping = try await session.run("echo cocode-ok")
        guard ping.stdout.contains("cocode-ok") else {
            throw SSHError.remote(L.t("登录成功，但最简单的命令 echo 都没有正常返回。", "Logged in, but even a plain echo didn't come back.")
                                  + "\nexit \(ping.exitCode)\n" + String((ping.stdout + ping.stderr).prefix(600)))
        }
        return try await call("version")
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
    func answer(id: String, request: String, allow: Bool, message: String?, updatedInput: JSONValue? = nil,
                mode: TaskMode? = nil) async throws {
        var payload: [String: JSONValue] = ["allow": .bool(allow), "message": .string(message ?? "")]
        if let updatedInput { payload["updatedInput"] = updatedInput }
        if let mode { payload["mode"] = .string(mode.rawValue) }
        let _: OK = try await call("answer", Self.id(id), Self.id(request), Self.encode(payload))
    }

    func stop(id: String) async throws {
        let _: OK = try await call("stop", Self.id(id))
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
        let reply: FileReply = try await call("file", Self.id(id), name)
        return Data(base64Encoded: reply.data) ?? Data()
    }

    /// Sets Claude Code's endpoint, key and model in ~/.cocode/env on the server.
    /// The values travel on stdin. An empty value removes the setting.
    func setEnv(_ values: [String: String]) async throws {
        do {
            try await setEnvOnce(values)
        } catch SSHError.remote(let message) where message == "bad keys" || message.hasPrefix("usage:") {
            // An older cocode-run that doesn't know these keys, or setenv on stdin, yet.
            try await updateScripts()
            try await setEnvOnce(values)
        }
    }

    private func setEnvOnce(_ values: [String: String]) async throws {
        let payload = Self.encode(values.mapValues { JSONValue.string($0) })
        var output = try await withTimeout(seconds: 20) { try await session.run(Self.runner + " setenv", input: payload + "\n") }
        if output.stdout.contains("no input on stdin") {
            // This server doesn't pass stdin through; send it as an argument instead.
            // It's visible in the process list for a moment, which only matters on shared servers.
            output = try await session.run(Self.runner + " setenv " + payload)
        }
        let text = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if let remote = try? JSONDecoder().decode(RemoteError.self, from: Data(text.utf8)) { throw SSHError.remote(remote.error) }
        guard output.exitCode == 0, (try? JSONDecoder().decode(OK.self, from: Data(text.utf8)))?.ok == true else {
            throw SSHError.remote(output.stderr.isEmpty ? (text.isEmpty ? "exit \(output.exitCode)" : text) : output.stderr)
        }
    }

    /// Runs the installer and returns its output (blocks until done).
    func install() async throws -> CommandOutput {
        try await session.run(Self.installCommand + " 2>&1")
    }

    /// As root: creates a regular user (if missing) and lets this phone's key log in as it.
    /// Claude Code refuses "allow everything" as root, and a separate user keeps tasks
    /// away from the rest of the system. The user gets no sudo.
    func createUser(_ name: String, publicKey: String) async throws {
        guard name.range(of: "^[a-z_][a-z0-9_-]{0,31}$", options: .regularExpression) != nil,
              publicKey.range(of: "^ssh-ed25519 [A-Za-z0-9+/=]+ [A-Za-z0-9._-]+$", options: .regularExpression) != nil
        else { throw SSHError.remote("bad user name or key") }
        let script = """
        set -e
        [ "$(id -u)" = 0 ] || { echo "not root"; exit 1; }
        if ! id -u \(name) >/dev/null 2>&1; then
          if command -v useradd >/dev/null; then useradd -m -s /bin/bash \(name); else adduser --disabled-password --gecos "" \(name); fi
        fi
        H=$(getent passwd \(name) | cut -d: -f6)
        mkdir -p "$H/.ssh"
        touch "$H/.ssh/authorized_keys"
        grep -qxF '\(publicKey)' "$H/.ssh/authorized_keys" || echo '\(publicKey)' >> "$H/.ssh/authorized_keys"
        chown -R \(name):"$(id -gn \(name))" "$H/.ssh"
        chmod 700 "$H/.ssh"; chmod 600 "$H/.ssh/authorized_keys"
        echo "user-ready $H"
        """
        let output = try await session.run(script)
        guard output.stdout.contains("user-ready") else {
            throw SSHError.remote(L.t("创建用户失败：", "Couldn't create the user: ") + (output.stderr + output.stdout).prefix(600))
        }
    }

    struct InstallProgress {
        var running: Bool
        var exitCode: Int?
        var log: String
    }

    /// Starts the installer detached on the server, so it keeps going when the
    /// app is closed or the connection drops. Does nothing if it's already running.
    /// Plain shell only: CoCode's own scripts may not exist yet.
    func startInstall(systemOnly: Bool = false) async throws {
        let script = """
        mkdir -p ~/.cocode && cd ~/.cocode && \
        if [ -f install.pid ] && kill -0 "$(cat install.pid)" 2>/dev/null; then echo already; else \
        rm -f install.status; \
        nohup sh -c '\(Self.installPipeline(systemOnly: systemOnly)); echo $? > ~/.cocode/install.status' > install.log 2>&1 < /dev/null & \
        echo $! > install.pid; echo started; fi
        """
        let output = try await session.run(script)
        guard output.stdout.contains("started") || output.stdout.contains("already") else {
            throw SSHError.remote(output.stderr.isEmpty ? output.stdout : output.stderr)
        }
    }

    func installProgress() async throws -> InstallProgress {
        let script = """
        cd ~/.cocode 2>/dev/null || { echo NONE; exit 0; }; \
        if [ -f install.pid ] && kill -0 "$(cat install.pid)" 2>/dev/null; then echo RUNNING; else echo STOPPED; fi; \
        echo "STATUS:$(cat install.status 2>/dev/null)"; tail -c 3000 install.log 2>/dev/null
        """
        let output = try await session.run(script).stdout
        var lines = output.components(separatedBy: "\n")
        let state = lines.isEmpty ? "NONE" : lines.removeFirst()
        if state == "NONE" { return InstallProgress(running: false, exitCode: nil, log: "") }
        let status = lines.isEmpty ? "" : lines.removeFirst()
        let code = Int(status.replacingOccurrences(of: "STATUS:", with: "").trimmingCharacters(in: .whitespaces))
        // Strip the installer's terminal colors.
        let log = lines.joined(separator: "\n").replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        return InstallProgress(running: state == "RUNNING", exitCode: code, log: log)
    }

    // MARK: - Plumbing

    private struct OK: Decodable { var ok: Bool }
    private struct FileReply: Decodable { var data: String }
    private struct RemoteError: Decodable { var error: String }

    private func call<T: Decodable>(_ command: String, payload: [String: JSONValue]) async throws -> T {
        try await call(command, Self.encode(payload))
    }

    private func call<T: Decodable>(_ args: String...) async throws -> T {
        let output = try await session.run(([Self.runner] + args).joined(separator: " "))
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

    private func withTimeout<T: Sendable>(seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw SSHError.remote("timeout")
            }
            let value = try await group.next()!
            group.cancelAll()
            return value
        }
    }

    static func encode(_ payload: [String: JSONValue]) -> String {
        ((try? JSONValue.object(payload).encoded()) ?? Data("{}".utf8)).base64EncodedString()
    }

    /// Ids are generated by the app; this keeps them shell-safe regardless.
    private static func id(_ value: String) -> String {
        String(value.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(64))
    }
}
