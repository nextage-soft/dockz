import CryptoKit
import Foundation

/// Proof that a release was approved by whoever holds DockZ's update key, not
/// only uploaded to its GitHub page. The key stays on the maintainer's Mac
/// (update-key-cli.swift), so taking over the repository is not enough to
/// push an app to everyone.
///
/// What is signed names the version as well as the file: an older signed
/// release cannot be offered again under a newer number.
enum AppUpdateSignature {
    /// Ed25519 public keys, base64. More than one only while changing keys:
    /// a release with both lets older copies follow. None: this build cannot
    /// check a release, so it offers the release page only.
    static let publicKeys = ["YiCWOG1lE9zWvdyHh7xiX2E9fhKqvkq8qTBNuuiFPns="]

    static func statement(version: String, sha256: String) -> Data {
        Data("DockZ update\nversion \(version)\nsha256 \(sha256.lowercased())\n".utf8)
    }

    static func sign(version: String, sha256: String, with key: Curve25519.Signing.PrivateKey) throws -> String {
        try key.signature(for: statement(version: version, sha256: sha256)).base64EncodedString()
    }

    static func isValid(_ signature: String, version: String, sha256: String, keys: [String] = publicKeys) -> Bool {
        guard let signature = Data(base64Encoded: signature.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        let statement = statement(version: version, sha256: sha256)
        return keys.contains { key in
            guard let raw = Data(base64Encoded: key),
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { return false }
            return key.isValidSignature(signature, for: statement)
        }
    }
}
