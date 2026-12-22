import Foundation

/// Turning a Cloudflare mode on and off, and what the UI reads of it.
/// Signing in lives in cloudflare-browser-sign-in-actions.swift.
extension ExtensionStore {
    /// Quick mode: random trycloudflare.com addresses, no account.
    func useQuickTunnels() {
        let id = CloudflareExtension.id
        guard CloudflareExtension.mode(config.settings[id]) == nil, cloudflare.busy == nil,
              !cloudflare.signingIn, allowChange() else { return }
        var settings = [CloudflareExtension.modeKey: CloudflareExtension.Mode.quick.rawValue]
        settings[CloudflareExtension.leftRecordsKey] = config.settings[id]?[CloudflareExtension.leftRecordsKey]
        config.settings[id] = settings
        saveConfig()
        cloudflare.message = nil
        HostLog.write("extensions: cloudflare quick tunnels on")
        syncJoins()
    }

    /// Signs out (Account) or stops Quick tunnels. Account: takes down what
    /// DockZ made at Cloudflare (routes, DNS records it may delete, the
    /// tunnel), each step tried on its own so one refusal does not keep the
    /// rest. Then, in the VM, stops cloudflared and deletes the sign-in.
    /// The joined containers and their names are kept for later.
    ///
    /// The sign-in that can take the tunnel down is in the VM. Without the
    /// VM nothing is changed, not even here: forgetting the account would
    /// leave its tunnel and DNS records at Cloudflare with nobody knowing.
    /// `done` is always called, with whether it was taken down.
    func disconnectCloudflare(then done: ((Bool) -> Void)? = nil) {
        let state = cloudflare
        guard state.busy == nil, allowChange() else {
            done?(false)
            return
        }
        let quick = CloudflareExtension.mode(config.settings[CloudflareExtension.id]) == .quick
        state.busy = quick ? "Stopping Quick tunnels…" : "Signing out…"
        // A sync pass already running could start cloudflared again or
        // write its results after the sign-out. New passes wait while busy.
        afterCloudflareSync(deadline: Date().addingTimeInterval(Self.joinSyncGiveUp)) { [weak self] in
            self?.takeDownCloudflare(then: done)
        }
    }

    private func afterCloudflareSync(deadline: Date, _ body: @escaping () -> Void) {
        guard cloudflare.syncRunning, Date() < deadline else { return body() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.afterCloudflareSync(deadline: deadline, body)
        }
    }

