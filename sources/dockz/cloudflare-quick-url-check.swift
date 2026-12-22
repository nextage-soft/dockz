import Foundation

/// A Quick address is shown only once it resolves on the internet.
///
/// cloudflared prints its trycloudflare.com address as soon as it is handed
/// out, seconds before Cloudflare publishes the DNS record. Opening it then
/// gets "no such host", and macOS (and Tailscale's resolver on the Mac)
/// keep that answer for minutes, so the link fails on this Mac while it
/// works everywhere else. The check runs in the VM and asks
/// trycloudflare.com's own name servers: the VM's resolver is the Mac
/// (192.168.64.1), and a public resolver (1.1.1.1, 8.8.8.8) keeps a "no
/// such host" for the zone's 60 s negative TTL, so asking either too early
/// plants the very answer this avoids (measured 2026-12-21: a link took
/// 2 min to show). The zone's own servers do not cache: they answer as soon
/// as the record exists.
extension CloudflareQuickTunnels {
    static let resolvers = ["kevin.ns.cloudflare.com", "marjory.ns.cloudflare.com"]
    static let checkMarker = "DOCKZ-CF-QUICK-OK"

    /// Lines that print `<marker> <url>` for each address that resolves.
    /// Only addresses `url(in:)` accepts reach the shell line.
    static func checkScript(_ urls: [String]) -> String {
        urls.filter { url(in: $0) == $0 }.map { address in
            let host = ExtensionGuestScripts.quoted(String(address.dropFirst("https://".count)))
            let lookups = resolvers.map { "nslookup \(host) \($0) >/dev/null 2>&1" }.joined(separator: " || ")
            return "if \(lookups); then echo \(checkMarker) \(ExtensionGuestScripts.quoted(address)); fi"
        }.joined(separator: "\n")
    }

    static func parseCheck(_ output: String) -> Set<String> {
        Set(output.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let parts = line.split(separator: " ")
            guard parts.count == 2, parts[0] == checkMarker else { return nil }
            let address = String(parts[1])
            return url(in: address) == address ? address : nil
        })
    }

    /// The addresses to show: those of processes running as wanted that
    /// resolved.
    static func shown(_ urls: [String: [Int: String]], resolved: Set<String>) -> [String: [Int: String]] {
        urls.compactMapValues { ports -> [Int: String]? in
            let kept = ports.filter { resolved.contains($0.value) }
            return kept.isEmpty ? nil : kept
        }
    }
}

extension ExtensionStore {
    /// While an address does not resolve yet, it is asked about again after
    /// this, not at the next 20 s pass. Publishing takes a few seconds.
    static let quickResolveRetry: TimeInterval = 3
    /// After this long an address is asked about on the regular passes only.
    static let quickResolveFastWindow: TimeInterval = 90

    /// Shows the addresses that resolve, and checks the others in the VM.
    /// The spare's address is checked too, though not shown: a join takes
    /// the spare only once it resolves, so its link works at once.
    func showResolvedQuickURLs(_ urls: [String: [Int: String]], spare: String?,
                               connect: @escaping DockerAPIClient.VsockConnect) {
        let state = cloudflare
        let all = Set(urls.values.flatMap(\.values)).union([spare].compactMap { $0 })
        state.quickResolved.formIntersection(all)
        state.quickFirstSeen = state.quickFirstSeen.filter { all.contains($0.key) }
        let shown = CloudflareQuickTunnels.shown(urls, resolved: state.quickResolved)
        if state.quickURLs != shown { state.quickURLs = shown }
        let waiting = all.subtracting(state.quickResolved).sorted()
        guard !waiting.isEmpty, !state.quickChecking else { return }
        let now = Date()
        for url in waiting where state.quickFirstSeen[url] == nil { state.quickFirstSeen[url] = now }
        state.quickChecking = true
        let asked = session
        let script = CloudflareQuickTunnels.checkScript(waiting)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let resolved = Self.runShell(script, connect: connect).map(CloudflareQuickTunnels.parseCheck) ?? []
            DispatchQueue.main.async {
                guard let self else { return }
                state.quickChecking = false
                guard self.session == asked else { return }
                state.quickResolved.formUnion(resolved)
                let latest = CloudflareQuickTunnels.shown(urls, resolved: state.quickResolved)
                if !resolved.isEmpty, state.quickURLs != latest { state.quickURLs = latest }
                let soon = waiting.contains {
                    !resolved.contains($0) && now.timeIntervalSince(state.quickFirstSeen[$0] ?? now)
                        < Self.quickResolveFastWindow
                }
                guard soon else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.quickResolveRetry) { [weak self] in
                    self?.syncJoins()
                }
            }
        }
    }
}
