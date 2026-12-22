import Foundation

/// The few Cloudflare API v4 calls the Cloudflare Tunnel extension needs,
/// over URLSession (no SDK). Blocking: callers run on a background queue.
///
/// The token is the one inside the browser sign-in's cert.pem, the same
/// cloudflared uses for its own tunnel commands. Which of these calls it
/// may make beyond those (the tunnel's remote configuration, reading and
/// deleting DNS records) is not documented: a refusal is reported, never
/// worked around.
struct CloudflareAPIClient {
    static let base = URL(string: "https://api.cloudflare.com/client/v4")!

    struct APIError: LocalizedError {
        let message: String
        let codes: [Int]
        /// HTTP status, 0 when the request never got an answer.
        var status: Int = 0
        var errorDescription: String? { message }

        /// The same error, saying which step it came from, so a refusal
        /// names the permission that is missing.
        func during(_ step: String) -> APIError {
            APIError(message: "\(step): \(message)", codes: codes, status: status)
        }

        /// The token may not make this call: HTTP 403, or Cloudflare's
        /// authentication error codes (10000, 9109).
        var isPermissionDenied: Bool {
            status == 403 || codes.contains(10000) || codes.contains(9109)
        }
    }

    let token: String
    var timeout: TimeInterval = 30

    struct Zone: Equatable {
        let id: String
        let name: String
        let accountID: String
    }

    struct DNSRecord: Equatable {
        let id: String
        let name: String
    }

    // MARK: - Calls

    /// The zone the user picked on the sign-in page (a cert holds one).
    /// Public hostnames are <label>.<zone>: Cloudflare's free certificate
    /// covers the zone and one level below it, not deeper (a.b.zone needs a
    /// paid certificate).
    func zone(id: String) throws -> Zone {
        guard let zone = (try call("GET", "zones/\(id)") as? [String: Any]).flatMap(Self.parseZone) else {
            throw APIError(message: "Cloudflare did not return the domain of this sign-in.", codes: [])
        }
        return zone
    }

    /// An existing tunnel of that name (not deleted), else nil.
    func tunnel(named name: String, account: String) throws -> String? {
        let result = try call("GET", "accounts/\(account)/cfd_tunnel", query: ["name": name, "is_deleted": "false"])
        return (result as? [[String: Any]])?.first?["id"] as? String
    }

    /// A tunnel whose configuration lives at Cloudflare (`config_src`
    /// cloudflare), so DockZ sets its ingress through the API and cloudflared
    /// in the VM needs only the tunnel token.
    func createTunnel(named name: String, account: String) throws -> String {
        let result = try call("POST", "accounts/\(account)/cfd_tunnel",
                              body: ["name": name, "config_src": "cloudflare"])
        guard let id = (result as? [String: Any])?["id"] as? String else {
            throw APIError(message: "Cloudflare did not return the new tunnel.", codes: [])
        }
        return id
    }

    func tunnelToken(_ tunnel: String, account: String) throws -> String {
        guard let token = try call("GET", "accounts/\(account)/cfd_tunnel/\(tunnel)/token") as? String,
              !token.isEmpty else {
            throw APIError(message: "Cloudflare did not return the tunnel token.", codes: [])
        }
        return token
    }

    /// Replaces the tunnel's routes. Anything not listed gets a 404.
    func setIngress(_ ingress: [CloudflareRoutePlan.IngressRule], tunnel: String, account: String) throws {
        var rules: [[String: Any]] = ingress.map { rule in
            var entry: [String: Any] = ["hostname": rule.hostname, "service": rule.service]
            if rule.noTLSVerify { entry["originRequest"] = ["noTLSVerify": true] }
            return entry
        }
        rules.append(["service": "http_status:404"])
        _ = try call("PUT", "accounts/\(account)/cfd_tunnel/\(tunnel)/configurations",
                     body: ["config": ["ingress": rules]])
    }

    func deleteTunnel(_ tunnel: String, account: String) throws {
        _ = try? call("DELETE", "accounts/\(account)/cfd_tunnel/\(tunnel)/connections")
        _ = try call("DELETE", "accounts/\(account)/cfd_tunnel/\(tunnel)")
    }