    private func takeDownCloudflare(then done: ((Bool) -> Void)?) {
        let id = CloudflareExtension.id
        let state = cloudflare
        let mode = CloudflareExtension.mode(config.settings[id])
        let account = CloudflareExtension.Account(settings: config.settings[id])
        let routed = CloudflareExtension.Account.routedHostnames(config.settings[id])
        let leftBefore = CloudflareExtension.leftRecords(config.settings[id])
        let known = state.cert
        let definition = ExtensionCatalog.definition(id)
        let connect = shellProvider()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Nothing is forgotten here while something may still run there.
            func keep(_ message: String) {
                DispatchQueue.main.async {
                    state.busy = nil
                    state.message = message
                    HostLog.write("extensions: cloudflare \(mode == .quick ? "quick tunnels not stopped" : "not signed out"), the VM did not answer")
                    done?(false)
                }
            }
            var problems: [String] = []
            var cert = known
            if account != nil, cert == nil {
                // No answer is not "no sign-in there": a VM whose disk was
                // rebuilt has none (or a damaged one) and signs out here, a
                // VM that went away does not.
                let read = connect.map { Self.readCloudflareCert(connect: $0) } ?? .unreadable
                if case .found(let found) = read { cert = found }
                if read == .unreadable {
                    return keep("The VM did not answer, so nothing was signed out. Try again.")
                }
            }
            // Until DockZ's records are known to be gone, the ones it routed
            // are taken as left at Cloudflare.
            var left = routed
            if let account {
                if let cert {
                    let client = CloudflareAPIClient(token: cert.apiToken)
                    func attempt(_ step: String, _ body: () throws -> Void) {
                        do { try body() } catch { problems.append("\(step): \(error.localizedDescription)") }
                    }
                    attempt("clearing the tunnel's routes") {
                        try client.setIngress([], tunnel: account.tunnelID, account: account.accountID)
                    }
                    attempt("deleting DNS records") {
                        left = try Self.deleteUnusedRecords(client, account: account, wanted: [], routed: routed)
                    }
                    attempt("deleting the tunnel") {
                        try client.deleteTunnel(account.tunnelID, account: account.accountID)
                    }
                } else {
                    problems.append("the VM has no usable sign-in, so DockZ could not reach Cloudflare")
                }
            }
            let stopped = definition.flatMap { definition in
                connect.flatMap { Self.runShell(CloudflareExtension.signOutScript(definition), connect: $0) }
            }
            if stopped == nil {
                // Quick tunnels live in the VM alone: with no answer they
                // may still make the containers public.
                if account == nil { return keep("The VM did not answer, so Quick tunnels may still run. Try again.") }
                problems.append("the VM did not answer, so its copy of the sign-in may still be there")
            }
            DispatchQueue.main.async {
                guard let self else { return }
                let remaining = CloudflareRoutePlan.recordsLeft(before: leftBefore, notDeleted: left, wanted: [])
                self.config.settings[id] = remaining.isEmpty
                    ? nil : [CloudflareExtension.leftRecordsKey: remaining.joined(separator: ",")]
                self.saveConfig()
                state.cert = nil
                state.busy = nil
                state.routeErrors = [:]
                // The spare's start time goes too: Quick mode turned on
                // again starts its spare at once.
                state.forgetQuickTunnels()
                let problem = problems.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }.joined(separator: ". ")
                state.message = problems.isEmpty ? nil
                    : "Signed out here, but not everything at Cloudflare went: \(problem). "
                        + "Check the tunnel and DNS records in the Cloudflare dashboard."
                let what = mode == .quick ? "quick tunnels stopped" : "signed out"
                HostLog.write("extensions: cloudflare \(what)" + (problems.isEmpty ? "" : " (\(problem))"))
                done?(true)
            }
        }
    }

    /// The user deleted the listed records in the dashboard.
    func dismissLeftRecords() {
        config.settings[CloudflareExtension.id]?[CloudflareExtension.leftRecordsKey] = nil
        if config.settings[CloudflareExtension.id]?.isEmpty == true { config.settings[CloudflareExtension.id] = nil }
        saveConfig()
    }

    /// Public URLs of a container: container port → URL. Account: only
    /// hostnames DockZ routed, https://<label>.<zone>. Quick: the
    /// address each running process got.
    func publicURLs(_ container: ContainerSummary) -> [(container: Int, url: String)] {
        let id = CloudflareExtension.id
        let key = ExtensionJoinModel.key(for: container)
        // What the VM or Cloudflare still serves lags behind a leave by a
        // sync pass: a container that left has no URL from that moment.
        // With the VM down nothing is served at all.
        guard vmReachable, isJoined(container, to: id) else { return [] }
        guard let account = CloudflareExtension.Account(settings: config.settings[id]) else {
            guard CloudflareExtension.mode(config.settings[id]) == .quick else { return [] }
            return (cloudflare.quickURLs[key] ?? [:]).map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 }
        }
        let routed = Set(CloudflareExtension.Account.routedHostnames(config.settings[id]))
        return (config.publicRoutes[id]?[key] ?? [:]).compactMap { entry -> (Int, String)? in
            let hostname = "\(entry.value.label).\(account.zone)"
            guard let port = Int(entry.key), routed.contains(hostname) else { return nil }
            return (port, "https://\(hostname)")
        }.sorted { $0.0 < $1.0 }
    }

    /// Renames a container port's public address. False when the name is
    /// not a DNS label or another container already has it.
    func setPublicLabel(_ label: String, container: ContainerSummary, port: Int) -> Bool {
        let id = CloudflareExtension.id
        let label = label.lowercased().trimmingCharacters(in: .whitespaces)
        let key = ExtensionJoinModel.key(for: container)
        // Refused with its own message: true, the name itself is fine.
        guard allowChange() else { return true }
        guard CloudflareRoutePlan.isValidLabel(label) else { return false }
        let taken = (config.publicRoutes[id] ?? [:]).contains { entry in
            entry.value.contains { $0.value.label == label && !(entry.key == key && $0.key == String(port)) }
        }
        guard !taken else { return false }
        config.publicRoutes[id, default: [:]][key, default: [:]][String(port)] = PublicRoute(label: label)
        saveConfig()
        syncJoins()
        return true
    }
}
