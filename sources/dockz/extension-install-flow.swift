import Foundation

/// Installing, reinstalling and updating are one pipeline: latest release →
/// download and check on the Mac → send to the VM (checked again there) →
/// switch to it → ask it whether it works. An update that does not work is
/// undone. Nothing of the user's is touched: sign-in and state live outside
/// the version folders, choices in extensions.json.
extension ExtensionStore {
    /// How an install or update ended.
    enum InstallEnd {
        case done(version: String)
        /// The publisher's latest is what already runs.
        case upToDate(version: String)
        /// The new version did not work and the old one runs again.
        case rolledBack(version: String, why: String)
        /// Switched, then the VM stopped answering. The next boot decides.
        case unconfirmed(version: String)
        /// The first install, and it does not work.
        case notWorking(version: String)
    }

    func install(_ id: String) {
        guard let definition = ExtensionCatalog.definition(id), !phase(id).isWorking, !isBusy(id),
              let connect = shellForChange() else { return }
        phases[id] = .working("Checking the latest version…")
        notices[id] = nil
        let cache = paths.extensionCache
        queue.async { [weak self] in
            var replaced: String?
            let end = Result {
                try Self.runInstall(
                    definition, latest: definition.resolveLatest,
                    fetch: { release, report in
                        let title = "\(definition.name) \(release.version)"
                        let file = cache.appendingPathComponent("\(id)-\(release.version)")
                        var lastPercent = -1
                        report("Downloading \(title)…")
                        try VerifiedDownload.fetch(release.url, sha256: release.sha256, named: title, to: file) { fraction in
                            let percent = Int(fraction * 100)
                            guard percent != lastPercent else { return }
                            lastPercent = percent
                            report("Downloading \(title)… \(percent)%")
                        }
                    },
                    send: { release in
                        try ExtensionGuestTransfer.send(
                            file: cache.appendingPathComponent("\(id)-\(release.version)"), extensionID: id,
                            release: release, programs: definition.programs, connect: connect).version
                    },
                    run: { Self.runShell($0, connect: connect) },
                    // The passes must have stopped before the first byte goes
                    // over, so this waits for the main thread.
                    changing: { old in
                        replaced = old
                        DispatchQueue.main.sync { self?.beginChange(id) }
                    },
                    report: { message in DispatchQueue.main.async { self?.phases[id] = .working(message) } })
            }
            // The Mac's copy goes, whatever happened, so nothing piles up.
            Self.deleteCachedDownloads(of: id, in: cache)
            DispatchQueue.main.async { self?.installEnded(definition, replacing: replaced, end) }
        }
    }

    /// The steps, with the network and the VM handed in. `changing` gets the
    /// version being replaced, nil when there is nothing to go back to.
    nonisolated static func runInstall(
        _ definition: ExtensionDefinition, latest: () throws -> ExtensionRelease,
        patience: TimeInterval = ExtensionHealth.patience, interval: TimeInterval = ExtensionHealth.interval,
        fetch: (ExtensionRelease, @escaping (String) -> Void) throws -> Void, send: (ExtensionRelease) throws -> String,
        run: (String) -> String?, changing: (_ replaced: String?) -> Void, report: @escaping (String) -> Void
    ) throws -> InstallEnd {
        // What is there is asked of the VM, not read off the card: the card
        // may be behind an undone update or a failed install.
        guard let now = ExtensionHealth.parse(run(ExtensionHealth.script(definition)), definition) else {
            throw StoreError.noAnswer
        }
        let release = try latest()
        // Works and nothing newer (a publisher may withdraw a release). One
        // that does not work is installed again, whatever its version.
        if let version = now.version, now.problem(comparedTo: nil) == nil,
           !UpdateRecord.isNewer(release.version, than: version) {
            return .upToDate(version: version)
        }
        let replaced = now.version == release.version ? nil : now.version
        try fetch(release, report)
        report("Copying into the VM…")
        changing(replaced)
        let version = try send(release)
        report(replaced == nil ? "Starting…" : "Switching to \(version)…")
        let end = try runSwitch(definition, to: version, replacing: replaced, before: replaced == nil ? nil : now,
                                patience: patience, interval: interval, run: run, report: report)
        if case .done = end, definition.id == CloudflareExtension.id { stopQuickSpares(run: run) }
        return end
    }

