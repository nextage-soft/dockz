import Foundation

/// Cloudflare Tunnel, in one of two modes the user picks on the card.
///
/// Account: the user signs in through the browser (`cloudflared tunnel
/// login`, run in the VM) and picks a domain there. DockZ makes one tunnel
/// for this Mac, runs cloudflared in the VM with that tunnel's token, and for
/// each joined container sets a route and a DNS record <label>.<domain>
/// through the API, with the token inside the sign-in's cert.pem.
///
/// Quick: no account. One `cloudflared tunnel --url` per public port, each
/// with a random trycloudflare.com address that changes on restart.
///
/// Nothing secret is kept on the Mac's disk: cert.pem stays in the VM's
/// extension state and is read into memory when the API is needed. The
/// tunnel token goes into the VM on tmpfs only, fetched again after each
/// VM boot (the plan, 2026-12-21).
enum CloudflareExtension {
    static let id = "cloudflared"
    /// cloudflared's metrics server, inside the VM only. /ready answers
    /// with the number of connections to Cloudflare.
    static let metrics = "127.0.0.1:20241"
    /// Everything cloudflared keeps on tmpfs: gone at each VM boot.
    static let runDirectory = "/run/dockz-ext/cloudflared"
    static let tokenFile = "\(runDirectory)/token"
    static var stateDirectory: String { "\(ExtensionCatalog.guestRoot)/\(id)/state" }
    static var program: String { "\(ExtensionCatalog.guestRoot)/\(id)/current/cloudflared" }

    /// extensions.json settings keys (nothing secret).
    static let modeKey = "mode"
    /// Hostnames whose DNS record DockZ could not delete (the sign-in may
    /// not), comma separated, listed on the card until dismissed.
    static let leftRecordsKey = "leftRecords"

    enum Mode: String {
        case account, quick
    }

    /// nil: neither mode is on.
    static func mode(_ settings: [String: String]?) -> Mode? {
        settings?[modeKey].flatMap(Mode.init(rawValue:))
    }

    static func leftRecords(_ settings: [String: String]?) -> [String] {
        (settings?[leftRecordsKey] ?? "").split(separator: ",").map(String.init)
    }

    /// The signed-in account, from extensions.json settings (none secret).
    struct Account: Equatable {
        static let zoneKey = "zone", zoneIDKey = "zoneID", accountIDKey = "accountID", tunnelIDKey = "tunnelID"
        /// Fingerprint of the ingress and DNS last applied, so the API is
        /// called only when something changed.
        static let appliedKey = "applied"
        /// Hostnames DockZ routed to its tunnel, comma separated. Only these
        /// count as DockZ's: a name whose route failed is a record of the
        /// user's own, never listed as DockZ's or shown as a public URL.
        static let routedKey = "routed"

        let zone: String
        let zoneID: String
        let accountID: String
        let tunnelID: String

        /// Settings written before the mode existed count as signed out.
        init?(settings: [String: String]?) {
            guard let settings, CloudflareExtension.mode(settings) == .account,
                  let zone = settings[Self.zoneKey], let zoneID = settings[Self.zoneIDKey],
                  let accountID = settings[Self.accountIDKey], let tunnelID = settings[Self.tunnelIDKey]
            else { return nil }
            self.zone = zone
            self.zoneID = zoneID
            self.accountID = accountID
            self.tunnelID = tunnelID
        }

        init(zone: String, zoneID: String, accountID: String, tunnelID: String) {
            self.zone = zone
            self.zoneID = zoneID
            self.accountID = accountID
            self.tunnelID = tunnelID
        }

        var settings: [String: String] {
            [CloudflareExtension.modeKey: Mode.account.rawValue, Self.zoneKey: zone, Self.zoneIDKey: zoneID,
             Self.accountIDKey: accountID, Self.tunnelIDKey: tunnelID]
        }

        static func routedHostnames(_ settings: [String: String]?) -> [String] {
            (settings?[routedKey] ?? "").split(separator: ",").map(String.init)
        }
    }

    // MARK: - Guest

    static let readyMarker = "DOCKZ-CF-READY"
    static let probeMarker = "DOCKZ-CF-PROBE"

    /// The number of live connections to Cloudflare, "-" when cloudflared
    /// does not answer (not set up, starting, or no internet).
    static let guestStateScript = """
    r=$(wget -q -T 2 -O- http://\(metrics)/ready 2>/dev/null)
    n=$(printf '%s' "$r" | sed -n 's/.*"readyConnections":\\([0-9]*\\).*/\\1/p')
    echo "\(readyMarker) ${n:--}"
    """

    /// /ready fails while there is no connection yet, so whether cloudflared
    /// itself is alive is asked of /metrics. Its tunnel id comes from the
    /// token, which an update does not touch: no identity to compare.
    static let health = ExtensionHealthSpec(
        script: "wget -q -T 2 -O /dev/null http://\(metrics)/metrics 2>/dev/null && echo \(aliveMarker)\n"
            + guestStateScript,
        parse: { output in
            .init(answers: output.contains(aliveMarker), connected: (parseReady(output) ?? 0) > 0)
        })
    static let aliveMarker = "DOCKZ-CF-ALIVE"

    static func parseReady(_ output: String) -> Int? {
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ")
            if fields.count == 2, fields[0] == readyMarker { return Int(fields[1]) }
        }
        return nil
    }

    /// Asks each port what it speaks. HTTPS is tried first: a TLS port
    /// answers plain HTTP with an HTTP error page (nginx: 400), which would
    /// pass for HTTP.
    static func probeScript(_ probes: [CloudflareRoutePlan.Probe]) -> String {
        probes.map { probe in
            let target = "\(probe.address):\(probe.port)"
            return """
            if wget -q -T 2 -S --no-check-certificate -O /dev/null https://\(target)/ 2>&1 | grep -q '^ *HTTP/'; then s=https
            elif wget -q -T 2 -S -O /dev/null http://\(target)/ 2>&1 | grep -q '^ *HTTP/'; then s=http
            else s=none; fi
            echo "\(probeMarker) \(probe.containerID) \(probe.port) $s"
            """
        }.joined(separator: "\n")
    }

    /// containerID → port → scheme.
    static func parseProbes(_ output: String) -> [String: [Int: PortScheme]] {
        var result: [String: [Int: PortScheme]] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count == 4, fields[0] == probeMarker, let port = Int(fields[2]),
                  let scheme = PortScheme(rawValue: fields[3]) else { continue }
            result[fields[1], default: [:]][port] = scheme
        }
        return result
    }

    /// Probed addresses are container IPs and ports from Docker: checked
    /// again here since they become part of a shell line.
    static func isProbeSafe(_ probe: CloudflareRoutePlan.Probe) -> Bool {
        VMNetworkInterface.parseIPv4(probe.address) != nil && (1...65535).contains(probe.port)
            && probe.containerID.allSatisfy { $0.isHexDigit }
    }
}