    /// CNAME records that point at DockZ's own tunnel, so DockZ made them.
    /// The type and target are checked here again, not only by the query:
    /// if the API ever ignored the filter, the user's other records must
    /// still never be taken for DockZ's (they get deleted on leave).
    func tunnelRecords(zone: String, tunnel: String) throws -> [DNSRecord] {
        let result = try call("GET", "zones/\(zone)/dns_records",
                              query: ["type": "CNAME", "content": Self.tunnelTarget(tunnel), "per_page": "500"])
        return Self.parseTunnelRecords(result, tunnel: tunnel)
    }

    static func parseTunnelRecords(_ result: Any?, tunnel: String) -> [DNSRecord] {
        let target = tunnelTarget(tunnel)
        return (result as? [[String: Any]] ?? []).compactMap { record in
            guard record["type"] as? String == "CNAME",
                  (record["content"] as? String)?.lowercased() == target,
                  let id = record["id"] as? String, let name = record["name"] as? String else { return nil }
            return DNSRecord(id: id, name: name.lowercased())
        }
    }

    /// Points a hostname at the tunnel, as `cloudflared tunnel route dns`
    /// does (cfapi/hostname.go): Cloudflare makes the proxied CNAME. A record
    /// of that name already there is never overwritten. Asking again for a
    /// name already routed here answers "unchanged", not an error.
    func routeHostname(_ hostname: String, zone: String, tunnel: String) throws {
        _ = try call("PUT", "zones/\(zone)/tunnels/\(tunnel)/routes", body: Self.routeBody(hostname))
    }

    static func routeBody(_ hostname: String) -> [String: Any] {
        ["type": "dns", "user_hostname": hostname, "overwrite_existing": false]
    }

    func deleteRecord(_ id: String, zone: String) throws {
        _ = try call("DELETE", "zones/\(zone)/dns_records/\(id)")
    }

    static func tunnelTarget(_ tunnel: String) -> String {
        "\(tunnel.lowercased()).cfargotunnel.com"
    }

    /// Cloudflare's code when a record of that name already exists.
    static let recordExistsCodes: Set<Int> = [81053, 81057, 81058]

    // MARK: - Plumbing

    static func parseZone(_ object: [String: Any]) -> Zone? {
        guard let id = object["id"] as? String, let name = object["name"] as? String,
              let account = (object["account"] as? [String: Any])?["id"] as? String else { return nil }
        return Zone(id: id, name: name, accountID: account)
    }

    /// The `result` of a v4 envelope, or the API's own error message.
    static func parseEnvelope(_ data: Data, status: Int) throws -> Any? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError(message: "Cloudflare answered HTTP \(status) without JSON.", codes: [], status: status)
        }
        if object["success"] as? Bool == true { return object["result"] }
        let errors = object["errors"] as? [[String: Any]] ?? []
        let text = errors.compactMap { $0["message"] as? String }.joined(separator: " ")
        throw APIError(message: text.isEmpty ? "Cloudflare refused the request (HTTP \(status))." : text,
                       codes: errors.compactMap { $0["code"] as? Int }, status: status)
    }

    private func call(_ method: String, _ path: String, query: [String: String] = [:],
                      body: [String: Any]? = nil) throws -> Any? {
        var components = URLComponents(url: Self.base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var request = URLRequest(url: components.url!, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("DockZ", forHTTPHeaderField: "User-Agent")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let semaphore = DispatchSemaphore(value: 0)
        var answer: (Data?, URLResponse?, Error?)
        URLSession.shared.dataTask(with: request) { data, response, error in
            answer = (data, response, error)
            semaphore.signal()
        }.resume()
        semaphore.wait()
        if let error = answer.2 { throw APIError(message: error.localizedDescription, codes: []) }
        let status = (answer.1 as? HTTPURLResponse)?.statusCode ?? 0
        return try Self.parseEnvelope(answer.0 ?? Data(), status: status)
    }
}
