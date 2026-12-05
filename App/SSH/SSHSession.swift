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

    var errorDescription: String? {
        switch self {
        case let .hostKeyChanged(expected, got):
            return L.t("服务器的主机密钥变了，可能有人在中间拦截。原来是 \(SSHKeys.fingerprint(openSSHLine: expected))，现在是 \(SSHKeys.fingerprint(openSSHLine: got))。如果你重装过服务器，在服务器设置里点“忘记主机密钥”。",
                       "The server's host key changed, which can mean someone is intercepting the connection. Expected \(SSHKeys.fingerprint(openSSHLine: expected)), got \(SSHKeys.fingerprint(openSSHLine: got)). If you reinstalled the server, tap “Forget host key” in its settings.")
        case .noPassword: return L.t("还没填密码", "No password saved")
        case let .remote(message): return message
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
    /// The host key presented on first connect, for the app to save.
    private(set) var learnedHostKey: String?

    init(server: Server) {
        self.server = server
    }

    func run(_ command: String) async throws -> CommandOutput {
        do {
            return try await execute(command, on: try await connected())
        } catch let error as SSHError {
            throw error
        } catch {
            // The connection may have gone stale while the app was in the background; retry once.
            try? await client?.close()
            client = nil
            return try await execute(command, on: try await connected())
        }
    }

    func close() async {
        try? await client?.close()
        client = nil
    }

    private func connected() async throws -> SSHClient {
        if let client, client.isConnected { return client }
        let auth: SSHAuthenticationMethod
        switch server.auth {
        case .key:
            auth = .ed25519(username: server.user, privateKey: SSHKeys.privateKey)
        case .password:
            guard let password = Keychain.string(for: server.passwordAccount) else { throw SSHError.noPassword }
            auth = .passwordBased(username: server.user, password: password)
        }
        let validator = HostKeyCheck(expected: server.hostKey)
        do {
            let client = try await SSHClient.connect(
                host: server.host, port: server.port,
                authenticationMethod: auth,
                hostKeyValidator: .custom(validator),
                reconnect: .never,
                connectTimeout: .seconds(15)
            )
            learnedHostKey = validator.seen
            self.client = client
            return client
        } catch {
            if let mismatch = validator.mismatch {
                throw SSHError.hostKeyChanged(expected: server.hostKey ?? "", got: mismatch)
            }
            throw error
        }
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
