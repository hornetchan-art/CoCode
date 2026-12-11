import Foundation

/// Checking and setting up a server: CoCode's scripts, Claude Code's settings, the
/// installer, the regular user and phone-approved sudo.
extension RemoteRunner {
    /// Logs in and runs `echo`; true if the server answered.
    func ping() async throws {
        let ping = try await run("echo cocode-ok", deadline: 60)
        guard ping.stdout.contains("cocode-ok") else {
            throw SSHError.remote(L.t("登录成功，但最简单的命令 echo 都没有正常返回。", "Logged in, but even a plain echo didn't come back.")
                                  + "\nexit \(ping.exitCode)\n" + String((ping.stdout + ping.stderr).prefix(600)))
        }
    }

    /// cocode-run version this app needs and ships (server/cocode-run VERSION).
    static let requiredVersion = 9
    static let rawBase = "https://raw.githubusercontent.com/hornetchan-art/CoCode/main/server/"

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
        let ping = try await run("echo cocode-ok", deadline: 60)
        guard ping.stdout.contains("cocode-ok") else {
            throw SSHError.remote(L.t("登录成功，但最简单的命令 echo 都没有正常返回。", "Logged in, but even a plain echo didn't come back.")
                                  + "\nexit \(ping.exitCode)\n" + String((ping.stdout + ping.stderr).prefix(600)))
        }
        // version runs `claude --version` and `node -v`, which are slow on small servers.
        return try await call(timeout: 120, "version")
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
        let output = try await run(script, deadline: 60).stdout
        var lines = output.components(separatedBy: "\n")
        let state = lines.isEmpty ? "NONE" : lines.removeFirst()
        if state == "NONE" { return InstallProgress(running: false, exitCode: nil, log: "") }
        let status = lines.isEmpty ? "" : lines.removeFirst()
        let code = Int(status.replacingOccurrences(of: "STATUS:", with: "").trimmingCharacters(in: .whitespaces))
        // Strip the installer's terminal colors.
        let log = lines.joined(separator: "\n").replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        return InstallProgress(running: state == "RUNNING", exitCode: code, log: log)
    }
}
