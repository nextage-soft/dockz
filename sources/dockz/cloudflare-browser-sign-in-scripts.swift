import Foundation

/// The guest side of signing in to Cloudflare through the browser, and
/// reading what the sign-in leaves behind.
///
/// `cloudflared tunnel login` cannot open a browser in the VM, so it prints
/// the sign-in URL to stderr, then long-polls Cloudflare (10 tries) until the
/// user picks a domain. It then writes cert.pem into $HOME/.cloudflared and
/// refuses to overwrite one that is already there (cloudflared source,
/// login.go and token/transfer.go, read 2026-12-21).
extension CloudflareExtension {
    static let loginPrefix = "https://dash.cloudflare.com/argotunnel?"
    static let loginMarker = "DOCKZ-CF-LOGIN"
    static let certMarker = "DOCKZ-CF-CERT"

    /// HOME of the login process. cert.pem lands in <home>/.cloudflared.
    static var loginHome: String { "\(stateDirectory)/login" }
    static var certFile: String { "\(stateDirectory)/cert.pem" }
    static let loginLog = "\(runDirectory)/login.log"
    static let loginPidfile = "\(runDirectory)/login.pid"

    /// What the sign-in's cert.pem holds. `apiToken` is the Bearer token
    /// cloudflared itself uses for every tunnel command.
    struct OriginCert: Equatable, CustomStringConvertible {
        let zoneID: String
        let accountID: String
        let apiToken: String

        /// Keeps the token out of any log line that prints a cert.
        var description: String { "OriginCert(zone: \(zoneID), account: \(accountID))" }
    }

    /// The JSON inside the "ARGO TUNNEL TOKEN" block. Older certs carry a
    /// private key and certificates as well: only that block is read. IDs
    /// become parts of API paths and the token an HTTP header, so both are
    /// checked here.
    static func parseOriginCert(_ text: String) -> OriginCert? {
        let begin = "-----BEGIN ARGO TUNNEL TOKEN-----", end = "-----END ARGO TUNNEL TOKEN-----"
        guard let start = text.range(of: begin),
              let stop = text.range(of: end, range: start.upperBound..<text.endIndex) else { return nil }
        let body = String(text[start.upperBound..<stop.lowerBound].filter { !$0.isWhitespace })
        guard let data = Data(base64Encoded: body),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let zone = json["zoneID"] as? String, let account = json["accountID"] as? String,
              let token = json["apiToken"] as? String,
              isCloudflareID(zone), isCloudflareID(account), isHeaderSafe(token) else { return nil }
        return OriginCert(zoneID: zone, accountID: account, apiToken: token)
    }