    /// From an unpacked version to a verdict on it. `run` gives nil when the
    /// VM does not answer.
    nonisolated static func runSwitch(_ definition: ExtensionDefinition, to version: String, replacing replaced: String?,
                                      before: ExtensionHealth?, patience: TimeInterval = ExtensionHealth.patience,
                                      interval: TimeInterval = ExtensionHealth.interval,
                                      run: (String) -> String?, report: (String) -> Void) throws -> InstallEnd {
        let output = run(ExtensionGuestScripts.activate(definition, version: version))
        if let reason = output.flatMap(ExtensionGuestScripts.parseError) { throw StoreError.refused(reason) }
        report("Checking that it works…")
        var last: ExtensionHealth?
        let verdict = ExtensionHealth.wait(comparedTo: before, patience: patience, interval: interval) {
            last = ExtensionHealth.parse(run(ExtensionHealth.script(definition)), definition)
            return last
        }
        switch verdict {
        case .healthy:
            // The answer to the switch was lost, and it did not happen.
            guard last?.version == version else { throw StoreError.noAnswer }
            _ = run(ExtensionGuestScripts.tidy(definition.id))
            HostLog.write("extensions: \(definition.id) \(replaced.map { "updated from \($0) to" } ?? "installed") "
                + "\(version), service \(last?.service.rawValue ?? "?")")
            return .done(version: version)
        case .unknown:
            HostLog.write("extensions: \(definition.id) \(version): no answer from the VM while checking it")
            guard replaced != nil else { throw StoreError.noAnswer }
            return .unconfirmed(version: version)
        case .unhealthy(let why):
            HostLog.write("extensions: \(definition.id) \(version) does not work: \(why)")
            guard let replaced else { return .notWorking(version: version) }
            report("Going back to \(replaced)…")
            let undone = run(ExtensionGuestScripts.rollBack(definition)).flatMap(ExtensionGuestScripts.parseActivated)
            HostLog.write("extensions: \(definition.id) back to \(replaced): \(undone ?? "no answer")")
            return undone == nil ? .unconfirmed(version: version) : .rolledBack(version: version, why: why)
        }
    }

    private func installEnded(_ definition: ExtensionDefinition, replacing replaced: String?,
                              _ end: Result<InstallEnd, Error>) {
        let id = definition.id
        endChange(id)
        phases[id] = .unknown
        switch end {
        case .success(.done(let version)):
            config.installed[id] = .init(version: version, installedAt: Date())
            if replaced != nil, id == CloudflareExtension.id { quickUpdated() }
        case .success(.upToDate(let version)):
            config.installed[id] = .init(version: version, installedAt: config.installed[id]?.installedAt ?? Date())
            config.updates[id]?.latest = version
        case .success(.rolledBack(let version, let why)):
            updateFailed(definition, version: version, why: why, kept: replaced)
        case .success(.unconfirmed(let version)):
            notices[id] = "The VM stopped answering while \(version) was being checked. "
                + "DockZ checks it again when the VM next starts."
        case .success(.notWorking(let version)):
            // Installed as far as files go, so its card offers Remove.
            config.installed[id] = .init(version: version, installedAt: Date())
            notices[id] = StoreError.serviceDidNotStart(id).localizedDescription
        case .failure(let error):
            HostLog.write("extensions: installing \(id) failed: \(error.localizedDescription)")
            // An update that got here switched nothing: the old version runs on.
            notices[id] = "\(replaced == nil ? "Not installed" : "Not updated"): \(error.localizedDescription)"
        }
        saveConfig()
        refresh()
        // Joins wait while an extension changes version.
        syncJoins()
    }

    /// A version that was undone: said on the card and once as a
    /// notification, and not installed by itself again.
    func updateFailed(_ definition: ExtensionDefinition, version: String, why: String, kept: String?) {
        let text = "\(definition.name) \(version) did not work here (\(why))."
            + (kept.map { " Version \($0) runs again with your setup." } ?? " The version before it runs again with your setup.")
        notices[definition.id] = text
        var record = config.updates[definition.id] ?? UpdateRecord(latest: version)
        record.failed = version
        record.notified = version
        config.updates[definition.id] = record
        notify("\(definition.name) was not updated", text)
    }
}
