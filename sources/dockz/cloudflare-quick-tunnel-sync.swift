import Foundation

/// Quick mode's part of each join pass: keep the VM's slots as the plan
/// wants (cloudflare-quick-slot-plan.swift), a warm spare included, and
/// read their addresses back for the UI. The pass already listed the slots
/// (the join sync's guest call includes CloudflareQuickTunnels.listScript).
extension ExtensionStore {
    /// cloudflared prints its address a few seconds after starting: ask
    /// again then rather than at the next 20 s pass.
    static let quickURLCheck: TimeInterval = 6
    static let quickSocatMissing = "socat is missing in the VM, so Quick addresses cannot reach containers."

    /// Part of an update, before the join passes go on: the spare still runs
    /// the old program, and the next container made public would get it. It
    /// serves nobody, so it is stopped and the next pass starts a new one.
    nonisolated static func stopQuickSpares(layout: CloudflareQuickTunnels.Layout = .app, run: (String) -> String?) {
        let slots = CloudflareQuickTunnels.parseList(run(CloudflareQuickTunnels.listScript(layout)) ?? "").slots
        let spares = slots.filter { $0.value.assigned == nil }.keys.sorted()
        guard !spares.isEmpty else { return }
        _ = run(spares.map { CloudflareQuickTunnels.stopSlotScript($0, layout: layout) }.joined(separator: "\n"))
    }

    /// After an update. Tunnels in use stay as they are: a new process would
    /// mean a new address.
    func quickUpdated() {
        let id = CloudflareExtension.id
        guard CloudflareExtension.mode(config.settings[id]) == .quick else { return }
        cloudflare.quickStartedAt[CloudflareQuickTunnels.spareKey] = nil
        guard !cloudflare.quickURLs.isEmpty else { return }
        notices[id] = "Updated. Public addresses already in use keep the earlier version until the VM restarts, "
            + "so they do not change."
    }

    func applyQuickTunnels(_ served: [CloudflareRoutePlan.Served], held: Set<String>,
                           listing: CloudflareQuickTunnels.Listing,
                           status: ExtensionGuestScripts.Status?, definition: ExtensionDefinition,
                           connect: @escaping DockerAPIClient.VsockConnect,
                           done: @escaping () -> Void = {}) {
        let state = cloudflare
        let plan = CloudflareQuickTunnels.plan(
            wanted: CloudflareQuickTunnels.wanted(served), held: held, listing: listing, resolved: state.quickResolved,
            startedAt: state.quickStartedAt, now: Date(), wait: Self.cloudflareRetry)
        state.quickStartedAt = plan.startedAt
        if listing.socatMissing, state.message == nil {
            state.message = Self.quickSocatMissing
        } else if !listing.socatMissing, state.message == Self.quickSocatMissing {
            state.message = nil
        }
        // The named tunnel belongs to Account mode only.
        let withdraw = status?.service == .running ? ExtensionGuestScripts.withdraw(definition) : nil
        guard !plan.isEmpty || withdraw != nil else {
            showResolvedQuickURLs(plan.urls, spare: plan.spareURL, connect: connect)
            return done()
        }
        state.syncRunning = true
        let asked = session
        let script = ([withdraw].compactMap { $0 } + [CloudflareQuickTunnels.applyScript(plan)])
            .joined(separator: "\n")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let output = Self.runShell(script, connect: connect)
            DispatchQueue.main.async {
                guard let self else { return }
                var parts = [
                    "assigned the spare to \(plan.assign.map { "\($0.tunnel.key):\($0.tunnel.port)" })",
                    "started \(plan.start.map { $0.tunnel.map { "\($0.key):\($0.port)" } ?? "a spare" })",
                    "moved relays \(plan.relays.map { "\($0.tunnel.key):\($0.tunnel.port)" })",
                    "stopped \(plan.stop + plan.orphans)",
                    "held while down \(plan.stopRelays)",
                ]
                if plan.outOfPorts { parts.append("no relay port left") }
                if withdraw != nil { parts.append("named tunnel stopped") }
                if output == nil { parts.append("no answer from the VM") }
                if output?.contains(CloudflareQuickTunnels.noSocatMarker) == true { parts.append("socat missing") }
                self.logCloudflare("extensions: cloudflare quick tunnels " + parts.joined(separator: ", "))
                state.syncRunning = false
                guard self.session == asked else { return }
                // A taken spare's address already resolves: shown as soon as
                // its relay runs. Without an answer nothing is known to have
                // changed, so the next pass decides.
                if output != nil { self.showResolvedQuickURLs(plan.urls, spare: plan.spareURL, connect: connect) }
                done()
                guard !plan.start.isEmpty else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.quickURLCheck) { [weak self] in
                    self?.syncJoins()
                }
            }
        }
    }
}
