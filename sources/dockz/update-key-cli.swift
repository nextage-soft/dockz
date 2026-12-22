import AppKit
import CryptoKit
import Foundation

/// Maintainer commands for the key that signs releases, kept in the login
/// Keychain. Neither the key nor anything derived from it but signatures and
/// the public key is ever printed.
///
///     DockzApp update-key create            makes the key, prints the public key
///     DockzApp update-key public            prints the public key
///     DockzApp update-key backup            private key to the clipboard, for a password manager
///     DockzApp update-key restore           private key back from the clipboard
///     DockzApp update-key sign <dmg> <version>
enum UpdateKeyCLI {
    private static let service = "DockZ release signing"
    private static let account = "update-key"

    static func run(arguments: [String]) -> Never {
        switch arguments.first {
        case "create":
            guard KeychainSecrets.read(service: service, account: account) == nil else {
                fail("there is a key already. Replacing it would lock out every DockZ that trusts it.")
            }
            save(Curve25519.Signing.PrivateKey())
        case "public":
            print(key().publicKey.rawRepresentation.base64EncodedString())
        case "backup":
            let secret = key().rawRepresentation.base64EncodedString()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(secret, forType: .string)
            // Asks clipboard managers not to remember it.
            NSPasteboard.general.setString("", forType: .init("org.nspasteboard.ConcealedType"))
            print("The private key is on the clipboard. Paste it into your password manager, then copy something else.")
        case "restore":
            guard KeychainSecrets.read(service: service, account: account) == nil else { fail("there is a key already.") }
            guard let text = NSPasteboard.general.string(forType: .string),
                  let raw = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else {
                fail("the clipboard does not hold an update key.")
            }
            save(key)
        case "sign":
            guard arguments.count == 3 else { fail("usage: update-key sign <dmg> <version>") }
            let key = key()
            // Signing with a key no DockZ trusts would look fine and never work.
            guard AppUpdateSignature.publicKeys.contains(key.publicKey.rawRepresentation.base64EncodedString()) else {
                fail("this key is not in AppUpdateSignature.publicKeys.")
            }
            do {
                let digest = try VerifiedDownload.sha256(of: URL(fileURLWithPath: arguments[1]))
                print(try AppUpdateSignature.sign(version: arguments[2], sha256: digest, with: key))
            } catch { fail(error.localizedDescription) }
        default:
            fail("usage: update-key create | public | backup | restore | sign <dmg> <version>")
        }
        exit(0)
    }

    private static func key() -> Curve25519.Signing.PrivateKey {
        guard let text = KeychainSecrets.read(service: service, account: account), let raw = Data(base64Encoded: text),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else {
            fail("no update key in this Mac's Keychain, or access was refused.")
        }
        return key
    }

    private static func save(_ key: Curve25519.Signing.PrivateKey) {
        guard KeychainSecrets.write(key.rawRepresentation.base64EncodedString(), service: service, account: account) else {
            fail("the Keychain refused to keep the key.")
        }
        print(key.publicKey.rawRepresentation.base64EncodedString())
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("error: \(message)\n".utf8))
        exit(1)
    }
}
