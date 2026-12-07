import Crypto
import Foundation

/// sudo on a server only after the user approves on this phone. Set up as root puts
/// server/cocode-sudo and a key on the server; the same key stays in this phone's
/// Keychain. Each sudo shows up as a "Sudo" approval, and allowing it signs the exact
/// request with the key, which the task user on the server can't read or forge.
enum SudoApproval {
    private static let domain = Data("cocode-sudo-allow\n".utf8)

    static func account(_ server: UUID) -> String { "sudo-key-\(server.uuidString)" }

    /// The key shared with `server`; created on first use when `create` is set.
    /// nil when the Keychain can't be read right now (or there's no key yet).
    static func key(for server: UUID, create: Bool = false) -> Data? {
        switch Keychain.lookup(account(server)) {
        case let .found(data):
            return data
        case .unavailable:
            return nil
        case .missing:
            guard create else { return nil }
            let fresh = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            Keychain.set(fresh, for: account(server))
            // Only hand out a key the Keychain really kept, or approvals would never verify.
            if case let .found(saved) = Keychain.lookup(account(server)) { return saved }
            return nil
        }
    }

    /// What cocode-sudo asks to run, read from the exact bytes it will check the signature against.
    struct Request {
        var argv: [String]
        var user: String
        var cwd: String
        var host: String
        var message: Data

        var commandLine: String { argv.map(Self.quote).joined(separator: " ") }

        private static func quote(_ arg: String) -> String {
            let plain = !arg.isEmpty && arg.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_./=:,+@%".contains($0)) }
            return plain ? arg : "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
    }

    static func parse(_ request: ApprovalRequest) -> Request? {
        guard request.tool == "Sudo", let encoded = request.input["message"]?.stringValue,
              let message = Data(base64Encoded: encoded), let json = try? JSONValue.decode(message),
              let argv = json["argv"]?.arrayValue?.compactMap(\.stringValue), !argv.isEmpty else { return nil }
        return Request(argv: argv, user: json["user"]?.stringValue ?? "root", cwd: json["cwd"]?.stringValue ?? "",
                       host: json["host"]?.stringValue ?? "", message: message)
    }

    /// HMAC-SHA256 over the request, hex: what cocode-sudo accepts as "the user allowed this".
    static func signature(for request: Request, server: UUID) -> String? {
        guard let key = key(for: server) else { return nil }
        let code = HMAC<SHA256>.authenticationCode(for: domain + request.message, using: SymmetricKey(data: key))
        return Data(code).map { String(format: "%02x", $0) }.joined()
    }
}
