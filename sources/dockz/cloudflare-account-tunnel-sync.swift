import Foundation

/// Account mode's part of each join pass: give cloudflared its token after
/// a VM boot, then set the tunnel's routes and DNS through the API, only
/// when they differ from what was applied last (and every 30 minutes, to
/// catch a record deleted in the dashboard). Never every 20 s.
extension ExtensionStore {
    static let cloudflareRecheck: TimeInterval = 30 * 60
    /// Wait between attempts that need Cloudflare (a start, an apply) after
    /// one did not work, so a lasting problem costs one call a minute.
    static let cloudflareRetry: TimeInterval = 60

    func applyCloudflareAccount(_ plan: CloudflareRoutePlan.Plan, account: CloudflareExtension.Account,
                                quick: CloudflareQuickTunnels.Listing,
                                status: ExtensionGuestScripts.Status?, definition: ExtensionDefinition,
                                connect: @escaping DockerAPIClient.VsockConnect,
                                done: @escaping () -> Void = {}) {
        let id = CloudflareExtension.id
        let state = cloudflare
        let now = Date()
        // After a boot the token on tmpfs is gone: fetch it and start.
        let start = status?.service != .running && now.timeIntervalSince(state.startedAt) > Self.cloudflareRetry
        let fingerprint = plan.ingress.map { "\($0.hostname)=\($0.service)" }.joined(separator: ",")
        let due = (fingerprint != config.settings[id]?[CloudflareExtension.Account.appliedKey]
            || now.timeIntervalSince(state.checkedAt) > Self.cloudflareRecheck)
            && now.timeIntervalSince(state.applyFailedAt) > Self.cloudflareRetry
        // Quick processes left from the other mode: one of them may hold
        // the metrics port that /ready reads.
        let stopQuick = !quick.isEmpty
        guard start || due || stopQuick else { return done() }
        state.syncRunning = true
        if start { state.startedAt = now }
        let known = state.cert
        let routed = CloudflareExtension.Account.routedHostnames(config.settings[id])
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var lines: [String] = []
            var cert = known
            var problem: String?
            func signIn() throws -> CloudflareExtension.OriginCert {
                if let cert { return cert }
                let read = Self.readCloudflareCert(connect: connect)
                guard case .found(let found) = read else { throw Self.certProblem(read) }
                cert = found
                return found
            }
            if stopQuick {
                _ = Self.runShell(CloudflareQuickTunnels.stopAllScript(), connect: connect)
                lines.append("stopped quick tunnels \(quick.slots.keys.sorted() + quick.orphans)")
            }
            if start {
                do {
                    let client = try CloudflareAPIClient(token: signIn().apiToken)
                    let token = try Self.cloudflareStep("Getting the tunnel's token") {
                        try client.tunnelToken(account.tunnelID, account: account.accountID)
                    }
                    let script = ExtensionGuestScripts.provide(definition, secret: token) ?? ""
                    let result = Self.runShell(script, connect: connect).flatMap(ExtensionGuestScripts.parseActivated)
                    lines.append("tunnel \(result ?? "no answer")")
                } catch {
                    problem = "Starting the tunnel failed: \(error.localizedDescription)"
                    lines.append("starting the tunnel failed: \(error.localizedDescription)")
                }
            }
            var outcome: (errors: [String: String], notDeleted: [String])?
            if due {
                do {
                    outcome = try Self.applyCloudflare(plan.ingress, account: account, token: signIn().apiToken,
                                                       routed: routed)
                    lines.append("routes \(plan.ingress.map { "\($0.hostname)→\($0.service)" })")
                } catch {
                    problem = "Applying routes failed: \(error.localizedDescription)"
                    lines.append("applying routes failed: \(error.localizedDescription)")
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                defer {
                    state.syncRunning = false
                    done()
                }
                // Signed out (or in again) meanwhile: this pass's results
                // belong to a tunnel that is gone.
                guard CloudflareExtension.Account(settings: self.config.settings[id])?.tunnelID == account.tunnelID
                else { return }
                if let cert { state.cert = cert }
                if let outcome {
                    let served = CloudflareRoutePlan.routed(plan.ingress, errors: outcome.errors)
                    let left = CloudflareRoutePlan.recordsLeft(
                        before: CloudflareExtension.leftRecords(self.config.settings[id]),
                        notDeleted: outcome.notDeleted, wanted: served)
                    self.config.settings[id, default: [:]][CloudflareExtension.Account.appliedKey] = fingerprint
                    self.config.settings[id, default: [:]][CloudflareExtension.Account.routedKey] =
                        served.isEmpty ? nil : served.joined(separator: ",")
                    self.config.settings[id, default: [:]][CloudflareExtension.leftRecordsKey] =
                        left.isEmpty ? nil : left.joined(separator: ",")
                    self.saveConfig()
                    state.checkedAt = Date()
                    if state.routeErrors != outcome.errors { state.routeErrors = outcome.errors }
                }
                if due, outcome == nil { state.applyFailedAt = Date() }
                if let problem {
                    state.message = problem
                } else if outcome != nil {
                    state.message = nil
                }
                let errors = outcome?.errors.keys.sorted() ?? []
                if !lines.isEmpty {
                    self.logCloudflare("extensions: cloudflare " + lines.joined(separator: ", ")
                        + (errors.isEmpty ? "" : ", DNS failed for \(errors)"))
                }
            }
        }
    }

