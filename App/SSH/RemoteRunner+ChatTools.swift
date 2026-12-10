import Foundation

/// What the chat assistant's vps_* tools run: a terminal, sudo approved on the phone,
/// files and background jobs. Plain shell; the CoCode scripts aren't needed.
extension RemoteRunner {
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
        let output = try await run(lines.joined(separator: "\n"), input: input, idempotent: !typed, deadline: wait + 60)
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
        _ = try await run("tmux kill-session -t '=\(session)' 2>/dev/null; true", deadline: 60)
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
        let output = try await run("""
            d="$HOME/.cocode/sudo"; [ -d "$d" ] || exit 0
            find "$d" -maxdepth 1 -name 'sudo-*' -mmin +1440 -delete 2>/dev/null
            for f in "$d"/sudo-*.json; do [ -f "$f" ] || continue; [ -e "${f%.json}.answer" ] && continue; \
            printf 'REQ:%s\\n' "$(base64 < "$f" | tr -d '\\n')"; done
            """, deadline: 60)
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
        _ = try await run("""
            d="$HOME/.cocode/sudo"; [ -f "$d/\(id).json" ] && [ ! -e "$d/\(id).answer" ] || exit 0
            printf %s '\(Self.encode(payload))' | base64 -d > "$d/\(id).answer.tmp" && mv -f "$d/\(id).answer.tmp" "$d/\(id).answer"
            """, idempotent: false, deadline: 60)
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
        let lines = try await run(script, deadline: 120).stdout.components(separatedBy: "\n")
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
            let output = try await run("{ " + script + "; } 2>&1", idempotent: false, deadline: 120)
            if i == chunks.count - 1, !output.stdout.contains("written") {
                throw SSHError.remote(L.t("写入失败：", "Couldn't write the file: ") + (output.stdout + output.stderr).prefix(400))
            } else if i < chunks.count - 1, output.exitCode != 0 {
                _ = try? await run("rm -f \(tmp)", deadline: 30)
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
        let output = try await run("""
            mkdir -p \(dir) && cd \(dir) && echo \(script) | base64 -d > \(id).sh || exit 1
            setsid nohup sh -c 'cd; bash -l "$0" < /dev/null; echo $? > "$0.status"' "$PWD/\(id).sh" > \(id).log 2>&1 < /dev/null & \
            echo $! > \(id).pid; echo "PID:$!"
            """, idempotent: false, deadline: 60)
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
        let output = try await run("""
            cd "$HOME"/.cocode/jobs 2>/dev/null && [ -f \(id).sh ] || { echo NONE; exit 0; }; \
            p=$(cat \(id).pid 2>/dev/null); \
            if [ ! -f \(id).sh.status ] && [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then echo RUNNING; else echo STOPPED; fi; \
            echo "PID:$p"; echo "STATUS:$(cat \(id).sh.status 2>/dev/null)"; tail -c \(tailBytes) \(id).log 2>/dev/null
            """, deadline: 60).stdout
        var lines = output.components(separatedBy: "\n")
        let state = lines.isEmpty ? "NONE" : lines.removeFirst()
        if state == "NONE" { throw SSHError.remote("No background job \(id) on this server.") }
        let pid = lines.isEmpty ? nil : Int(lines.removeFirst().dropFirst(4))
        let status = lines.isEmpty ? nil : Int(lines.removeFirst().dropFirst(7).trimmingCharacters(in: .whitespaces))
        return JobState(running: state == "RUNNING", exitCode: status, pid: pid, log: lines.joined(separator: "\n"))
    }
}
