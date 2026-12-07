import Citadel
import Crypto
import Foundation
import NIOCore
import NIOSSH

enum SSHError: LocalizedError {
    case hostKeyChanged(expected: String, got: String)
    case noPassword
    case remote(String)
    case badReply(String)
    /// A connection-level failure, already explained for the user.
    case connection(String)
    /// The task's run is ending and takes no more messages; follow up instead.
    case notRunning

    var errorDescription: String? {
        switch self {
        case let .hostKeyChanged(expected, got):
            return L.t("服务器的主机密钥变了，可能有人在中间拦截。原来是 \(SSHKeys.fingerprint(openSSHLine: expected))，现在是 \(SSHKeys.fingerprint(openSSHLine: got))。如果你重装过服务器，在服务器设置里点“忘记主机密钥”。",
                       "The server's host key changed, which can mean someone is intercepting the connection. Expected \(SSHKeys.fingerprint(openSSHLine: expected)), got \(SSHKeys.fingerprint(openSSHLine: got)). If you reinstalled the server, tap “Forget host key” in its settings.")
        case .noPassword: return L.t("还没填密码", "No password saved")
        case let .remote(message), let .connection(message): return message
        case .notRunning: return L.t("这一轮已经结束了。", "This run has ended.")
        case let .badReply(text): return L.t("服务器返回了看不懂的内容：", "Unexpected reply from the server: ") + String(text.prefix(300))
        }
    }
}

/// Output of one remote command.
struct CommandOutput {
    var stdout: String
    var stderr: String
    var exitCode: Int
}