    /// Routes first, so a container that left stops being served at once,
    /// then DNS: route every served hostname (asking again is harmless),
    /// then delete DockZ's records nobody uses. A name taken by a record of
    /// the user's own is reported, never overwritten. Returns hostname →
    /// error for those, and the records DockZ may not delete.
    ///
    /// A sign-in that may not set routes is reported as such: the fallback
    /// (ingress in a local config.yml) is built only if a real sign-in shows
    /// it is needed (plan 261221-2200, step 5).
    nonisolated static func applyCloudflare(_ ingress: [CloudflareRoutePlan.IngressRule],
                                            account: CloudflareExtension.Account, token: String,
                                            routed: [String]) throws -> (errors: [String: String], notDeleted: [String]) {
        let client = CloudflareAPIClient(token: token)
        do {
            try client.setIngress(ingress, tunnel: account.tunnelID, account: account.accountID)
        } catch let error as CloudflareAPIClient.APIError where error.isPermissionDenied {
            throw CloudflareAPIClient.APIError(
                message: "Cloudflare does not let this sign-in set the tunnel's routes (\(error.message)), "
                    + "so public addresses cannot work yet.",
                codes: error.codes, status: error.status)
        }
        var errors: [String: String] = [:]
        // Each name on its own: one refused or taken name keeps no other.
        for hostname in ingress.map(\.hostname) {
            do {
                try client.routeHostname(hostname, zone: account.zoneID, tunnel: account.tunnelID)
            } catch let error as CloudflareAPIClient.APIError {
                errors[hostname] = error.codes.contains(where: CloudflareAPIClient.recordExistsCodes.contains)
                    ? "\(hostname) already has a DNS record of yours. Pick another name."
                    : "\(hostname): \(error.message)"
            }
        }
        let notDeleted = try cloudflareStep("Deleting unused DNS records") {
            try deleteUnusedRecords(client, account: account, wanted: Set(ingress.map(\.hostname)), routed: routed)
        }
        return (errors, notDeleted)
    }

    /// Deletes DockZ's records not in `wanted` and returns the names it may
    /// not delete. When the sign-in may not even list records, the names
    /// DockZ routed before and no longer wants are the ones left.
    nonisolated static func deleteUnusedRecords(_ client: CloudflareAPIClient, account: CloudflareExtension.Account,
                                                wanted: Set<String>, routed: [String]) throws -> [String] {
        let existing: [CloudflareAPIClient.DNSRecord]
        do {
            existing = try client.tunnelRecords(zone: account.zoneID, tunnel: account.tunnelID)
        } catch let error as CloudflareAPIClient.APIError where error.isPermissionDenied {
            return CloudflareRoutePlan.unusedRouted(routed, wanted: wanted)
        }
        var left: [String] = []
        for record in existing where !wanted.contains(record.name) {
            do {
                try client.deleteRecord(record.id, zone: account.zoneID)
            } catch let error as CloudflareAPIClient.APIError where error.isPermissionDenied {
                left.append(record.name)
            }
        }
        return left
    }

    /// The sign-in's cert.pem, read from the VM over the guest shell.
    nonisolated static func readCloudflareCert(connect: @escaping DockerAPIClient.VsockConnect)
        -> CloudflareExtension.CertRead {
        runShell(CloudflareExtension.readCertScript, connect: connect).map(CloudflareExtension.parseCertRead)
            ?? .unreadable
    }

    nonisolated static func certProblem(_ read: CloudflareExtension.CertRead) -> CloudflareAPIClient.APIError {
        let message: String
        switch read {
        case .missing:
            message = "The VM no longer has this Mac's Cloudflare sign-in. Sign out, then sign in again."
        case .damaged:
            message = "The Cloudflare sign-in in the VM is damaged. Sign out, then sign in again."
        case .found, .unreadable:
            message = "Could not read the Cloudflare sign-in from the VM."
        }
        return CloudflareAPIClient.APIError(message: message, codes: [])
    }
}
