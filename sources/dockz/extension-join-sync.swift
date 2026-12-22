import Foundation

/// Keeps the VM in line with the containers the user joined, with or without
/// a DockZ window open: on every Docker event (debounced) and every 20 s as a
/// safety net, read the containers and the VM's Tailscale state, plan, and
/// apply only what differs. The safety net catches what has no Docker event:
/// a VM boot (the fence starts closed) or tailscaled restarting.
extension ExtensionStore {
    static let joinSyncInterval: TimeInterval = 20

    func startJoinSync() {
        guard joinSyncTimer == nil else { return }
        joinSyncTimer = Timer.scheduledTimer(withTimeInterval: Self.joinSyncInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncJoins() }
        }
        joinSyncObserver = NotificationCenter.default.addObserver(
            forName: DockerBringupCoordinator.engineActivity, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.joinSyncDebounce?.invalidate()
                self?.joinSyncDebounce = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { _ in
                    MainActor.assumeIsolated { self?.syncJoins() }
                }
            }
        }
        syncJoins()
    }

    /// A pass that has not finished in this long is taken as lost (a Docker
    /// or guest answer that never came), so the sync does not stop for good.
    static let joinSyncGiveUp: TimeInterval = 120

    /// One pass. Skipped while one runs: the next tick or event comes soon.
    /// The same guest call checks each extension's service.conf (see
    /// ExtensionGuestScripts.status), so a changed way of running applies
    /// without the Extensions page being opened.
    func syncJoins() {
        // One whose programs are being changed sits this pass out (see
        // `switching`). It syncs when that is done.
        let steady = ExtensionCatalog.all.filter { !switching.contains($0.id) }
        let usable = Set(steady.map(\.id)).intersection(config.installed.keys)
        let tailscaleInstalled = usable.contains(TailscaleExtension.id)
        let cloudflareInstalled = usable.contains(CloudflareExtension.id)
        expireJoinPending()
        if joinSyncRunning, Date().timeIntervalSince(joinSyncStartedAt) > Self.joinSyncGiveUp {
            joinSyncRunning = false
        }
        guard tailscaleInstalled || cloudflareInstalled, !joinSyncRunning,
              let connect = shellProvider(), let api = apiProvider() else { return }
        let asked = session, changesThen = changes
        joinSyncRunning = true
        joinSyncStartedAt = Date()
        var script = ExtensionGuestScripts.status(steady)
        if tailscaleInstalled { script += "\n" + TailscaleExtension.guestStateScript }
        if cloudflareInstalled {
            script += "\n" + CloudflareExtension.guestStateScript + "\n" + CloudflareQuickTunnels.listScript()
        }
        let knownImages = imageLabels
        api.listAllContainers { [weak self] list in
            DispatchQueue.global(qos: .utility).async {
                // Without the images' labels a container that asks by label
                // would look as if it had left, and its share would go.
                guard let list, let images = Self.lookUpImages(of: list, extensionIDs: Array(usable),
                                                               known: knownImages, api: api) else {
                    DispatchQueue.main.async { self?.joinSyncRunning = false }
                    return
                }
                let output = Self.runShell(script, connect: connect)
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard let output, self.session == asked else {
                        self.joinSyncRunning = false
                        return
                    }
                    if self.imageLabels != images { self.imageLabels = images }
                    let statuses = self.applyStatuses(output, since: changesThen)
                    if self.localContainers != list { self.localContainers = list }
                    if cloudflareInstalled, self.isSteady(CloudflareExtension.id, since: changesThen) {
                        self.syncCloudflare(containers: list, status: statuses[CloudflareExtension.id],
                                            output: output, connect: connect)
                    }
                    guard tailscaleInstalled, self.isSteady(TailscaleExtension.id, since: changesThen) else {
                        self.joinSyncRunning = false
                        return
                    }
                    let state = TailscaleExtension.parseGuestState(output)
                    self.tailscale.update(state)
                    self.applyJoins(containers: list, state: state, connect: connect)
                }
            }
        }
    }

    /// The labels of every image a container's own label has to be compared
    /// with, nil when the engine gave no answer. An image that is gone (its
    /// container outlived it) stays unknown, so its label never counts.
    private nonisolated static func lookUpImages(of containers: [ContainerSummary], extensionIDs: [String],
                                                 known: ExtensionJoinModel.ImageLabels,
                                                 api: DockerAPIClient) -> ExtensionJoinModel.ImageLabels? {
        var images = known
        for id in ExtensionJoinModel.unknownImages(containers: containers, extensionIDs: extensionIDs, images: known) {
            let answered = DispatchSemaphore(value: 0)
            var answer: DockerAPIClient.ImageLabelsAnswer = .noAnswer
            api.imageLabels(id: id) {
                answer = $0
                answered.signal()
            }
            guard answered.wait(timeout: .now() + 15) == .success else { return nil }
            switch answer {
            case .labels(let labels): images[id] = labels
            case .gone: continue
            case .noAnswer: return nil
            }
        }
        return images
    }

    private func applyJoins(containers: [ContainerSummary], state: TailscaleExtension.GuestState,
                            connect: @escaping DockerAPIClient.VsockConnect) {
        let id = TailscaleExtension.id
        let plannedAt = Date()
        let targets = ExtensionJoinModel.targets(extensionID: id, containers: containers,
                                                 selections: config.joins[id] ?? [:], images: imageLabels)
        let plan = TailscaleJoinPlan.make(targets: targets, containers: containers,
                                          previous: config.nodePorts[id] ?? [:])
        if config.nodePorts[id] ?? [:] != plan.assignments {
            config.nodePorts[id] = plan.assignments
            saveConfig()
        }
        let changes = TailscaleJoinPlan.changes(wanted: plan, serving: state.serving, fence: state.fence,
                                                signedIn: state.status?.isRunning == true)
        guard !changes.isEmpty else {
            joinSyncRunning = false
            joinsSettled(id, plannedAt: plannedAt)
            return
        }
        let asked = session
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let output = Self.runShell(TailscaleExtension.applyScript(changes), connect: connect) ?? ""
            let failed = TailscaleExtension.failedForwards(in: output).map { "\($0.port) (\($0.reason))" }
            let started = changes.start.map { "\($0.nodePort)→\($0.containerName):\($0.containerPort)" }
            let line = "extensions: tailscale joins applied, stopped \(changes.stop), "
                + "started \(started), fence \(changes.fence.map { "\($0)" } ?? "unchanged")"
                + (failed.isEmpty ? "" : ", serve failed on \(failed)")
            let after = Self.runShell(TailscaleExtension.guestStateScript, connect: connect)
            DispatchQueue.main.async {
                guard let self else { return }
                // A failure that repeats every pass is logged once.
                if line != self.lastJoinLog {
                    HostLog.write(line)
                    self.lastJoinLog = line
                }
                self.joinSyncRunning = false
                guard self.session == asked else { return }
                if let after { self.tailscale.update(TailscaleExtension.parseGuestState(after)) }
                self.joinsSettled(id, plannedAt: plannedAt)
            }
        }
    }

    // MARK: - Join and leave

    /// Never without the extension: a compose label alone shares nothing.
    func isJoined(_ container: ContainerSummary, to extensionID: String) -> Bool {
        guard config.installed[extensionID] != nil else { return false }
        let key = ExtensionJoinModel.key(for: container)
        if config.joins[extensionID]?[key] != nil { return true }
        return ExtensionJoinModel.asks(container, extensionID: extensionID, images: imageLabels)
    }

    /// Joins with every port the container declares, or leaves. Leaving a
    /// container joined by its compose label is not possible from here: the
    /// label is the user's choice in the compose file.
    func setJoined(_ joined: Bool, container: ContainerSummary, extensionID: String) {
        // A second click before the first is applied (a double-click) would
        // undo it half-way: the controls are disabled meanwhile, and this
        // holds for a click that reaches here before they redraw.
        guard !isJoinPending(container, extensionID: extensionID), allowChange() else { return }
        let key = ExtensionJoinModel.key(for: container)
        if joined {
            config.joins[extensionID, default: [:]][key] = config.joins[extensionID]?[key] ?? .init(ports: nil)
        } else {
            config.joins[extensionID]?[key] = nil
            config.nodePorts[extensionID]?[key] = nil
            config.publicRoutes[extensionID]?[key] = nil
        }
        markJoinPending(container, extensionID: extensionID)
        saveConfig()
        HostLog.write("extensions: \(key) \(joined ? "joined" : "left") \(extensionID)")
        syncJoins()
    }

    /// nil = all declared ports.
    func setJoinedPorts(_ ports: [Int]?, container: ContainerSummary, extensionID: String) {
        guard allowChange() else { return }
        let key = ExtensionJoinModel.key(for: container)
        config.joins[extensionID, default: [:]][key] = .init(ports: ports.map { Array(Set($0)).sorted() })
        markJoinPending(container, extensionID: extensionID)
        saveConfig()
        syncJoins()
    }

    func joinedPorts(_ container: ContainerSummary, extensionID: String) -> [Int]? {
        config.joins[extensionID]?[ExtensionJoinModel.key(for: container)]?.ports
    }

    func isJoinedByLabel(_ container: ContainerSummary, extensionID: String) -> Bool {
        config.joins[extensionID]?[ExtensionJoinModel.key(for: container)] == nil
            && isJoined(container, to: extensionID)
    }

    /// Node ports this container is reachable on: container port → node port.
    func tailnetPorts(_ container: ContainerSummary) -> [(container: Int, node: Int)] {
        let key = ExtensionJoinModel.key(for: container)
        let serving = tailscale.serving
        return (config.nodePorts[TailscaleExtension.id]?[key] ?? [:])
            .compactMap { entry -> (Int, Int)? in
                guard let port = Int(entry.key), serving[entry.value] != nil else { return nil }
                return (port, entry.value)
            }
            .sorted { $0.0 < $1.0 }
    }
}