    static func isCloudflareID(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 64 && text.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    private static func isHeaderSafe(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 4096 && text.unicodeScalars.allSatisfy { $0.value > 32 && $0.value < 127 }
    }

    /// The first sign-in URL in cloudflared's output. Only https on
    /// Cloudflare's own sign-in page, with URL characters only: the Mac
    /// opens it in the browser without asking.
    static func loginURL(in log: String) -> URL? {
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~%=&?/:+")
        for word in log.split(whereSeparator: \.isWhitespace) where word.hasPrefix(loginPrefix) {
            guard word.unicodeScalars.allSatisfy(allowed.contains), let url = URL(string: String(word)),
                  url.scheme == "https", url.host == "dash.cloudflare.com", url.path == "/argotunnel"
            else { continue }
            return url
        }
        return nil
    }

    /// Starts `cloudflared tunnel login` detached: it waits for the user far
    /// longer than the guest shell's 30 s. A login left from before is
    /// stopped by its pidfile and its cert.pem deleted, or cloudflared would
    /// refuse to write the new one. A kept cert.pem from an earlier sign-in
    /// goes too, so only this sign-in's cert can be taken for it.
    static var loginScript: String {
        let home = ExtensionGuestScripts.quoted(loginHome)
        return """
        [ -x \(ExtensionGuestScripts.quoted(program)) ] || { echo '\(loginMarker)-ERR not installed'; exit 1; }
        mkdir -p \(ExtensionGuestScripts.quoted(runDirectory)) \(home)
        \(ExtensionGuestScripts.killByPidfile(loginPidfile))
        rm -f \(home)/.cloudflared/cert.pem \(ExtensionGuestScripts.quoted(certFile)) \(ExtensionGuestScripts.quoted(loginLog))
        \(ExtensionGuestScripts.startDetached("\(ExtensionGuestScripts.quoted(program)) tunnel login",
                                              pidfile: loginPidfile, log: loginLog, home: loginHome))
        echo \(loginMarker)-STARTED
        """
    }

    /// One poll: a finished cert.pem moves to state/cert.pem (0600), then
    /// whether the login still runs and the end of its output.
    static var loginPollScript: String {
        let fresh = ExtensionGuestScripts.quoted("\(loginHome)/.cloudflared/cert.pem")
        let kept = ExtensionGuestScripts.quoted(certFile)
        return """
        if [ -s \(fresh) ] && grep -q 'END ARGO TUNNEL TOKEN' \(fresh); then
          mv -f \(fresh) \(kept) && chmod 600 \(kept) && echo \(loginMarker)-CERT
        fi
        \(ExtensionGuestScripts.aliveByPidfile(loginPidfile))
        echo "\(loginMarker)-RUNNING $a"
        echo \(loginMarker)-LOG-BEGIN; tail -c 8192 \(ExtensionGuestScripts.quoted(loginLog)) 2>/dev/null; echo
        echo \(loginMarker)-LOG-END
        """
    }

    static var cancelLoginScript: String {
        "\(ExtensionGuestScripts.killByPidfile(loginPidfile)); rm -f \(ExtensionGuestScripts.quoted(loginLog))"
    }

    /// Signing out or leaving Quick mode in the VM: the named service stops
    /// and loses its token, quick processes and a login still waiting stop
    /// by their pidfiles, and the sign-in's cert.pem is deleted.
    static func signOutScript(_ definition: ExtensionDefinition) -> String {
        [ExtensionGuestScripts.withdraw(definition) ?? "",
         CloudflareQuickTunnels.stopAllScript(),
         cancelLoginScript,
         "rm -rf \(ExtensionGuestScripts.quoted(certFile)) \(ExtensionGuestScripts.quoted(loginHome))"]
            .joined(separator: "\n")
    }

    struct LoginPoll: Equatable {
        var certReady = false
        var running = false
        var url: URL?
    }

    static func parseLoginPoll(_ output: String) -> LoginPoll {
        var poll = LoginPoll()
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text == "\(loginMarker)-CERT" { poll.certReady = true }
            if text == "\(loginMarker)-RUNNING 1" { poll.running = true }
        }
        if let begin = output.range(of: "\(loginMarker)-LOG-BEGIN"),
           let end = output.range(of: "\(loginMarker)-LOG-END", range: begin.upperBound..<output.endIndex) {
            poll.url = loginURL(in: String(output[begin.upperBound..<end.lowerBound]))
        }
        return poll
    }

    static var readCertScript: String {
        let file = ExtensionGuestScripts.quoted(certFile)
        return """
        if [ -s \(file) ]; then echo \(certMarker)-BEGIN; cat \(file); echo; echo \(certMarker)-END
        else echo \(certMarker)-NONE; fi
        """
    }

    enum CertRead: Equatable {
        case found(OriginCert)
        /// The VM has no sign-in (its disk was rebuilt, or signed out).
        case missing
        /// The VM answered, but its sign-in is not one DockZ can use.
        case damaged
        /// No answer from the VM: nothing is known about its sign-in.
        case unreadable
    }

    static func parseCertRead(_ output: String) -> CertRead {
        if let begin = output.range(of: "\(certMarker)-BEGIN"),
           let end = output.range(of: "\(certMarker)-END", range: begin.upperBound..<output.endIndex) {
            return parseOriginCert(String(output[begin.upperBound..<end.lowerBound])).map(CertRead.found) ?? .damaged
        }
        return output.contains("\(certMarker)-NONE") ? .missing : .unreadable
    }
}
