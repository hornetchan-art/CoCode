import Citadel
import Crypto
import Foundation

/// A private key the user brings (a .pem or id_ed25519 file) instead of the app's own.
/// Kept in the Keychain as the text the user imported, plus an optional passphrase.
///
/// Supported: Ed25519 (OpenSSH format, with or without a passphrase, or PKCS#8) and
/// ECDSA P-256/384/521 (OpenSSH format without a passphrase, "EC PRIVATE KEY" or PKCS#8).
/// RSA isn't: the SSH library signs RSA only with SHA-1 (ssh-rsa), which OpenSSH 8.8
/// and later refuse by default.
enum ImportedKey {
    enum Key {
        case ed25519(Curve25519.Signing.PrivateKey)
        case p256(P256.Signing.PrivateKey)
        case p384(P384.Signing.PrivateKey)
        case p521(P521.Signing.PrivateKey)
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func keyAccount(_ server: UUID) -> String { "ssh-import-\(server.uuidString)" }
    static func passphraseAccount(_ server: UUID) -> String { "ssh-import-pass-\(server.uuidString)" }

    /// The imported key for `server`, ready to log in with.
    static func load(for server: UUID) throws -> Key {
        guard let text = Keychain.string(for: keyAccount(server)) else {
            throw Failure(message: L.t("这台服务器还没导入私钥（或者手机锁着读不了钥匙串）。在服务器设置里导入。",
                                       "No private key imported for this server (or the Keychain is locked). Import one in the server's settings."))
        }
        return try parse(text, passphrase: Keychain.string(for: passphraseAccount(server)))
    }

    static func auth(username: String, key: Key) -> SSHAuthenticationMethod {
        switch key {
        case let .ed25519(k): return .ed25519(username: username, privateKey: k)
        case let .p256(k): return .p256(username: username, privateKey: k)
        case let .p384(k): return .p384(username: username, privateKey: k)
        case let .p521(k): return .p521(username: username, privateKey: k)
        }
    }

    /// The public half as an authorized_keys line, to show and fingerprint.
    static func publicKeyLine(_ key: Key) -> String {
        switch key {
        case let .ed25519(k): return SSHKeys.openSSHLine(publicKey: k.publicKey.rawRepresentation, comment: "imported")
        case let .p256(k): return ecdsaLine("nistp256", k.publicKey.x963Representation)
        case let .p384(k): return ecdsaLine("nistp384", k.publicKey.x963Representation)
        case let .p521(k): return ecdsaLine("nistp521", k.publicKey.x963Representation)
        }
    }

    static func typeName(_ key: Key) -> String {
        switch key {
        case .ed25519: return "Ed25519"
        case .p256: return "ECDSA P-256"
        case .p384: return "ECDSA P-384"
        case .p521: return "ECDSA P-521"
        }
    }

    // MARK: - Parsing

