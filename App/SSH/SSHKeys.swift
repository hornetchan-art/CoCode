import Crypto
import Foundation

/// The app's own Ed25519 key. Generated on first use; the private half never
/// leaves the Keychain. Add the public half to ~/.ssh/authorized_keys on the VPS.
enum SSHKeys {
    private static let account = "ssh-ed25519-private"

    static var privateKey: Curve25519.Signing.PrivateKey {
        switch Keychain.lookup(account) {
        case let .found(raw):
            if let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) { return key }
        case .unavailable:
            // Keychain not readable right now: use a throwaway key (login fails this once)
            // rather than overwriting the saved one every server trusts.
            return Curve25519.Signing.PrivateKey()
        case .missing:
            break
        }
        let key = Curve25519.Signing.PrivateKey()
        Keychain.set(key.rawRepresentation, for: account)
        return key
    }

    /// `ssh-ed25519 AAAA… cocode`, ready for authorized_keys.
    static var publicKeyLine: String {
        openSSHLine(publicKey: privateKey.publicKey.rawRepresentation)
    }

    static func openSSHLine(publicKey: Data, comment: String = "cocode") -> String {
        var blob = Data()
        func append(_ bytes: Data) {
            var length = UInt32(bytes.count).bigEndian
            blob.append(Data(bytes: &length, count: 4))
            blob.append(bytes)
        }
        append(Data("ssh-ed25519".utf8))
        append(publicKey)
        return "ssh-ed25519 \(blob.base64EncodedString()) \(comment)"
    }

    /// SHA256 fingerprint in the format `ssh-keygen -lf` prints.
    static func fingerprint(openSSHLine line: String) -> String {
        let parts = line.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return line }
        let digest = SHA256.hash(data: blob)
        let base64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(base64)"
    }
}