/// One SSH connection to a server, reused for every command until it drops.
actor SSHSession {
    let server: Server
    private var client: SSHClient?
    /// A connect in progress, shared by every call that needs the connection meanwhile.
    private var connecting: Task<ClientBox, Error>?
    /// The host key presented on first connect, for the app to save.
    private(set) var learnedHostKey: String?
    /// The key every connection must present: the saved one, or the one seen on first
    /// connect. Reconnects in this session are held to it even before the app saves it.
    private var pinnedHostKey: String?

    init(server: Server) {
        self.server = server
        pinnedHostKey = server.hostKey
    }

    /// Runs a command. `input` is written to its stdin (used for secrets, which
    /// would otherwise show up in the server's process list).
    ///
    /// `idempotent: false` is for commands that must not run twice (the chat's shell
    /// commands). A dropped connection is then only retried when the command can't
    /// have started; otherwise the error says it may have run.
    func run(_ command: String, input: String? = nil, idempotent: Bool = true) async throws -> CommandOutput {
        if !idempotent, client != nil {
            // Check a possibly stale connection with a harmless command first, so the
            // real one doesn't need a retry.
            _ = try? await attempt("true", input: nil)
        }
        do {
            return try await attempt(command, input: input)
        } catch let error as SSHError {
            throw error // Host key or missing password: retrying won't help.
        } catch let first as StagedError where !idempotent && first.stage == .exec {
            throw SSHError.connection(Self.explain(first.underlying, stage: .exec, server: server) + "\n"
                + L.t("连接在命令执行期间断开，命令可能已经执行了，所以没有自动重试。",
                      "The connection dropped while the command ran, so it may have run; it wasn't retried."))
        } catch let first {
            // The connection may have gone stale while the app was in the background; retry once.
            try? await client?.close()
            client = nil
            do {
                return try await attempt(command, input: input)
            } catch let error as SSHError {
                throw error
            } catch let staged as StagedError {
                var text = Self.explain(staged.underlying, stage: staged.stage, server: server)
                if let earlier = first as? StagedError {
                    text += "\n" + L.t("第一次尝试：", "First attempt: ")
                        + (earlier.stage == .connect ? L.t("连接/登录", "connect/login") : L.t("执行命令", "run command"))
                        + " · " + String(describing: earlier.underlying)
                }
                throw SSHError.connection(text)
            }
        }
    }

    private enum Stage { case connect, exec }

    private struct StagedError: Error {
        let stage: Stage
        let underlying: Error
    }

    private func attempt(_ command: String, input: String?) async throws -> CommandOutput {
        let client: SSHClient
        do {
            client = try await connected()
        } catch let error as SSHError {
            throw error
        } catch {
            throw StagedError(stage: .connect, underlying: error)
        }
        do {
            if let input { return try await execute(command, input: input, on: client) }
            return try await execute(command, on: client)
        } catch {
            // Only forget it if no other call has reconnected meanwhile.
            if self.client === client { self.client = nil }
            try? await client.close()
            throw StagedError(stage: .exec, underlying: error)
        }
    }

    /// Turns SSH and socket errors into a sentence plus the raw error, so a
    /// report always says which step failed and why.
    private static func explain(_ error: Error, stage: Stage, server: Server) -> String {
        let raw = String(describing: error)
        let lower = raw.lowercased()
        var hint: String
        if error is SSHClientError || lower.contains("allauthenticationoptionsfailed") || lower.contains("invaliduserauthsignature") {
            hint = server.auth == .imported
                ? L.t("服务器拒绝登录。检查用户名，以及导入的私钥对应的公钥是否在该用户的 ~/.ssh/authorized_keys 里。",
                      "The server refused the login. Check the user name, and that the imported key's public half is in that user's ~/.ssh/authorized_keys.")
                : server.auth == .key
                ? L.t("服务器拒绝登录。检查用户名对不对，以及“设置”里这台手机的公钥有没有加到该用户的 ~/.ssh/authorized_keys（文件权限要是 600，~/.ssh 是 700）。",
                      "The server refused the login. Check the user name, and that this phone's public key from Settings is in that user's ~/.ssh/authorized_keys (mode 600, ~/.ssh mode 700).")
                : L.t("服务器拒绝登录：用户名或密码不对，或者服务器关闭了密码登录（PasswordAuthentication no）。",
                      "The server refused the login: wrong user or password, or password login is disabled (PasswordAuthentication no).")
        } else if lower.contains("keyexchangenegotiationfailure") || lower.contains("unsupportedversion") {
            hint = L.t("和服务器谈不拢加密算法。", "Couldn't agree on encryption algorithms with the server.")
        } else if lower.contains("connection refused") || lower.contains("econnrefused") {
            hint = L.t("连接被拒绝：端口不对，或者 SSH 服务没开。", "Connection refused: wrong port, or SSH isn't running.")
        } else if lower.contains("timeout") || lower.contains("timed out") {
            hint = L.t("连接超时：地址不对、防火墙挡住了，或者网络不通。", "Timed out: wrong address, a firewall, or no network.")
        } else if lower.contains("tcpshutdown") || lower.contains("eof") || lower.contains("ioonclosedchannel") || lower.contains("alreadyclosed") {
            hint = stage == .connect
                ? L.t("服务器在登录过程中断开了连接（常见原因：fail2ban 之类的防护封了 IP，或者 sshd 限制了登录方式）。",
                      "The server closed the connection during login (often fail2ban-style blocking, or sshd limiting login methods).")
                : L.t("登录成功了，但服务器在执行命令时断开了连接。常见原因：服务器的 ~/.bashrc 或 /etc/profile 里有 exit、exec、自动启动 tmux/screen 之类的语句；或者 sshd 限制了执行命令。可以用别的 SSH App 登录后运行 tail -n 30 /var/log/auth.log（或 journalctl -u ssh -n 30）看原因。",
                      "Logged in, but the server closed the connection while running the command. Common causes: exit, exec or auto-starting tmux/screen in ~/.bashrc or /etc/profile, or sshd restricting commands. Log in with another SSH app and run tail -n 30 /var/log/auth.log (or journalctl -u ssh -n 30) to see why.")
        } else if lower.contains("channelsetuprejected") || lower.contains("channelfailure") {
            hint = L.t("登录成功了，但服务器不让执行命令（检查 sshd 的 ForceCommand 或 authorized_keys 里的 command= 限制）。",
                       "Logged in, but the server won't run commands (check sshd ForceCommand or a command= restriction in authorized_keys).")
        } else {
            hint = stage == .connect ? L.t("连接或登录失败。", "Couldn't connect or log in.") : L.t("执行命令失败。", "Running the command failed.")
        }
        hint += "\n" + (stage == .connect ? L.t("阶段：连接/登录", "Step: connect/login") : L.t("阶段：执行命令", "Step: run command"))
        return hint + "\n" + L.t("详情：", "Details: ") + raw
    }

    func close() async {
        try? await client?.close()
        client = nil
    }

    private func connected() async throws -> SSHClient {
        if let client, client.isConnected { return client }
        if let connecting { return try await connecting.value.client }
        let task = Task { ClientBox(client: try await self.connect()) }
        connecting = task
        defer { connecting = nil }
        let client = try await task.value.client
        self.client = client
        return client
    }

    /// Lets the shared connect task hand back the (non-Sendable) client; it is only used inside this actor.
    private struct ClientBox: @unchecked Sendable {
        let client: SSHClient
    }

    private func connect() async throws -> SSHClient {
        let auth: SSHAuthenticationMethod
        switch server.auth {
        case .key:
            auth = .ed25519(username: server.user, privateKey: SSHKeys.privateKey)
        case .password:
            guard let password = Keychain.string(for: server.passwordAccount) else { throw SSHError.noPassword }
            auth = .passwordBased(username: server.user, password: password)
        case .imported:
            do {
                auth = ImportedKey.auth(username: server.user, key: try ImportedKey.load(for: server.id))
            } catch {
                throw SSHError.remote(error.localizedDescription)
            }
        }
        let expected = pinnedHostKey
        let validator = HostKeyCheck(expected: expected)
        do {
            let client = try await SSHClient.connect(
                host: server.host, port: server.port,
                authenticationMethod: auth,
                hostKeyValidator: .custom(validator),
                reconnect: .never,
                connectTimeout: .seconds(15)
            )
            learnedHostKey = validator.seen
            if pinnedHostKey == nil { pinnedHostKey = validator.seen }
            return client
        } catch {
            if let mismatch = validator.mismatch {
                throw SSHError.hostKeyChanged(expected: expected ?? "", got: mismatch)
            }
            throw error
        }
    }

    private func execute(_ command: String, input: String, on client: SSHClient) async throws -> CommandOutput {
        var stdout = ByteBuffer()
        var stderr = ByteBuffer()
        var exitCode = 0
        var finished = false
        do {
            try await client.withExec(command) { inbound, outbound in
                try await outbound.write(ByteBuffer(string: input))
                do {
                    for try await chunk in inbound {
                        switch chunk {
                        case var .stdout(buffer): stdout.writeBuffer(&buffer)
                        case var .stderr(buffer): stderr.writeBuffer(&buffer)
                        }
                    }
                } catch let failed as SSHClient.CommandFailed {
                    exitCode = failed.exitCode
                }
                finished = true
            }
        } catch ChannelError.alreadyClosed where finished {
            // withExec closes the channel after the command ends; the server usually
            // closed it first. The output is complete, so this isn't a failure.
        }
        return CommandOutput(stdout: String(buffer: stdout), stderr: String(buffer: stderr), exitCode: exitCode)
    }

    private func execute(_ command: String, on client: SSHClient) async throws -> CommandOutput {
        var stdout = ByteBuffer()
        var stderr = ByteBuffer()
        var exitCode = 0
        let stream = try await client.executeCommandStream(command)
        do {
            for try await chunk in stream {
                switch chunk {
                case var .stdout(buffer): stdout.writeBuffer(&buffer)
                case var .stderr(buffer): stderr.writeBuffer(&buffer)
                }
            }
        } catch let failed as SSHClient.CommandFailed {
            exitCode = failed.exitCode
        }
        return CommandOutput(stdout: String(buffer: stdout), stderr: String(buffer: stderr), exitCode: exitCode)
    }
}

/// Trust on first use, like ~/.ssh/known_hosts.
private final class HostKeyCheck: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let expected: String?
    private let lock = NSLock()
    private var _seen: String?
    private var _mismatch: String?

    init(expected: String?) {
        self.expected = expected
    }

    var seen: String? { lock.withLock { _seen } }
    var mismatch: String? { lock.withLock { _mismatch } }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let line = String(openSSHPublicKey: hostKey)
        lock.withLock { _seen = line }
        if let expected, !Self.sameKey(expected, line) {
            lock.withLock { _mismatch = line }
            validationCompletePromise.fail(SSHError.hostKeyChanged(expected: expected, got: line))
            return
        }
        validationCompletePromise.succeed(())
    }

    /// Compares type and key, ignoring any trailing comment.
    static func sameKey(_ a: String, _ b: String) -> Bool {
        a.split(separator: " ").prefix(2) == b.split(separator: " ").prefix(2)
    }
}