    static func parse(_ raw: String, passphrase: String?) throws -> Key {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\r\n", with: "\n")
        let passphrase = passphrase.flatMap { $0.isEmpty ? nil : $0 }
        if text.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----") {
            return try parseOpenSSH(text, passphrase: passphrase)
        }
        if text.hasPrefix("-----BEGIN RSA PRIVATE KEY-----") || text.hasPrefix("ssh-rsa") {
            throw rsaUnsupported
        }
        if text.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----") || text.contains("Proc-Type: 4,ENCRYPTED") {
            throw Failure(message: L.t("这种加密的 PEM 不支持。先在电脑上去掉密码（ssh-keygen -p -f 密钥文件），或者换成 OpenSSH 格式的 Ed25519 密钥。",
                                       "This kind of encrypted PEM isn't supported. Remove the passphrase first (ssh-keygen -p -f keyfile), or use an OpenSSH-format Ed25519 key."))
        }
        if text.hasPrefix("-----BEGIN EC PRIVATE KEY-----") || text.hasPrefix("-----BEGIN PRIVATE KEY-----") {
            if let k = try? P256.Signing.PrivateKey(pemRepresentation: text) { return .p256(k) }
            if let k = try? P384.Signing.PrivateKey(pemRepresentation: text) { return .p384(k) }
            if let k = try? P521.Signing.PrivateKey(pemRepresentation: text) { return .p521(k) }
            if let k = ed25519PKCS8(text) { return .ed25519(k) }
            throw Failure(message: L.t("读不懂这个 PEM。支持 Ed25519 和 ECDSA（P-256/384/521）；RSA 不支持。",
                                       "Couldn't read this PEM. Ed25519 and ECDSA (P-256/384/521) are supported; RSA isn't."))
        }
        if text.hasPrefix("ssh-") || text.hasPrefix("ecdsa-") {
            throw Failure(message: L.t("这是公钥。要导入的是私钥（通常是没有 .pub 后缀的那个文件）。",
                                       "That's a public key. Import the private key (usually the file without .pub)."))
        }
        throw Failure(message: L.t("不是私钥文件。应该以 -----BEGIN … PRIVATE KEY----- 开头。",
                                   "Not a private key file. It should start with -----BEGIN … PRIVATE KEY-----."))
    }

    private static let rsaUnsupported = Failure(message: L.t(
        "RSA 密钥用不了：这个 App 的 SSH 库只会用 SHA-1 给 RSA 签名，新版 OpenSSH（8.8 起）默认拒绝。换一把 Ed25519 密钥（ssh-keygen -t ed25519），或者用 App 自己的密钥。",
        "RSA keys don't work: this app's SSH library signs RSA only with SHA-1, which OpenSSH 8.8 and later refuse by default. Use an Ed25519 key (ssh-keygen -t ed25519), or the app's own key."))

    private static func base64Body(_ text: String) -> Data? {
        let body = text.split(separator: "\n").filter { !$0.hasPrefix("-----") && !$0.contains(":") }.joined()
        return Data(base64Encoded: body)
    }

    /// openssh-key-v1: magic, cipher, kdf, kdf options, key count, public keys, private section.
    private static func parseOpenSSH(_ text: String, passphrase: String?) throws -> Key {
        guard let data = base64Body(text) else { throw malformed }
        var reader = Reader(data)
        let magic = Data("openssh-key-v1\0".utf8)
        guard reader.bytes(magic.count) == magic, let cipher = reader.string(), reader.string() != nil, reader.data() != nil,
              reader.uint32() == 1, let publicBlob = reader.data() else { throw malformed }
        var publicReader = Reader(publicBlob)
        guard let type = publicReader.string() else { throw malformed }
        switch type {
        case "ssh-ed25519":
            do {
                return .ed25519(try Curve25519.Signing.PrivateKey(sshEd25519: text, decryptionKey: passphrase.map { Data($0.utf8) }))
            } catch {
                if cipher != "none" {
                    throw Failure(message: passphrase == nil
                        ? L.t("这把密钥有密码，填上密码再导入。", "This key has a passphrase. Enter it, then import.")
                        : L.t("密码不对，或者解不开这把密钥。", "Wrong passphrase, or the key couldn't be decrypted."))
                }
                throw Failure(message: L.t("读不懂这把 Ed25519 密钥：", "Couldn't read this Ed25519 key: ") + String(describing: error))
            }
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard cipher == "none" else {
                throw Failure(message: L.t("带密码的 ECDSA 密钥不支持。先去掉密码（ssh-keygen -p -f 密钥文件），或者换成 Ed25519。",
                                           "ECDSA keys with a passphrase aren't supported. Remove it (ssh-keygen -p -f keyfile), or use Ed25519."))
            }
            guard let privateBlob = reader.data() else { throw malformed }
            var p = Reader(privateBlob)
            guard let check1 = p.uint32(), check1 == p.uint32(), p.string() == type, p.string() != nil, p.data() != nil,
                  let scalar = p.data() else { throw malformed }
            return try ecdsa(type: type, mpint: scalar)
        case "ssh-rsa":
            throw rsaUnsupported
        default:
            throw Failure(message: L.t("不支持的密钥类型：\(type)", "Unsupported key type: \(type)"))
        }
    }

    private static func ecdsa(type: String, mpint: Data) throws -> Key {
        // An SSH mpint may carry a leading zero byte; the raw scalar is fixed-width.
        var bytes = mpint.drop { $0 == 0 }
        do {
            switch type {
            case "ecdsa-sha2-nistp256":
                bytes = Data(repeating: 0, count: max(0, 32 - bytes.count)) + bytes
                return .p256(try P256.Signing.PrivateKey(rawRepresentation: bytes))
            case "ecdsa-sha2-nistp384":
                bytes = Data(repeating: 0, count: max(0, 48 - bytes.count)) + bytes
                return .p384(try P384.Signing.PrivateKey(rawRepresentation: bytes))
            default:
                bytes = Data(repeating: 0, count: max(0, 66 - bytes.count)) + bytes
                return .p521(try P521.Signing.PrivateKey(rawRepresentation: bytes))
            }
        } catch {
            throw malformed
        }
    }

    /// PKCS#8 Ed25519 ("-----BEGIN PRIVATE KEY-----" from openssl genpkey): a fixed
    /// 16-byte header, then the 32-byte seed.
    private static func ed25519PKCS8(_ text: String) -> Curve25519.Signing.PrivateKey? {
        let header = Data([0x30, 0x2E, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20])
        guard let der = base64Body(text), der.count == 48, der.prefix(16) == header else { return nil }
        return try? Curve25519.Signing.PrivateKey(rawRepresentation: der.suffix(32))
    }

    private static let malformed = Failure(message: L.t("密钥文件格式不对或者不完整。", "The key file is malformed or incomplete."))

    private static func ecdsaLine(_ curve: String, _ point: Data) -> String {
        var blob = Data()
        for part in [Data("ecdsa-sha2-\(curve)".utf8), Data(curve.utf8), point] {
            var length = UInt32(part.count).bigEndian
            blob.append(Data(bytes: &length, count: 4))
            blob.append(part)
        }
        return "ecdsa-sha2-\(curve) \(blob.base64EncodedString()) imported"
    }

    /// Reads SSH wire format: uint32 lengths and length-prefixed strings.
    private struct Reader {
        private let bytesStore: Data
        private var offset = 0

        init(_ data: Data) { bytesStore = Data(data) }

        mutating func bytes(_ count: Int) -> Data? {
            guard count >= 0, offset + count <= bytesStore.count else { return nil }
            defer { offset += count }
            return bytesStore.subdata(in: offset ..< offset + count)
        }

        mutating func uint32() -> UInt32? {
            bytes(4).map { $0.reduce(0) { $0 << 8 | UInt32($1) } }
        }

        mutating func data() -> Data? {
            guard let length = uint32(), length <= 1 << 20 else { return nil }
            return bytes(Int(length))
        }

        mutating func string() -> String? {
            data().flatMap { String(data: $0, encoding: .utf8) }
        }
    }
}
