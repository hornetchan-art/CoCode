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
    /// `timeout` so a stuck command can't hang the app. It runs from a temp file with
    /// stdin closed: piped into bash, a command that reads stdin (ssh, cat, read) would
    /// swallow the script's remaining lines.
    func shell(_ command: String, timeoutSeconds: Int) async throws -> CommandOutput {
        let script = Data((Self.sudoShim + "\n" + command).utf8).base64EncodedString()
        let seconds = max(5, min(timeoutSeconds, 1800))
        return try await session.run(
            "f=$(mktemp) && echo \(script) | base64 -d > \"$f\" && timeout -k 5 \(seconds) bash -l \"$f\" < /dev/null 2>&1; "
                + "code=$?; rm -f \"$f\"; echo \"__cocode_exit=$code\"",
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
                     "tmux has-session -t \"=$S\" 2>/dev/null || { cd ~ && tmux new-session -d -s \"$S\" -x 200 -y 50 && new=1 && sleep 0.6; }",
                     // A new shell gets sudo through the phone too (its profile has already run by now).
                     Self.sudoShim,
                     "[ $new = 1 ] && [ -x \"$HOME/.cocode/shim/sudo\" ] && tmux send-keys -t \"$T\" \" export PATH=\\\"\\$HOME/.cocode/shim:\\$PATH\\\"; clear\" Enter && sleep 0.3"]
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

    // MARK: - sudo for the chat's commands, approved on the phone (see SudoApproval)

    /// Shell lines that put ~/.cocode/shim/sudo first on PATH when the server has
    /// phone-approved sudo. Run inside the login shell, since profiles reset PATH.
    static let sudoShim = """
    if [ -x /usr/local/sbin/cocode-sudo ]; then \
    _cs=$(PATH=/usr/bin:/bin:/usr/sbin:/sbin command -v sudo) && mkdir -p "$HOME/.cocode/shim" && \
    { [ -x "$HOME/.cocode/shim/sudo" ] || { printf '#!/bin/sh\\nexec %s -n /usr/local/sbin/cocode-sudo --task "${COCODE_TASK_ID:-chat}" -- "$@"\\n' "$_cs" > "$HOME/.cocode/shim/sudo.tmp" \
    && chmod 755 "$HOME/.cocode/shim/sudo.tmp" && mv -f "$HOME/.cocode/shim/sudo.tmp" "$HOME/.cocode/shim/sudo"; }; } && \
    export PATH="$HOME/.cocode/shim:$PATH"; unset _cs; fi
    """

    /// sudo requests from the chat's commands that nobody has answered yet.
    func pendingChatSudo() async throws -> [ApprovalRequest] {
        let output = try await session.run("""
            d="$HOME/.cocode/sudo"; [ -d "$d" ] || exit 0
            find "$d" -maxdepth 1 -name 'sudo-*' -mmin +1440 -delete 2>/dev/null
            for f in "$d"/sudo-*.json; do [ -f "$f" ] || continue; [ -e "${f%.json}.answer" ] && continue; \
            printf 'REQ:%s\\n' "$(base64 < "$f" | tr -d '\\n')"; done
            """)
        return output.stdout.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("REQ:"), let data = Data(base64Encoded: String(line.dropFirst(4))) else { return nil }
            return try? JSONDecoder().decode(ApprovalRequest.self, from: data)
        }
    }

    /// Answers one; cocode-sudo checks `signature` before it runs anything.
    func answerChatSudo(request: String, allow: Bool, message: String?, signature: String?) async throws {
        let id = Self.id(request)
        var payload: [String: JSONValue] = ["allow": .bool(allow), "message": .string(message ?? "")]
        if let signature { payload["signature"] = .string(signature) }
        _ = try await session.run("""
            d="$HOME/.cocode/sudo"; [ -f "$d/\(id).json" ] && [ ! -e "$d/\(id).answer" ] || exit 0
            printf %s '\(Self.encode(payload))' | base64 -d > "$d/\(id).answer.tmp" && mv -f "$d/\(id).answer.tmp" "$d/\(id).answer"
            """, idempotent: false)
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
        let script = Data((Self.sudoShim + "\n" + command).utf8).base64EncodedString()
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
    static let requiredVersion = 9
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
        let session = session
        var output: CommandOutput
        do {
            output = try await Self.withDeadline(seconds: 20) { try await session.run(Self.runner + " setenv", input: payload + "\n") }
        } catch is DeadlineExceeded {
            throw SSHError.remote("timeout")
        }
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

    /// As root: lets `user` run commands as root only through cocode-sudo, which asks this
    /// phone first. Installs the helper, the shared key (root-only, sent on stdin) and a
    /// sudoers rule that allows that one program. Returns warnings worth showing.
    func installSudoApproval(user: String, key: Data, helper: Data) async throws -> [String] {
        guard user.range(of: "^[a-z_][a-z0-9_-]{0,31}$", options: .regularExpression) != nil, key.count >= 32 else {
            throw SSHError.remote("bad user name or key")
        }
        let script = """
        set -e
        [ "$(id -u)" = 0 ] || { echo "not root"; exit 1; }
        id -u \(user) >/dev/null
        if ! command -v visudo >/dev/null; then
          if command -v apt-get >/dev/null; then DEBIAN_FRONTEND=noninteractive apt-get install -y -qq sudo >/dev/null
          elif command -v dnf >/dev/null; then dnf install -y -q sudo; elif command -v yum >/dev/null; then yum install -y -q sudo; fi
        fi
        command -v visudo >/dev/null || { echo "sudo isn't installed and couldn't be"; exit 1; }
        PY=$(command -v python3) || { echo "python3 is missing"; exit 1; }
        IFS= read -r key
        case "$key" in ""|*[!0-9a-f]*) echo "bad key"; exit 1;; esac
        umask 077
        mkdir -p /etc/cocode && chown root:root /etc/cocode && chmod 700 /etc/cocode
        printf '%s\\n' "$key" > /etc/cocode/sudo.key.tmp && mv -f /etc/cocode/sudo.key.tmp /etc/cocode/sudo.key
        umask 022
        mkdir -p /usr/local/sbin
        { printf '#!%s -I\\n' "$PY"; printf %s '\(helper.base64EncodedString())' | base64 -d | tail -n +2; } > /usr/local/sbin/cocode-sudo.tmp
        chown root:root /usr/local/sbin/cocode-sudo.tmp && chmod 755 /usr/local/sbin/cocode-sudo.tmp
        mv -f /usr/local/sbin/cocode-sudo.tmp /usr/local/sbin/cocode-sudo
        # sudo skips files with a dot in their name, so the .tmp is never live.
        printf '%s\\n' '# Written by CoCode: \(user) runs commands as root only after approval on the phone.' \\
          'Defaults:\(user) !requiretty' '\(user) ALL=(root) NOPASSWD: /usr/local/sbin/cocode-sudo' > /etc/sudoers.d/cocode.tmp
        chmod 440 /etc/sudoers.d/cocode.tmp
        visudo -cf /etc/sudoers.d/cocode.tmp >/dev/null || { rm -f /etc/sudoers.d/cocode.tmp; echo "sudoers check failed"; exit 1; }
        mv -f /etc/sudoers.d/cocode.tmp /etc/sudoers.d/cocode
        grep -Eq '^[#@]includedir[[:space:]]+/etc/sudoers.d' /etc/sudoers || echo "warn-no-includedir"
        sudo -l -U \(user) 2>/dev/null | grep -v cocode-sudo | grep -Eq '^[[:space:]]+\\(' && echo "warn-other-sudo"
        echo "sudo-ready"
        """
        let hex = key.map { String(format: "%02x", $0) }.joined()
        let output = try await session.run(script, input: hex + "\n", idempotent: false)
        guard output.stdout.contains("sudo-ready") else {
            throw SSHError.remote(L.t("设置 sudo 手机确认失败：", "Couldn't set up sudo approval: ") + (output.stderr + output.stdout).prefix(600))
        }
        var warnings: [String] = []
        if output.stdout.contains("warn-no-includedir") {
            warnings.append(L.t("/etc/sudoers 里没有 includedir /etc/sudoers.d，规则可能不生效。",
                                "/etc/sudoers has no includedir /etc/sudoers.d, so the rule may not apply."))
        }
        if output.stdout.contains("warn-other-sudo") {
            warnings.append(L.t("\(user) 还有别的 sudo 权限（比如在 sudo 或 wheel 组里），那部分不经过手机确认。",
                                "\(user) has other sudo rights too (the sudo or wheel group, say); those skip the phone."))
        }
        return warnings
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

    /// Runs cocode-run with `args`. Each of its commands answers within seconds; one that
    /// doesn't within `timeout` is on a dead connection (a half-open TCP link after a network
    /// switch never errors on its own), so the session is dropped for the next call to reconnect.
    private func call<T: Decodable>(timeout: Double = 45, _ args: String...) async throws -> T {
        let command = ([Self.runner] + args).joined(separator: " ")
        let session = session
        let output: CommandOutput
        do {
            output = try await Self.withDeadline(seconds: timeout) { try await session.run(command) }
        } catch is DeadlineExceeded {
            await session.close()
            throw SSHError.connection(L.t("服务器 \(Int(timeout)) 秒没有回应，连接可能断了。已断开，下次会重新连接。",
                                          "The server didn't answer for \(Int(timeout)) seconds; the connection may have dropped. It was closed and will reconnect next time."))
        }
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

    private struct DeadlineExceeded: Error {}

    /// `body`'s result, or `DeadlineExceeded` after `seconds`. A task group can't do this:
    /// it waits for every child to finish, and an SSH read on a dead connection doesn't stop
    /// when cancelled. Here the caller gets its answer on time and `body` is cancelled and
    /// left to end on its own.
    private static func withDeadline<T>(seconds: Double, _ body: @escaping () async throws -> T) async throws -> T {
        let once = Once()
        return try await withCheckedThrowingContinuation { continuation in
            let work = Task {
                do {
                    let value = try await body()
                    if once.claim() { continuation.resume(returning: value) }
                } catch {
                    if once.claim() { continuation.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if once.claim() {
                    work.cancel()
                    continuation.resume(throwing: DeadlineExceeded())
                }
            }
        }
    }

    /// Lets exactly one of two racing tasks resume a continuation.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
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
