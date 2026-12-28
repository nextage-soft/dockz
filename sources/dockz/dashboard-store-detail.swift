import Foundation

/// Detail-page and engine-config state (extends the dashboard store).
extension DashboardStore {
    // MARK: - Container detail

    func openDetail(for container: ContainerSummary) {
        closeDetail()
        selectedContainer = container
        detailTab = 0
        reloadDetail()
    }

    func closeDetail() {
        selectedContainer = nil
        containerDetail = nil
        containerStats = nil
        detailInspectJSON = ""
        detailLogs = ""
    }

    // MARK: - Disk reclaim

    /// Blocks freed inside the VM (deleted images, pruned build cache) stay
    /// allocated in the sparse disk.img until the guest TRIMs them. `fstrim`
    /// issues virtio discards and APFS punches the holes — measured 27 → 22 GB
    /// on a real image (2026-09-21). Safe while docker runs; no restart needed.
    func reclaimDiskSpace() {
        guard !reclaimBusy else { return }
        guard let connect = localShellProvider() else {
            reclaimResult = localEngine.unavailableMessage
            return
        }
        reclaimBusy = true
        reclaimResult = ""
        let image = DockzPaths().diskImage
        let before = DiskUsage.allocatedBytes(at: image) ?? 0
        GuestShellRunner.run(script: "fstrim -v /", connect: connect) { [weak self] output in
            // Hole punching trails the discards slightly; measure after a beat.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let self else { return }
                self.reclaimBusy = false
                guard output != nil else {
                    self.reclaimResult = "Could not reach the guest shell."
                    return
                }
                let after = DiskUsage.allocatedBytes(at: image) ?? before
                let freed = before > after ? before - after : 0
                self.reclaimResult = freed > 0
                    ? "Freed \(DiskUsage.format(freed)) — now \(DiskUsage.format(after)) on your Mac."
                    : "Nothing to reclaim — already compact (\(DiskUsage.format(after)) on your Mac)."
            }
        }
    }

    // MARK: - Network membership (multi-network containers)

    func connectNetwork(_ networkName: String, container: ContainerSummary) {
        run(busyKey: container.id) { api, done in
            api.connectNetwork(networkName, containerID: container.id, completion: done)
        }
    }

    func disconnectNetwork(_ networkName: String, container: ContainerSummary) {
        run(busyKey: container.id) { api, done in
            api.disconnectNetwork(networkName, containerID: container.id, completion: done)
        }
    }

    func reloadDetail() {
        guard let api = apiProvider(), let container = selectedContainer else { return }
        let id = container.id
        // An answer about a container that is no longer the open one is dropped.
        func show<T>(_ apply: @escaping (DashboardStore, T) -> Void) -> (T) -> Void {
            fromThisEngine { store, value in
                guard store.selectedContainer?.id == id else { return }
                apply(store, value)
            }
        }
        api.inspectContainer(id: id, completion: show { store, detail in
            if let detail { store.containerDetail = detail }
        })
        api.containerStats(id: id, completion: show { store, stats in store.containerStats = stats })
        api.inspectContainerRaw(id: id, completion: show { store, json in store.detailInspectJSON = json })
        api.fetchLogs(id: id, completion: show { store, logs in store.detailLogs = logs })
    }

    // MARK: - Image detail

    func openImageDetail(_ image: ImageSummary) {
        guard let api = requireAPI() else { return }
        api.inspectImage(id: image.id, completion: fromThisEngine { store, json in
            store.imageInspect = ImageInspectPayload(id: image.id, title: image.repoTag, json: json)
        })
    }

    // MARK: - Base system info (Settings page)

    func loadBaseSystemInfo() {
        guard let connect = localShellProvider() else { return }
        let script = """
        . /etc/os-release 2>/dev/null; echo "os=$PRETTY_NAME"
        echo "kernel=$(uname -r) ($(uname -m))"
        echo "docker=$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo unavailable)"
        echo "containerd=$(containerd --version 2>/dev/null | awk '{print $3}')"
        df -h / 2>/dev/null | awk 'NR==2 {print "disk="$3" used of "$2" ("$5")"}'
        free -m 2>/dev/null | awk 'NR==2 {printf "memory=%d MiB used of %d MiB\\n", $3, $2}'
        echo "uptime=$(uptime 2>/dev/null | sed 's/.*up[[:space:]]*//; s/,[[:space:]]*[0-9]*[[:space:]]*users.*//; s/,[[:space:]]*load.*//')"
        """
        GuestShellRunner.run(script: script, connect: connect, completion: fromLocalVM { store, output in
            guard let output else { return }
            var info: [String: String] = [:]
            for line in output.split(separator: "\n") {
                guard let equals = line.firstIndex(of: "=") else { continue }
                let key = String(line[..<equals])
                let value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { info[key] = value }
            }
            store.baseSystem = info
        })
    }

    // MARK: - Engine config (daemon.json inside the guest)

    func loadEngineConfig() {
        guard let connect = localShellProvider() else {
            engineStatus = localEngine.unavailableMessage
            return
        }
        engineStatus = "Loading…"
        GuestShellRunner.run(
            script: "cat /etc/docker/daemon.json 2>/dev/null || echo '{}'",
            connect: connect,
            completion: fromLocalVM { store, output in
                // No answer is not an empty file: applying "{}" over a
                // config nobody could read would wipe it.
                guard let output else {
                    store.engineStatus = "Could not read daemon.json"
                    return
                }
                store.engineConfigText = output.isEmpty ? "{}" : output
                store.loadedEngineConfig = store.engineConfigText
                store.engineStatus = ""
            }
        )
    }

    /// The text is what the VM has, or an edit of it, and there is a VM.
    var canApplyEngineConfig: Bool {
        localEngine.vmRuns && (loadedEngineConfig != nil || engineConfigText != "{}")
    }

    func applyEngineConfig() {
        guard canApplyEngineConfig, let connect = localShellProvider() else {
            engineStatus = localEngine.vmRuns ? "Reload daemon.json first." : localEngine.unavailableMessage
            return
        }
        let text = engineConfigText
        guard let data = text.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            engineStatus = "Invalid JSON — not applied"
            return
        }
        engineStatus = "Applying (dockerd restarts)…"
        let encoded = data.base64EncodedString()
        let script = """
        echo \(encoded) | base64 -d > /etc/docker/daemon.json
        rc-service docker restart >/dev/null 2>&1
        sleep 2
        rc-service docker status | head -n1
        """
        // dockerd stops every container, and those without a restart policy stay down.
        restartReminder.engineLeaving()
        GuestShellRunner.run(script: script, connect: connect, completion: fromLocalVM { store, output in
            store.restartReminder.engineUp()
            if output != nil { store.loadedEngineConfig = text }
            store.engineStatus = output.map { "daemon.json applied — \($0)" } ?? "Apply failed (see console.log)"
            if store.environments.isLocal { store.refreshAll() }
        })
    }
}
