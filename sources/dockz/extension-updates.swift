import Foundation

/// Newer versions of installed extensions, and what becomes of the version
/// an update replaced. DockZ tells, the user presses Update, unless they
/// turned on installing by itself (off by default).
extension ExtensionStore {
    /// The version replaced is kept this long, or until the VM boots.
    nonisolated static let keepPrevious: TimeInterval = 24 * 3600
    /// An automatic update or clean-up that did not go through is tried
    /// again this much later, not at every 20 s pass.
    static let retryLater: TimeInterval = 3600

    func startUpdateChecks() {
        updateChecker.subjects = { [weak self] in
            guard let self else { return [] }
            return ExtensionCatalog.all.filter { self.config.installed[$0.id] != nil }.map { definition in
                .init(id: definition.id) { try definition.resolveLatest().version }
            }
        }
        updateChecker.found = { [weak self] id, latest in self?.updateFound(id, latest: latest) }
        updateChecker.start()
    }

    func availableUpdate(_ id: String) -> String? {
        guard let installed = config.installed[id]?.version else { return nil }
        return config.updates[id]?.decision(installed: installed, autoUpdate: false).available
    }

    /// Signing in or changing the account: an update would cut it short.
    func isBusy(_ id: String) -> Bool {
        switch id {
        case TailscaleExtension.id: return tailscale.signingIn
        case CloudflareExtension.id: return cloudflare.signingIn || cloudflare.busy != nil
        default: return false
        }
    }

    func setAutoUpdate(_ on: Bool) {
        config.autoUpdate = on
        saveConfig()
        ExtensionCatalog.all.forEach { actOnUpdate($0.id) }
    }

    func updateFound(_ id: String, latest: String) {
        guard config.installed[id] != nil else { return }
        if config.updates[id]?.latest != latest {
            var record = config.updates[id] ?? UpdateRecord(latest: latest)
            record.latest = latest
            config.updates[id] = record
            saveConfig()
            HostLog.write("extensions: latest \(id) is \(latest), installed \(config.installed[id]?.version ?? "?")")
        }
        actOnUpdate(id)
    }

    /// Tells the user, or installs. Also run after each status, so an update
    /// found while the VM was off is installed once it is up.
    func actOnUpdate(_ id: String) {
        guard let definition = ExtensionCatalog.definition(id), let installed = config.installed[id]?.version,
              let decision = config.updates[id]?.decision(installed: installed, autoUpdate: config.autoUpdate)
        else { return }
        if decision.notify, let version = decision.available {
            config.updates[id]?.notified = version
            saveConfig()
            notify("\(definition.name) \(version) is available",
                   "You have \(installed). Update it on the Extensions page, your setup is kept.")
        }
        guard decision.install, vmReachable, !isBusy(id), case .installed = phase(id),
              isFirstTry("update \(id)") else { return }
        install(id)
    }

    /// True at most once per `retryLater` for one piece of background work.
    private func isFirstTry(_ work: String) -> Bool {
        let now = Date()
        if let last = triedAt[work], now.timeIntervalSince(last) < Self.retryLater { return false }
        triedAt[work] = now
        return true
    }

    // MARK: - The version an update replaced

    /// After each status: remembers the version the VM really runs (an
    /// update confirmed or undone while the app was not looking), and drops
    /// a replaced version once the new one has run for a day.
    func followVersions(_ statuses: [String: ExtensionGuestScripts.Status], now: Date = Date()) {
        for definition in ExtensionCatalog.all where !phase(definition.id).isWorking {
            let id = definition.id
            guard let status = statuses[id], let version = status.version,
                  let remembered = config.installed[id] else { continue }
            if remembered.version != version {
                config.installed[id] = .init(version: version, installedAt: now)
                saveConfig()
            } else if status.previous != nil, now.timeIntervalSince(remembered.installedAt) > Self.keepPrevious,
                      isFirstTry("settle \(id)"), let connect = shellProvider() {
                queue.async {
                    // One question only: a daemon down at this moment keeps its way back.
                    let health = ExtensionHealth.parse(
                        Self.runShell(ExtensionHealth.script(definition), connect: connect), definition)
                    guard let health, health.problem(comparedTo: nil) == nil else { return }
                    _ = Self.runShell(ExtensionGuestScripts.settle(id), connect: connect)
                    HostLog.write("extensions: \(id) \(version) ran for a day, \(status.previous ?? "?") deleted")
                }
            }
            actOnUpdate(id)
        }
    }

    /// Each time the engine comes up, before anything else is asked: deletes
    /// what unfinished work left in the VM and on the Mac. An update that has
    /// now been through a VM boot is judged for the last time: it works and
    /// the version before it goes, or it does not and that version returns.
    func housekeep() {
        guard let connect = shellProvider() else { return }
        let cache = paths.extensionCache
        queue.async { [weak self] in
            for definition in ExtensionCatalog.all { Self.deleteCachedDownloads(of: definition.id, in: cache) }
            let run = { Self.runShell($0, connect: connect) }
            guard let output = run(ExtensionGuestScripts.housekeeping(ExtensionCatalog.all)) else { return }
            for id in ExtensionGuestScripts.parseBootedSinceUpdate(output) {
                guard let definition = ExtensionCatalog.definition(id) else { continue }
                Self.judgeAfterBoot(definition, run: run) { version, why in
                    DispatchQueue.main.async {
                        self?.updateFailed(definition, version: version, why: why, kept: nil)
                        self?.saveConfig()
                    }
                }
            }
        }
    }

    nonisolated static func judgeAfterBoot(_ definition: ExtensionDefinition,
                                           patience: TimeInterval = ExtensionHealth.patience,
                                           interval: TimeInterval = ExtensionHealth.interval,
                                           run: (String) -> String?, undone: (_ version: String, _ why: String) -> Void) {
        var last: ExtensionHealth?
        let verdict = ExtensionHealth.wait(comparedTo: nil, patience: patience, interval: interval) {
            last = ExtensionHealth.parse(run(ExtensionHealth.script(definition)), definition)
            return last
        }
        let version = last?.version ?? "?"
        switch verdict {
        case .healthy:
            _ = run(ExtensionGuestScripts.settle(definition.id))
            HostLog.write("extensions: \(definition.id) \(version) works after a VM start, the version before it deleted")
        case .unhealthy(let why):
            let result = run(ExtensionGuestScripts.rollBack(definition)).flatMap(ExtensionGuestScripts.parseActivated)
            HostLog.write("extensions: \(definition.id) \(version) does not work after a VM start (\(why)), "
                + "went back: \(result ?? "no answer")")
            if result != nil { undone(version, why) }
        case .unknown:
            break
        }
    }
}
