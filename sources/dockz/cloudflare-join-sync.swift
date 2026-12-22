import Foundation

/// The Cloudflare part of each join pass (see extension-join-sync.swift):
/// probe what joined ports speak, then hand the plan to the mode that is on.
/// Account mode sets the tunnel's routes and DNS through the API (see
/// cloudflare-account-tunnel-sync.swift), Quick mode runs one process per
/// port (cloudflare-quick-tunnel-sync.swift).
extension ExtensionStore {
    func syncCloudflare(containers: [ContainerSummary], status: ExtensionGuestScripts.Status?,
                        output: String, connect: @escaping DockerAPIClient.VsockConnect) {
        let id = CloudflareExtension.id
        let state = cloudflare
        let ready = CloudflareExtension.parseReady(output)
        if state.readyConnections != ready { state.readyConnections = ready }
        let quick = CloudflareQuickTunnels.parseList(output)
        guard config.installed[id] != nil, let definition = ExtensionCatalog.definition(id),
              let mode = CloudflareExtension.mode(config.settings[id]),
              !state.syncRunning, state.busy == nil, status?.version != nil else { return }
        let account = CloudflareExtension.Account(settings: config.settings[id])
        if mode == .account, account == nil { return }

        let plannedAt = Date()
        let targets = ExtensionJoinModel.targets(extensionID: id, containers: containers,
                                                 selections: config.joins[id] ?? [:], images: imageLabels)
        let plan = CloudflareRoutePlan.make(targets: targets, containers: containers,
                                            previous: config.publicRoutes[id] ?? [:],
                                            schemes: state.schemes(), zone: account?.zone ?? "")
        if config.publicRoutes[id] ?? [:] != plan.routes {
            config.publicRoutes[id] = plan.routes
            saveConfig()
        }
        let probes = plan.probe.filter(CloudflareExtension.isProbeSafe)
        if !probes.isEmpty {
            probeCloudflarePorts(probes, containers: containers, status: status, output: output, connect: connect)
            return
        }
        if let account {
            applyCloudflareAccount(plan, account: account, quick: quick, status: status,
                                   definition: definition, connect: connect) { [weak self] in
                self?.joinsSettled(id, plannedAt: plannedAt)
            }
        } else {
            let joined = ExtensionJoinModel.joinedKeys(extensionID: id, containers: containers,
                                                       selections: config.joins[id] ?? [:], images: imageLabels)
            let held = CloudflareQuickTunnels.held(joinedKeys: joined, selections: config.joins[id] ?? [:],
                                                   routes: plan.routes, served: plan.served)
            applyQuickTunnels(plan.served, held: held, listing: quick, status: status, definition: definition,
                              connect: connect) { [weak self] in
                self?.joinsSettled(id, plannedAt: plannedAt)
            }
        }
    }

    /// No answer from the VM: wait for the next pass. A port missing from
    /// the answer counts as not HTTP, so this plans again at most once per
    /// probe round.
    private func probeCloudflarePorts(_ probes: [CloudflareRoutePlan.Probe], containers: [ContainerSummary],
                                      status: ExtensionGuestScripts.Status?, output: String,
                                      connect: @escaping DockerAPIClient.VsockConnect) {
        let state = cloudflare
        state.syncRunning = true
        let asked = session
        let running = Set(containers.map(\.id))
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let answer = Self.runShell(CloudflareExtension.probeScript(probes), connect: connect) else {
                DispatchQueue.main.async { state.syncRunning = false }
                return
            }
            var found = CloudflareExtension.parseProbes(answer)
            for probe in probes where found[probe.containerID]?[probe.port] == nil {
                found[probe.containerID, default: [:]][probe.port] = PortScheme.none
            }
            DispatchQueue.main.async {
                state.syncRunning = false
                guard self?.session == asked else { return }
                state.record(found, keeping: running)
                // Plan again with what is known now, no wait for the next pass.
                self?.syncCloudflare(containers: containers, status: status, output: output, connect: connect)
            }
        }
    }

    /// Writes a sync line to host.log, once while it repeats every pass.
    func logCloudflare(_ line: String) {
        guard line != cloudflare.lastLog else { return }
        HostLog.write(line)
        cloudflare.lastLog = line
    }

    /// Probes a container's declared ports for the Sharing card, so it can
    /// list the ones Cloudflare can serve before the container is joined.
    func probeWebPorts(_ container: ContainerSummary) {
        guard let address = container.addressInVM, container.isRunning, let connect = shellProvider() else { return }
        let known = cloudflare.schemes()[container.id] ?? [:]
        let probes = container.privateTCPPorts.filter { known[$0] == nil }
            .map { CloudflareRoutePlan.Probe(containerID: container.id, address: address, port: $0) }
            .filter(CloudflareExtension.isProbeSafe)
        guard !probes.isEmpty else { return }
        let asked = session
        let running = Set(localContainers.map(\.id)).union([container.id])
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let answer = Self.runShell(CloudflareExtension.probeScript(probes), connect: connect) else { return }
            var found = CloudflareExtension.parseProbes(answer)
            for probe in probes where found[probe.containerID]?[probe.port] == nil {
                found[probe.containerID, default: [:]][probe.port] = PortScheme.none
            }
            DispatchQueue.main.async {
                guard let self, self.session == asked else { return }
                self.cloudflare.record(found, keeping: running)
            }
        }
    }
}
